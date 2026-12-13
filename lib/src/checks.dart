part of '../continues.dart';

/// A command the lead lets its agents run with `check`: a build, the tests,
/// a linter. Agents only name it; they never add or change one.
class _Check {
  _Check(this.name, this.run, this.cwd);

  final String name;

  /// The program and its arguments.
  final List<String> run;

  /// The folder it runs in, repo-relative; '' for the workspace root.
  final String cwd;

  /// The check as the agents' prompts show it: `test: dart test in pkg/`.
  String get shown => '$name: ${run.join(' ')}${cwd.isEmpty ? '' : ' in $cwd/'}';

  Map<String, Object?> toJson() => {'name': name, 'run': run, if (cwd.isNotEmpty) 'cwd': cwd};

  /// [raw], the `checks` of an `agents` call, as checks with distinct names.
  static List<_Check> list(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) throw _Failure('bad_input: checks must be a list of {name, run, cwd?}');
    final checks = <_Check>[];
    for (final c in raw) {
      final check = _parse(c);
      if (checks.any((d) => d.name == check.name)) throw _Failure('bad_input: the check ${check.name} is listed twice');
      checks.add(check);
    }
    return checks;
  }

  static _Check _parse(Object? c) {
    if (c is! Map) throw _Failure('bad_input: each entry in checks must be an object');
    final name = c['name'], run = c['run'], cwd = c['cwd'] ?? '';
    if (name is! String || !_AgentTeam._agentName.hasMatch(name)) {
      throw _Failure('bad_input: checks: $name: check names use only letters, digits, - and _');
    }
    if (run is! List || run.isEmpty || run.any((a) => a is! String) || (run.first as String).trim().isEmpty) {
      throw _Failure('bad_input: checks: $name: run must be a non-empty list of strings, the program first');
    }
    final dir = cwd is String ? _repoPath(cwd) : null;
    if (dir == null) throw _Failure('bad_input: checks: $name: cwd must be a repo-relative folder');
    return _Check(name, run.cast<String>(), dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir);
  }
}

/// What the server that starts an agent tells that agent's server, as JSON
/// in the [AgentServer.configVariable] environment variable: the checks it
/// may run, the files it may change, and who owns the rest.
/// Claude Code's own tools the lead may give agents on top of Read, Glob and
/// Grep. Write and Edit stay out: files change only through the hub, so the
/// others see it live and owns hold.
const _extraTools = ['Bash', 'WebFetch', 'WebSearch'];

/// [raw], the `tools` of an `agents` call or a config: some of
/// [_extraTools], each once; null is none.
List<String> _toolsOf(Object? raw) {
  if (raw == null) return const [];
  if (raw is! List || raw.any((t) => t is! String || !_extraTools.contains(t))) {
    throw _Failure('bad_input: tools must be a list of ${_extraTools.join(', ')}');
  }
  return [for (final t in _extraTools) if (raw.contains(t)) t];
}

class _AgentConfig {
  const _AgentConfig({
    this.root = '',
    this.lead = '',
    this.checks = const [],
    this.owns = const [],
    this.owners = const {},
    this.tools = const [],
  });

  /// The workspace root the checks run under; '' leaves it to the hub, or the
  /// current folder.
  final String root;

  /// Who started the agent: the one to ask about a file nobody owns.
  final String lead;

  final List<_Check> checks;

  /// The files and folders (ending in "/") the agent may change; empty lets
  /// it change any file.
  final List<String> owns;

  /// What each agent on the team owns, by hub name, the agent itself and the
  /// agents above it included.
  final Map<String, List<String>> owners;

  /// Claude Code's own tools the agent gets on top of Read, Glob and Grep,
  /// such as Bash; see [_extraTools].
  final List<String> tools;

  /// Nothing to tell: no checks, no extra tools, and free to change any file.
  bool get isEmpty => checks.isEmpty && owns.isEmpty && tools.isEmpty;

  String get checkNames => [for (final c in checks) c.name].join(', ');

  String encode() => jsonEncode({
    'root': root,
    'lead': lead,
    'checks': [for (final c in checks) c.toJson()],
    'owns': owns,
    'owners': owners,
    if (tools.isNotEmpty) 'tools': tools,
  });

