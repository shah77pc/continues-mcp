/// Runs one-shot writers through Claude Code in print mode, so they use the
/// Claude Code login instead of an API key, and cleans up their replies for
/// writing straight into a file.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

class ClaudeException implements Exception {
  ClaudeException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

class ClaudeCode {
  ClaudeCode({
    this.command = const ['claude'],
    this.model = 'claude-opus-5-5',
    this.idle = const Duration(minutes: 5),
    this.agentIdle = const Duration(minutes: 10),
    this.agentToolIdle = const Duration(minutes: 30),
    this.exitGrace = const Duration(seconds: 15),
  });

  /// The program to run, and any arguments that go before the print-mode flags.
  final List<String> command;

  /// The model every writer, and every agent not given its own, runs on.
  final String model;

  /// The longest silence allowed from a writer.
  final Duration idle;

  /// The longest silence allowed from an agent between tool calls.
  final Duration agentIdle;

  /// The longest silence allowed from an agent while a tool call of its is
  /// out: longer than a check takes, which may wait its 10-minute timeout
  /// for another check in its folder and then run as long again.
  final Duration agentToolIdle;

  /// How long Claude Code may take to exit once it has sent its result, or
  /// closed its output, before its whole process tree is killed.
  final Duration exitGrace;

  /// How long output may keep coming once Claude Code has exited: something
  /// it started can hold its pipes open after it is gone.
  static const _drain = Duration(seconds: 2);

  /// What a writer is told by default: to reply with one whole file.
  static const _system =
      'You write the complete contents of one file for a team that writes a project in parallel. Reply with '
      'only the contents of that file: no explanation before or after it, no code fence around it.';

  /// One answer with no tools, no MCP servers and no settings files (so no
  /// plugins or hooks), saved nowhere: only the login carries over.
  static const _flags = [
    '-p',
    '--output-format', 'stream-json',
    '--verbose',
    '--include-partial-messages',
    '--tools', '',
    '--strict-mcp-config',
    '--setting-sources', '',
    '--disable-slash-commands',
    '--no-session-persistence',
  ];

  /// A whole session with the read-only built-in tools and one MCP server,
  /// whose tools are the only ones allowed to change anything; anything else
  /// that would ask for permission is denied. No settings files and no saved
  /// session, as for a writer.
  static const _agentFlags = [
    '-p',
    '--output-format', 'stream-json',
    '--verbose',
    // So a long tool call shows up while it is still being written, not only once it is done.
    '--include-partial-messages',
    '--strict-mcp-config',
    '--permission-prompts', 'none',
    '--setting-sources', '',
    '--disable-slash-commands',
    '--no-session-persistence',
  ];

  /// The name an agent's MCP server goes by: its tools are `mcp__continues__<name>`.
  static const hubServerName = 'continues';

  /// Runs Claude Code on [prompt] and passes each piece of reply text to
  /// [onText] as it arrives. [system] replaces the system prompt, which by
  /// default asks for one whole file. It runs on [model], else on this
  /// runner's model. Throws [ClaudeException] when Claude Code cannot start,
  /// reports an error, goes silent, or stops before the reply is done;
  /// whatever [onText] throws stops the writer and comes out as it is.
  Future<void> write(String prompt, void Function(String text) onText, {String system = _system, String? model}) async {
    var typed = false;
    final flags = [..._flags, '--system-prompt', system, '--model', model ?? this.model];
    // Away from any project, so no CLAUDE.md is picked up either.
    final r = await _run(flags, prompt, Directory.systemTemp.path, idle: () => idle, onMessage: (m) {
      final e = m['event'];
      if (m['type'] != 'stream_event' || e is! Map) return;
      // A second reply would repeat text already in the file.
      if (e['type'] == 'message_start' && typed) {
        throw ClaudeException('restarted', 'Claude Code started the reply over; queue the file again');
      }
      final delta = e['delta'];
      if (e['type'] == 'content_block_delta' && delta is Map && delta['type'] == 'text_delta') {
        final text = delta['text'];
        if (text is! String || text.isEmpty) return;
        typed = true;
        onText(text);
      }
    });
    switch (r['stop_reason']) {
      case 'max_tokens':
        throw ClaudeException('max_tokens', 'the reply was cut off before the file was done');
      case 'refusal':
        throw ClaudeException('refusal', 'the model declined to write this');
    }
  }