  /// Throws [FormatException] for anything but what [encode] writes; null or
  /// blank is the empty config.
  static _AgentConfig decode(String? json) {
    if (json == null || json.trim().isEmpty) return const _AgentConfig();
    final Object? m;
    try {
      m = jsonDecode(json);
    } on FormatException catch (e) {
      throw FormatException('${AgentServer.configVariable} is not JSON: ${e.message}', json);
    }
    final owners = m is Map ? m['owners'] ?? const {} : null;
    if (m is! Map || m['root'] is! String? || m['lead'] is! String? || owners is! Map) {
      throw FormatException('${AgentServer.configVariable} is not an agent config', json);
    }
    try {
      return _AgentConfig(
        root: m['root'] as String? ?? '',
        lead: m['lead'] as String? ?? '',
        checks: _Check.list(m['checks']),
        owns: _ownsOf(m['owns'], 'owns'),
        owners: {for (final MapEntry(:key, :value) in owners.entries) '$key': _ownsOf(value, '$key')},
        tools: _toolsOf(m['tools']),
      );
    } on _Failure catch (e) {
      throw FormatException('${AgentServer.configVariable}: ${e.message}', json);
    }
  }
}

/// [path] with forward slashes, no "." segments or doubled slashes, and ".."
/// folded in, the way the hub reads it; a folder keeps its trailing "/", and
/// one that ends in "." or ".." gets one. Null when it is absolute or climbs
/// out of the workspace.
String? _repoPath(String path) {
  final unix = path.replaceAll('\\', '/');
  if (unix.startsWith('/') || unix.contains(':') || unix.contains('\x00')) return null;
  final segments = <String>[];
  final parts = unix.split('/');
  final folder = const ['', '.', '..'].contains(parts.last);
  for (final s in parts) {
    if (s.isEmpty || s == '.') continue;
    if (s != '..') {
      segments.add(s);
    } else if (segments.isEmpty) {
      return null;
    } else {
      segments.removeLast();
    }
  }
  final joined = segments.join('/');
  return folder && joined.isNotEmpty ? '$joined/' : joined;
}

/// [raw], the `owns` of agent [who], as distinct repo-relative paths.
List<String> _ownsOf(Object? raw, String who) {
  if (raw == null) return const [];
  if (raw is! List || raw.any((p) => p is! String)) throw _Failure('bad_input: $who: owns must be a list of paths');
  final owns = <String>[];
  for (final p in raw.cast<String>()) {
    final path = _repoPath(p);
    if (path == null || path.isEmpty) throw _Failure('bad_input: $who: owns: "$p" is not a repo-relative file or folder');
    if (!owns.contains(path)) owns.add(path);
  }
  return owns;
}

/// How closely [owns] claims [path], a file or a folder: the length of the
/// longest entry that takes it in, a file itself and a folder everything in
/// it, or -1 when none does. Case does not count.
int _claim(List<String> owns, String path) {
  final p = path.toLowerCase();
  var best = -1;
  for (final o in owns) {
    final own = o.toLowerCase();
    if (own.length > best && (own.endsWith('/') ? p.startsWith(own) : p == own)) best = own.length;
  }
  return best;
}

bool _covers(List<String> owns, String path) => _claim(owns, path) >= 0;