  /// Runs a Claude Code agent on [prompt] in [workingDirectory] until it is
  /// done, and returns its final report. Its only MCP server is started by
  /// [hubServer] (the program and its arguments), with [hubEnvironment] on
  /// top of what it inherits; [system] is appended to Claude Code's own
  /// system prompt. It runs on [model], else on this runner's model.
  /// Completing [stop] kills it, which throws [ClaudeException] `stopped`.
  /// Each stream-json message it sends goes to [onMessage] as it arrives.
  /// [cached] is the share of its input tokens read from the prompt cache,
  /// or null when Claude Code reported no usage.
  Future<({String report, int turns, double? cached})> agent(
    String prompt, {
    required List<String> hubServer,
    required String system,
    required String workingDirectory,
    Map<String, String>? environment,
    Map<String, String>? hubEnvironment,
    List<String> extraTools = const [],
    String? model,
    Future<void>? stop,
    void Function(Map<String, Object?> message)? onMessage,
  }) async {
    final config = await Directory.systemTemp.createTemp('claude-agent');
    // Tool calls it started that have no result yet: while one is out it may sit in a long check.
    final calls = <Object?>{};
    try {
      // A file, not a JSON argument: quotes in arguments do not survive every launcher.
      final mcp = File('${config.path}/mcp.json');
      await mcp.writeAsString(jsonEncode({
        'mcpServers': {
          hubServerName: {
            'command': hubServer.first,
            'args': hubServer.skip(1).toList(),
            if (hubEnvironment != null && hubEnvironment.isNotEmpty) 'env': hubEnvironment,
          },
        },
      }));
      final r = await _run(
        [
          ..._agentFlags,
          '--tools', ['Read', 'Glob', 'Grep', ...extraTools].join(','),
          '--allowedTools', ['mcp__$hubServerName', ...extraTools].join(','),
          '--mcp-config', mcp.path,
          '--append-system-prompt', system,
          '--model', model ?? this.model,
        ],
        prompt,
        workingDirectory,
        environment: environment,
        idle: () => calls.isEmpty ? agentIdle : agentToolIdle,
        stop: stop,
        onMessage: (m) {
          _trackCalls(m, calls);
          onMessage?.call(m);
        },
      );
      final turns = r['num_turns'];
      return (report: '${r['result'] ?? ''}'.trim(), turns: turns is num ? turns.toInt() : 0, cached: _cachedShare(r['usage']));
    } finally {
      await config.delete(recursive: true).then<void>((_) {}, onError: (_) {});
    }
  }

  /// Adds to [calls] the tool calls an assistant message [m] starts, and
  /// takes out those a user message answers.
  static void _trackCalls(Map<String, Object?> m, Set<Object?> calls) {
    final message = m['message'];
    final content = message is Map ? message['content'] : null;
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map) continue;
      if (m['type'] == 'assistant' && block['type'] == 'tool_use') calls.add(block['id']);
      if (m['type'] == 'user' && block['type'] == 'tool_result') calls.remove(block['tool_use_id']);
    }
  }

  /// Starts Claude Code with [flags], gives it [prompt] on stdin, passes each
  /// stream-json message to [onMessage], and returns the final result
  /// message. It may go silent for as long as [idle] says, asked again after
  /// each message. Whatever [onMessage] throws kills it and comes out as it
  /// is. However it ends, its whole process tree is gone or going.
  Future<Map<String, Object?>> _run(
    List<String> flags,
    String prompt,
    String workingDirectory, {
    required Duration Function() idle,
    Map<String, String>? environment,
    Future<void>? stop,
    void Function(Map<String, Object?> message)? onMessage,
  }) async {
    final Process process;
    try {
      process = await Process.start(command.first, [...command.skip(1), ...flags],
          workingDirectory: workingDirectory, environment: environment);
    } on ProcessException catch (e) {
      throw ClaudeException('no_claude', 'could not start ${command.first}: ${e.message}');
    }
    final tree = _ProcessTree(process);
    var stopped = false;
    void onStop() {
      // Once it has exited its pid may belong to another process.
      if (tree.exited) return;
      stopped = true;
      unawaited(tree.kill());
    }

    unawaited(stop?.then((_) => onStop(), onError: (_) => onStop()));
    final errors = _Tail();
    final errorsSub = process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(errors.add);
    final errorsDone = errorsSub.asFuture<void>().then<void>((_) {}, onError: (_) {});
    process.stdin.add(utf8.encode(prompt));
    // A run that dies before reading it all breaks the pipe; its exit says why.
    unawaited(process.stdin.close().then<void>((_) {}, onError: (_) {}));

    Map<String, Object?>? result;
    final ended = Completer<void>();
    void end([Object? error, StackTrace? trace]) {
      if (ended.isCompleted) return;
      error == null ? ended.complete() : ended.completeError(error, trace);
    }

    final dog = _Watchdog(idle, () {
      end(ClaudeException('timeout', 'Claude Code went silent for ${_span(idle())}'), StackTrace.current);
    });
    Timer? grace, drain;
    unawaited(process.exitCode.then((_) => drain = Timer(_drain, end)));
    final sub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      if (ended.isCompleted) return;
      try {
        final Object? m;
        try {
          m = jsonDecode(line);
        } on FormatException {
          return;
        }
        if (m is! Map) return;
        final message = m.cast<String, Object?>();
        if (message['type'] == 'result') {
          result = message;
          // It is done: it may shut down on its own for a while, then it is ended.
          grace ??= Timer(exitGrace, () => unawaited(tree.kill()));
        }
        onMessage?.call(message);
      } catch (e, s) {
        end(e, s);
      } finally {
        // After the message, which may have changed how long it may be quiet.
        dog.heard();
      }
    }, onError: (Object e, StackTrace s) => end(e, s), onDone: end);

    try {
      await ended.future;
    } catch (_) {
      await tree.kill();
      rethrow;
    } finally {
      dog.cancel();
      grace?.cancel();
      drain?.cancel();
      await sub.cancel();
    }
    final code = await tree.exit(exitGrace);
    await errorsDone.timeout(_drain, onTimeout: () => errorsSub.cancel());

    final r = result;
    if (stopped && (r == null || r['is_error'] == true)) throw ClaudeException('stopped', 'stopped before it was done');
    if (r == null) throw ClaudeException('claude_failed', 'Claude Code exited with code $code${errors.tail()}');
    if (r['is_error'] == true) {
      throw ClaudeException('${r['subtype'] ?? 'error'}', '${r['result'] ?? r['errors'] ?? 'Claude Code reported an error'}');
    }
    return r;
  }

  /// The share of all input tokens in a result's [usage] that came from the
  /// prompt cache, or null when there is none to count.
  static double? _cachedShare(Object? usage) {
    if (usage is! Map) return null;
    int tokens(String key) => usage[key] is num ? (usage[key] as num).toInt() : 0;
    final read = tokens('cache_read_input_tokens');
    final total = tokens('input_tokens') + tokens('cache_creation_input_tokens') + read;
    return total == 0 ? null : read / total;
  }

  /// [d] as a person reads it: `10 minutes`, `30 seconds`, `500 ms`.
  static String _span(Duration d) {
    if (d.inMinutes > 0 && d.inSeconds % 60 == 0) return d.inMinutes == 1 ? '1 minute' : '${d.inMinutes} minutes';
    if (d.inSeconds > 0 && d.inMilliseconds % 1000 == 0) return d.inSeconds == 1 ? '1 second' : '${d.inSeconds} seconds';
    return '${d.inMilliseconds} ms';
  }
}

/// The end of what a process wrote to stderr, kept small however much it writes.
class _Tail {
  static const _keep = 500;
  var _text = '';

  void add(String s) {
    _text += s;
    if (_text.length > 8 * _keep) _text = _text.substring(_text.length - _keep);
  }