/// Runs [check] under [root] and says how it ended, `exit <code> in <time>`
/// or killed at [timeout], then the end of its output. Only one check runs in
/// a folder at a time across every process on this machine, so parallel test
/// runs in one package never collide. [running] holds the process while it
/// runs, so the session can kill it; once [ended] says the session is over,
/// a check still waiting for its folder never starts.
Future<String> _runCheck(_Check check, String root, Duration timeout, Set<Process> running, bool Function() ended) async {
  final where = check.cwd.isEmpty ? root : check.cwd;
  final String dir;
  try {
    dir = await Directory(check.cwd.isEmpty ? root : '$root/${check.cwd}').resolveSymbolicLinks();
  } on FileSystemException {
    throw _Failure('not_found: ${check.name} runs in $where, which does not exist');
  }
  // A file resolves too, but no program starts in it.
  if (!await Directory(dir).exists()) throw _Failure('not_found: ${check.name} runs in $where, which is not a folder');
  final waiting = Stopwatch()..start();
  final lock = await _FolderLock.take(dir, timeout + const Duration(minutes: 1), ended);
  try {
    if (ended()) throw _Failure('stopped: the session ended before ${check.name} started');
    final waited = waiting.elapsed;
    final clock = Stopwatch()..start();
    final Process process;
    try {
      // flutter, dart and node can be .bat or .cmd shims on Windows, which only a shell runs.
      process = await Process.start(check.run.first, check.run.sublist(1),
          workingDirectory: dir, runInShell: Platform.isWindows);
    } on ProcessException catch (e) {
      throw _Failure('check_failed: ${check.name}: could not start ${check.run.first}: ${e.message}');
    }
    running.add(process);
    final out = _Tail();
    final reads = [
      for (final s in [process.stdout, process.stderr])
        s.transform(const Utf8Decoder(allowMalformed: true)).listen(out.add),
    ];
    try {
      // The session may have ended, and killed what ran, while this one started.
      if (ended()) unawaited(_killTree(process));
      unawaited(process.stdin.close().then<void>((_) {}, onError: (_) {}));
      final output = Future.wait([for (final r in reads) r.asFuture<void>().then<void>((_) {}, onError: (_) {})]);
      int? code;
      try {
        code = await process.exitCode.timeout(timeout);
      } on TimeoutException {
        await _killTree(process);
      }
      // Anything it left running can hold the pipes open.
      await output.timeout(const Duration(seconds: 5), onTimeout: () => const []);
      final how = code == null
          ? 'timeout after ${_checkTime(timeout)}: killed'
          : 'exit $code in ${_checkTime(clock.elapsed)}';
      final queue = waited.inSeconds >= 1 ? ', after waiting ${_checkTime(waited)} for another check in this folder' : '';
      final text = out.text;
      return '$how$queue${text.isEmpty ? ' (no output)' : '\n$text'}';
    } finally {
      running.remove(process);
      // Pipes a left-over child holds open would otherwise be read forever.
      for (final r in reads) {
        unawaited(r.cancel());
      }
    }
  } finally {
    await lock.release();
  }
}

String _checkTime(Duration t) =>
    t.inMinutes > 0 ? '${t.inMinutes}m${t.inSeconds % 60}s' : '${(t.inMilliseconds / 1000).toStringAsFixed(1)}s';

/// Kills [process] and everything it started, so no test runner or compiler
/// of a check is left running.
Future<void> _killTree(Process process) async {
  try {
    const patience = Duration(seconds: 10);
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/T', '/F', '/PID', '${process.pid}']).timeout(patience);
    } else {
      final pids = [process.pid];
      for (var i = 0; i < pids.length; i++) {
        final r = await Process.run('pgrep', ['-P', '${pids[i]}']).timeout(patience);
        pids.addAll('${r.stdout}'.split('\n').map((p) => int.tryParse(p.trim())).nonNulls);
      }
      for (final pid in pids) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
  } on ProcessException {
    // No taskkill or pgrep: the process itself still goes below.
  } on TimeoutException {
    // A hung taskkill or pgrep: the same.
  }
  process.kill(ProcessSignal.sigkill);
}

/// The end of a check's output as it streams in, cleaned up for reading: no
/// ANSI escapes or other control codes, and of a line redrawn with \r only
/// what a terminal shows in the end.
class _Tail {
  static const _lines = 80;
  static const _chars = 8000;

  /// How much raw output is kept, at most twice this.
  static const _keep = 64 * 1024;