  /// `: ` and the last [_keep] characters, or nothing when it wrote nothing.
  String tail() {
    var text = _text.trim();
    if (text.isEmpty) return '';
    if (text.length > _keep) {
      var from = text.length - _keep;
      // Not half a surrogate pair.
      if (from < text.length && (text.codeUnitAt(from) & 0xFC00) == 0xDC00) from++;
      text = text.substring(from);
    }
    return ': $text';
  }
}

/// Calls [_onQuiet] once nothing has been heard for as long as [_limit] says.
/// Hearing something only notes the time: the timer is moved only when the
/// limit shrinks, not once per message.
class _Watchdog {
  _Watchdog(this._limit, this._onQuiet) {
    heard();
  }

  final Duration Function() _limit;
  final void Function() _onQuiet;
  final _clock = Stopwatch()..start();
  var _last = Duration.zero;
  var _deadline = Duration.zero;
  Timer? _timer;
  var _over = false;

  void heard() {
    if (_over) return;
    _last = _clock.elapsed;
    final deadline = _last + _limit();
    // A timer due before then checks again when it fires; only a later one must move up.
    if (_timer == null || deadline < _deadline) _arm(deadline);
  }

  void cancel() {
    _over = true;
    _timer?.cancel();
  }

  void _arm(Duration deadline) {
    _timer?.cancel();
    _deadline = deadline;
    _timer = Timer(deadline - _clock.elapsed, _fire);
  }

  void _fire() {
    if (_over) return;
    final deadline = _last + _limit();
    if (_clock.elapsed < deadline) return _arm(deadline);
    _over = true;
    _onQuiet();
  }
}

/// A process and everything it started: on Windows killing only the process
/// leaves its children (an agent's MCP server, a shell's program) running.
class _ProcessTree {
  _ProcessTree(this.process) {
    process.exitCode.then((_) => exited = true);
  }

  final Process process;
  var exited = false;
  Future<void>? _killing;

  /// Kills the whole tree once, and waits a while for the process to exit.
  Future<void> kill() => _killing ??= _kill();

  /// Its exit code, killing the tree when it takes longer than [grace].
  Future<int> exit(Duration grace) async {
    try {
      return await process.exitCode.timeout(grace);
    } on TimeoutException {
      await kill();
      return process.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    }
  }

  Future<void> _kill() async {
    if (exited) return;
    const patience = Duration(seconds: 5);
    var children = const <int>[];
    if (Platform.isWindows) {
      try {
        // Ends the process and all it started, as long as it is still alive to name them.
        await Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']).timeout(patience);
      } catch (_) {
        // No taskkill, or a hung one: the process itself still goes below.
      }
    } else {
      // Named before the process dies: then they belong to init.
      children = await _descendants(process.pid);
      for (final pid in children) {
        Process.killPid(pid);
      }
    }
    process.kill();
    try {
      await process.exitCode.timeout(patience);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      for (final pid in children) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
  }

  /// The pids of every process below [root], from `ps`; none when it fails.
  static Future<List<int>> _descendants(int root) async {
    try {
      final r = await Process.run('ps', ['-A', '-o', 'pid=', '-o', 'ppid=']).timeout(const Duration(seconds: 5));
      final children = <int, List<int>>{};
      for (final line in '${r.stdout}'.split('\n')) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length != 2) continue;
        final pid = int.tryParse(parts[0]), ppid = int.tryParse(parts[1]);
        if (pid != null && ppid != null) (children[ppid] ??= []).add(pid);
      }
      final found = <int>[];
      final todo = [root];
      while (todo.isNotEmpty) {
        for (final child in children[todo.removeLast()] ?? const <int>[]) {
          if (found.contains(child)) continue;
          found.add(child);
          todo.add(child);
        }
      }
      return found;
    } catch (_) {
      return const [];
    }
  }
}

/// Strips one outer ``` fence from a reply while it streams. It holds back
/// only what could still turn out to be a fence: the start until its first
/// line is known, and the last line with text in it, with the blank lines
/// before that line, while that line could still be the closing fence; and
/// the whitespace at the end.
class Unfence {
  bool? _fenced;

  /// The closing fence: as many backticks as the opening one has.
  var _fence = '```';
  var _held = '';

  /// Whether the text given out so far stops partway through a line.
  var _midLine = false;