  static final _ansi = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B\n]*(?:\x07|\x1B\\)?|[@-_])');
  static final _control = RegExp(r'[\x00-\x08\x0B-\x1F\x7F]');

  var _held = '';
  var _cut = false;

  void add(String chunk) {
    _held += chunk;
    if (_held.length <= 2 * _keep) return;
    final from = _held.indexOf('\n', _held.length - _keep);
    _held = from < 0 ? _held.substring(_whole(_held, _held.length - _keep)) : _held.substring(from + 1);
    _cut = true;
  }

  String get text {
    final lines = [
      for (final line in _held.replaceAll(_ansi, '').replaceAll('\r\n', '\n').split('\n'))
        line.split('\r').lastWhere((s) => s.isNotEmpty, orElse: () => '').replaceAll(_control, '').trimRight(),
    ];
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    var cut = _cut || lines.length > _lines;
    var text = lines.skip(lines.length > _lines ? lines.length - _lines : 0).join('\n');
    if (text.length > _chars) {
      final from = text.indexOf('\n', text.length - _chars);
      text = from < 0 ? text.substring(_whole(text, text.length - _chars)) : text.substring(from + 1);
      cut = true;
    }
    return cut ? '[earlier output cut]\n$text' : text;
  }

  /// [at], or the next index when [at] would split a surrogate pair of [s].
  static int _whole(String s, int at) =>
      at > 0 && at < s.length && (s.codeUnitAt(at) & 0xFC00) == 0xDC00 && (s.codeUnitAt(at - 1) & 0xFC00) == 0xD800
          ? at + 1
          : at;
}

/// A lock on a folder that holds across processes: an OS lock on a file in
/// the system temp named after the folder. The OS drops it when its holder
/// dies, so a crashed check never blocks the folder, and the file stays, so
/// no one deletes a lock another has just taken. Within this isolate the
/// takers queue up first, in the order they came, and the next one starts
/// the moment the last is done.
class _FolderLock {
  _FolderLock._(this._file, this._pass);

  final RandomAccessFile _file;
  final void Function() _pass;

  /// The turn the last taker of each lock file in this isolate ends with.
  static final _turns = <String, Future<void>>{};

  static const _poll = Duration(milliseconds: 200);

  /// Waits until [dir] is free, for at most [patience] (a check never holds
  /// it that long), or until [ended].
  static Future<_FolderLock> take(String dir, Duration patience, bool Function() ended) async {
    final sep = Platform.pathSeparator;
    final path = '${Directory.systemTemp.path}${sep}continues-check-${_fnv(dir.toLowerCase())}.lck';
    final clock = Stopwatch()..start();
    void giveUp() {
      if (ended()) throw _Failure('stopped: the session ended while waiting for $dir');
      if (clock.elapsed > patience) {
        throw _Failure('busy: other checks have run in $dir for ${_checkTime(clock.elapsed)}; try again later');
      }
    }

    final before = _turns[path];
    final turn = Completer<void>();
    _turns[path] = turn.future;
    // The next taker's turn comes once this one's and all before it are over,
    // even when this one gives up while an earlier one still holds the lock.
    void pass() {
      void done() {
        if (identical(_turns[path], turn.future)) _turns.remove(path);
        turn.complete();
      }

      if (before == null) {
        done();
      } else {
        unawaited(before.then((_) => done()));
      }
    }

    RandomAccessFile? file;
    try {
      var mine = before == null;
      if (before != null) unawaited(before.then((_) => mine = true));
      while (!mine) {
        giveUp();
        await before!.timeout(_poll, onTimeout: () {});
      }
      try {
        file = await File(path).open(mode: FileMode.append);
      } on FileSystemException catch (e) {
        throw _Failure('check_failed: cannot open $path: ${e.message}');
      }
      while (true) {
        try {
          await file.lock(FileLock.exclusive);
          break;
        } on FileSystemException {
          // Another process holds it.
          giveUp();
          await Future<void>.delayed(_poll);
        }
      }
      // Only for a person looking at the file.
      try {
        await file.truncate(0);
        await file.setPosition(0);
        await file.writeString('$pid $dir\n');
      } on FileSystemException {
        // The lock holds all the same.
      }
      return _FolderLock._(file, pass);
    } catch (_) {
      await file?.close().then<void>((_) {}, onError: (_) {});
      pass();
      rethrow;
    }
  }

  Future<void> release() async {
    try {
      await _file.unlock();
    } on FileSystemException {
      // Closing drops it too.
    }
    await _file.close().then<void>((_) {}, onError: (_) {});
    _pass();
  }
}

/// FNV-1a over [s]: the same in every process, unlike [String.hashCode].
String _fnv(String s) {
  var h = 0x811c9dc5;
  for (final unit in s.codeUnits) {
    h = ((h ^ unit) * 0x01000193) & 0xFFFFFFFF;
  }
  return h.toRadixString(16).padLeft(8, '0');
}