  /// Whether the reply's first line break is `\r\n`; null until there is one.
  bool? _crlf;

  /// Takes the next piece of the reply; returns the text that is safe to write.
  String add(String chunk) {
    _held += chunk;
    if (_crlf == null) {
      // A `\r` is whitespace, so the one before the first line break is still held.
      final eol = _held.indexOf('\n');
      if (eol >= 0) _crlf = eol > 0 && _held.codeUnitAt(eol - 1) == 0x0D;
    }
    if (_fenced == null) {
      final start = _held.trimLeft();
      if (start.isEmpty || '```'.startsWith(start)) return '';
      if (!start.startsWith('```')) {
        _fenced = false;
        // Drops the blank lines before the first line, but not that line's indent.
        _held = _held.substring(_held.lastIndexOf('\n', _held.length - start.length) + 1);
      } else {
        final eol = start.indexOf('\n');
        if (eol < 0) return '';
        _fenced = true;
        var ticks = 0;
        while (ticks < start.length && start.codeUnitAt(ticks) == 0x60) {
          ticks++;
        }
        _fence = '`' * ticks;
        _held = start.substring(eol + 1);
      }
    }
    final keep = _keep(_held);
    if (keep == 0) return '';
    final out = _held.substring(0, keep);
    _held = _held.substring(keep);
    _midLine = !out.endsWith('\n');
    return out;
  }

  /// The rest of the reply, without a closing fence, ending in a newline.
  String close() {
    final rest = _held.trimRight();
    final fenced = _fenced;
    _held = '';
    // Only an opening fence, and nothing after it.
    if (fenced == null && rest.trimLeft().startsWith('```')) return '';
    final eol = _crlf == true ? '\r\n' : '\n';
    final end = _midLine ? eol : '';
    if (fenced == true && rest.substring(rest.lastIndexOf('\n') + 1).trim() == _fence) return end;
    return rest.isEmpty ? end : '$rest$eol';
  }

  /// How much of [text] can go out now.
  int _keep(String text) {
    final start = _tailStart(text);
    if (_fenced == true) {
      final last = text.substring(start).trim();
      final line = last.substring(last.lastIndexOf('\n') + 1).trim();
      // It could still be the closing fence: hold it, and the blank lines before it.
      if (_fence.startsWith(line)) return start;
    }
    // Only the whitespace at the end, which close trims.
    return text.trimRight().length;
  }

  /// Where the held-back tail of [text] starts: after the line break that
  /// ends the last line with text in it before its final such line.
  static int _tailStart(String text) {
    var i = text.trimRight().lastIndexOf('\n');
    while (i >= 0) {
      final before = i == 0 ? -1 : text.lastIndexOf('\n', i - 1);
      if (text.substring(before + 1, i).trim().isNotEmpty) break;
      i = before;
    }
    return i + 1;
  }
}

/// Runs at most [size] tasks at once; the rest wait their turn in order.
class Pool {
  Pool(int size) : size = size < 1 ? 1 : size;

  final int size;
  var _running = 0;
  final _waiting = Queue<Completer<bool>>();

  /// How many tasks run now.
  int get running => _running;

  /// How many tasks wait for a slot.
  int get waiting => _waiting.length;

  /// Runs [task] once a slot is free, after the tasks that came before it.
  /// Completing [cancel] while it waits takes it out of the line: it never
  /// runs, and this throws [ClaudeException] `stopped`.
  Future<T> run<T>(Future<T> Function() task, {Future<void>? cancel}) async {
    if (_running < size) {
      _running++;
    } else {
      final turn = Completer<bool>();
      _waiting.add(turn);
      void leave() {
        if (!turn.isCompleted && _waiting.remove(turn)) turn.complete(false);
      }

      unawaited(cancel?.then((_) => leave(), onError: (_) => leave()));
      if (!await turn.future) throw ClaudeException('stopped', 'stopped before it started');
    }
    try {
      return await task();
    } finally {
      // Hand the slot straight to the next task, or give it back.
      if (_waiting.isNotEmpty) {
        _waiting.removeFirst().complete(true);
      } else {
        _running--;
      }
    }
  }
}
