/// Measures the servers' own overhead against a real in-process uide hub,
/// with test/fake_claude.dart standing in for Claude Code: tool call
/// round trips, read, edit latency (call to done), stream throughput at
/// cps 0, writer queueing (in-process writers, then fake writer processes)
/// and agent start-up. Read and edit are also timed straight on the hub and
/// in docs.dart alone, and process benches time the fake on its own, so the
/// table shows what the server adds on top. Prints one table to stdout;
/// progress goes to stderr.
///
/// usage: dart tool/bench.dart [flags], from continues/ (see [usage]).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:continues/continues.dart';
import 'package:continues/src/docs.dart';
import 'package:uide_server/client.dart';
import 'package:uide_server/uide_server.dart';

const usage = '''
usage: dart tool/bench.dart [flags]

  --n <count>         samples for call, read and edit (default 50)
  --size <chars>      chars per stream (default 1000000)
  --streams <count>   streams per kind (default 5)
  --writers <count>   files per write call (default 16)
  --jobs <count>      writers and agents run at once (default 4)
  --agents <count>    agents started in one call (default 4)
  --runs <count>      bare fake runs, rounds of fake writers and
                      one-at-a-time agents (default 5)
  --only <names>      comma-separated benches: call, read, edit, stream,
                      writers, spawn, writers-process, agents (default all)
  --fake <path>       the fake claude (default test/fake_claude.dart)
  --no-snapshot       run the fake from source instead of a kernel snapshot
  -h, --help          show this''';

Future<void> main(List<String> args) async {
  final BenchOptions options;
  try {
    options = BenchOptions.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$usage');
    exitCode = 64;
    return;
  }
  if (options.help) {
    print(usage);
    return;
  }
  try {
    print(formatTable(await runBenches(options, log: stderr.writeln)));
  } catch (e) {
    stderr.writeln('bench failed: $e');
    exitCode = 1;
  }
}

class BenchOptions {
  const BenchOptions({
    this.n = 50,
    this.size = 1000000,
    this.streams = 5,
    this.writers = 16,
    this.jobs = 4,
    this.agents = 4,
    this.runs = 5,
    this.only = const {...benches},
    this.fake,
    this.snapshot = true,
    this.help = false,
  });

  /// Every bench, in the order they run.
  static const benches = ['call', 'read', 'edit', 'stream', 'writers', 'spawn', 'writers-process', 'agents'];

  /// The benches that start fake Claude Code processes.
  static const processBenches = {'spawn', 'writers-process', 'agents'};

  final int n, size, streams, writers, jobs, agents, runs;
  final Set<String> only;
  final String? fake;
  final bool snapshot, help;

  /// Reads [args]; a bad one throws [FormatException].
  factory BenchOptions.parse(List<String> args) {
    const defaults = BenchOptions();
    final ints = <String, int>{};
    Set<String>? only;
    String? fake;
    var snapshot = true, help = false;
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      final eq = arg.indexOf('=');
      final flag = arg.startsWith('--') && eq > 0 ? arg.substring(0, eq) : arg;
      String value() {
        if (eq > 0 && arg.startsWith('--')) return arg.substring(eq + 1);
        if (i + 1 >= args.length) throw FormatException('$flag needs a value');
        return args[++i];
      }

      switch (flag) {
        case '-h' || '--help':
          help = true;
        case '--no-snapshot':
          snapshot = false;
        case '--fake':
          fake = value();
        case '--only':
          only = {for (final name in value().split(',')) if (name.trim().isNotEmpty) name.trim()};
          final unknown = only.difference(benches.toSet());
          if (unknown.isNotEmpty) throw FormatException('unknown bench: ${unknown.join(', ')} (known: ${benches.join(', ')})');
          if (only.isEmpty) throw const FormatException('--only needs at least one bench');
        case '--n' || '--size' || '--streams' || '--writers' || '--jobs' || '--agents' || '--runs':
          final text = value();
          final count = int.tryParse(text);
          if (count == null || count < 1) throw FormatException('$flag must be a whole number >= 1, not "$text"');
          ints[flag.substring(2)] = count;
        default:
          throw FormatException('unknown flag: $arg');
      }
    }
    return BenchOptions(
      n: ints['n'] ?? defaults.n,
      size: ints['size'] ?? defaults.size,
      streams: ints['streams'] ?? defaults.streams,
      writers: ints['writers'] ?? defaults.writers,
      jobs: ints['jobs'] ?? defaults.jobs,
      agents: ints['agents'] ?? defaults.agents,
      runs: ints['runs'] ?? defaults.runs,
      only: only ?? defaults.only,
      fake: fake,
      snapshot: snapshot,
      help: help,
    );
  }
}

/// One line of the table: [samples] summed up, and a [note] on what they mean.
class Row {
  Row(this.name, this.samples, [this.note = '']);

  final String name;
  final List<Duration> samples;
  final String note;

  late final stats = Stats(samples);

  List<String> cells() => samples.isEmpty
      ? [name, '0', '-', '-', '-', '-', note]
      : [
          name,
          '${stats.n}',
          formatDuration(stats.mean),
          formatDuration(stats.percentile(0.5)),
          formatDuration(stats.percentile(0.95)),
          formatDuration(stats.max),
          note,
        ];
}

class Stats {
  Stats(Iterable<Duration> samples) : sorted = [...samples]..sort();

  final List<Duration> sorted;

  int get n => sorted.length;
  Duration get min => sorted.first;
  Duration get max => sorted.last;
  Duration get mean => Duration(microseconds: sorted.fold(0, (sum, d) => sum + d.inMicroseconds) ~/ n);

  /// The nearest-rank [p] percentile, 0 < [p] <= 1.
  Duration percentile(double p) => sorted[(p * n).ceil().clamp(1, n) - 1];
}

/// [d] in ms, or s from 10 s up, with three significant digits or so.
String formatDuration(Duration d) {
  final ms = d.inMicroseconds / 1000;
  if (ms >= 10000) return '${(ms / 1000).toStringAsFixed(1)}s';
  if (ms >= 1000) return '${(ms / 1000).toStringAsFixed(2)}s';
  if (ms >= 100) return '${ms.toStringAsFixed(0)}ms';
  if (ms >= 10) return '${ms.toStringAsFixed(1)}ms';
  return '${ms.toStringAsFixed(2)}ms';
}

/// [chars] in [d] as chars per second.
String formatRate(int chars, Duration d) {
  if (d.inMicroseconds <= 0) return 'instant';
  final rate = chars * 1e6 / d.inMicroseconds;
  if (rate >= 1e6) return '${(rate / 1e6).toStringAsFixed(1)}M chars/s';
  if (rate >= 1e3) return '${(rate / 1e3).toStringAsFixed(1)}k chars/s';
  return '${rate.toStringAsFixed(0)} chars/s';
}

/// [rows] as an aligned table: names and notes left, numbers right.
String formatTable(List<Row> rows) {
  const head = ['bench', 'n', 'mean', 'p50', 'p95', 'max', 'note'];
  final cells = [head, for (final r in rows) r.cells()];
  final widths = [for (var c = 0; c < head.length; c++) cells.map((row) => row[c].length).reduce(max)];
  String line(List<String> row) => [
    for (var c = 0; c < row.length; c++)
      c == 0 || c == row.length - 1 ? row[c].padRight(widths[c]) : row[c].padLeft(widths[c]),
  ].join('  ').trimRight();
  return [line(head), line([for (final w in widths) '-' * w]), for (final row in cells.skip(1)) line(row)].join('\n');
}

/// Runs the benches [options] picks against a fresh hub and returns a row each.
Future<List<Row>> runBenches(BenchOptions options, {void Function(String line)? log}) async {
  final say = log ?? (_) {};
  final dir = await Directory.systemTemp.createTemp('bench');
  final work = await Directory.systemTemp.createTemp('bench-log');
  final hub = await UideServer.start(root: dir.path, port: 0);
  Future<HubInfo> discover() async => hub.info;
  final rows = <Row>[];
  bool on(String bench) => options.only.contains(bench);
  try {
    if (['call', 'read', 'edit', 'stream'].any(on)) {
      final d = Driver(ContinuesServer(name: 'bench', cps: 0, discover: discover));
      final raw = await IdeClient.connect(url: hub.wsUri, name: 'bench-raw');
      try {
        await d.call('files');
        if (on('call')) rows.add(await _callRow(d, options, say));
        if (on('read')) rows.addAll(await _readRows(d, raw, options, say));
        if (on('edit')) rows.addAll(await _editRows(d, raw, options, say));
        if (on('stream')) rows.addAll(await _streamRows(d, options, say));
      } finally {
        await d.close();
        await raw.close();
      }
    }
    if (on('writers')) rows.add(await _writerRow(options, discover, say));
    if (options.only.any(BenchOptions.processBenches.contains)) {
      final fake = [...await _fakeCommand(options, work, say), work.path];
      Duration? writerSpawn, agentSpawn;
      if (on('spawn')) {
        final spawned = await _spawnRows(fake, work, options, say);
        rows.addAll(spawned);
        writerSpawn = spawned.first.stats.percentile(0.5);
        agentSpawn = spawned.last.stats.percentile(0.5);
      }
      if (on('writers-process')) rows.add(await _writerProcessRow(fake, writerSpawn, options, discover, say));
      if (on('agents')) rows.addAll(await _agentRows(fake, agentSpawn, options, discover, say));
    }
  } finally {
    await hub.close();
    for (final d in [dir, work]) {
      try {
        await d.delete(recursive: true);
      } on FileSystemException {
        // A process that just ended can hold a file a moment longer on Windows.
      }
    }
  }
  return rows;
}

Future<Row> _callRow(Driver d, BenchOptions o, void Function(String) say) async {
  say('call: ${o.n} x wait 0');
  final samples = <Duration>[];
  for (var i = 0; i < o.n; i++) {
    final clock = Stopwatch()..start();
    await d.call('wait', {'ms': 0});
    samples.add(clock.elapsed);
  }
  return Row('call (wait 0)', samples, 'MCP round trip, no hub');
}

/// [n] timings of [run], after one untimed run.
Future<List<Duration>> _time(int n, FutureOr<void> Function(int i) run) async {
  await run(0);
  final samples = <Duration>[];
  for (var i = 1; i <= n; i++) {
    final clock = Stopwatch()..start();
    await run(i);
    samples.add(clock.elapsed);
  }
  return samples;
}

Future<List<Row>> _readRows(Driver d, IdeClient raw, BenchOptions o, void Function(String) say) async {
  final rows = <Row>[];
  for (final lines in [200, 20000]) {
    final path = 'read$lines.txt', text = benchText(lines);
    say('read: ${o.n} x $path');
    await d.job('rewrite', {'path': path, 'text': text});
    rows.add(Row('read, $lines lines', await _time(o.n, (_) => d.call('read', {'path': path})), '${text.length} chars, followed'));
    if (lines < 20000) continue;
    rows.add(Row('  hub read, $lines lines', await _time(o.n, (_) => raw.call('read', {'path': path})), 'IdeClient straight to the hub'));
    rows.add(Row('  numbered(), $lines lines', await _time(o.n, (_) => numbered(text)), 'docs.dart alone'));
  }
  return rows;
}

Future<List<Row>> _editRows(Driver d, IdeClient raw, BenchOptions o, void Function(String) say) async {
  final rows = <Row>[];
  for (final lines in [200, 20000]) {
    final path = 'edit$lines.txt';
    say('edit: ${o.n} x $path');
    await d.job('rewrite', {'path': path, 'text': benchText(lines)});
    Map<String, Object?> edit(int i) => {
      'path': path,
      'edits': [
        {'old': 'mark $i\n', 'new': 'mark ${i + 1}\n'},
      ],
    };
    await d.job('edit', edit(0));
    final samples = [for (var i = 1; i <= o.n; i++) await d.job('edit', edit(i))];
    rows.add(Row('edit, $lines lines', samples, 'call to done, followed'));
    final hubPath = 'raw$lines.txt';
    await raw.write(hubPath, benchText(lines));
    final hub = await _time(o.n, (i) => raw.edit(hubPath, (edit(i)['edits']! as List).cast<Map<String, Object?>>()));
    rows.add(Row('  hub edit, $lines lines', hub, 'IdeClient straight to the hub'));
    final doc = Doc(path, benchText(lines), 1);
    final local = await _time(o.n, (_) => exactEdits(doc, (edit(0)['edits']! as List).cast<Map<String, Object?>>()));
    rows.add(Row('  exactEdits(), $lines lines', local, 'docs.dart alone'));
  }
  return rows;
}

Future<List<Row>> _streamRows(Driver d, BenchOptions o, void Function(String) say) async {
  // Every line but the mark is over 40 chars.
  final text = benchText(o.size ~/ 40 + 2).substring(0, o.size);
  say('stream: ${o.streams} x rewrite and type of ${o.size} chars');
  await d.job('rewrite', {'path': 'stream.txt', 'text': text});
  final rewrites = [for (var i = 0; i < o.streams; i++) await d.job('rewrite', {'path': 'stream.txt', 'text': text})];
  final types = [for (var i = 0; i < o.streams; i++) await d.job('type', {'path': 'type$i.txt', 'text': text})];
  String note(List<Duration> samples) => '${o.size} chars, ${formatRate(o.size, Stats(samples).percentile(0.5))} at p50';
  return [Row('rewrite at cps 0', rewrites, note(rewrites)), Row('type into a new file', types, note(types))];
}

Future<Row> _writerRow(BenchOptions o, Future<HubInfo> Function() discover, void Function(String) say) async {
  const rounds = 3;
  say('writers: $rounds x ${o.writers} in-process writers, ${o.jobs} at once');
  final d = Driver(ParallelServer(claude: _Instant(), jobs: o.jobs, name: 'bench-writers', discover: discover));
  try {
    final samples = <Duration>[], walls = <Duration>[];
    for (var round = 0; round < rounds; round++) {
      final (each, wall) = await d.jobs('write', _writeArgs('in$round', o.writers));
      samples.addAll(each);
      walls.add(wall);
    }
    return Row('writers in-process (${o.writers} files, ${o.jobs} jobs)', samples,
        'per file, call to done; all done ${formatDuration(Stats(walls).percentile(0.5))} at p50');
  } finally {
    await d.close();
  }
}

Future<List<Row>> _spawnRows(List<String> fake, Directory work, BenchOptions o, void Function(String) say) async {
  say('spawn: ${o.runs} x the bare fake, as a writer and as an agent');
  final mcp = File('${work.path}/bare-mcp.json')..writeAsStringSync('{"mcpServers": {}}');
  final writer = <Duration>[], agent = <Duration>[];
  await _spawn(fake, [], 'YOUR FILE: warm.html\n');
  for (var i = 0; i < o.runs; i++) {
    writer.add(await _spawn(fake, [], 'YOUR FILE: a$i.html\n'));
    agent.add(await _spawn(fake, ['--mcp-config', mcp.path], 'YOU ARE: bare$i\n'));
  }
  return [Row('fake writer, bare', writer, 'process start to exit'), Row('fake agent, bare', agent, 'process start to exit')];
}

Future<Row> _writerProcessRow(
  List<String> fake,
  Duration? spawn,
  BenchOptions o,
  Future<HubInfo> Function() discover,
  void Function(String) say,
) async {
  say('writers-process: ${o.runs} x ${o.writers} fake writer processes, ${o.jobs} at once');
  final d = Driver(ParallelServer(claude: ClaudeCode(command: fake), jobs: o.jobs, name: 'bench-procs', discover: discover));
  try {
    final samples = <Duration>[], walls = <Duration>[];
    for (var round = 0; round < o.runs; round++) {
      final (each, wall) = await d.jobs('write', _writeArgs('proc$round', o.writers));
      samples.addAll(each);
      walls.add(wall);
    }
    final rounds = (o.writers / o.jobs).ceil();
    final ideal = spawn == null ? '' : '; $rounds rounds of a bare writer: ${formatDuration(spawn * rounds)}';
    return Row('writers, fake processes (${o.writers} files, ${o.jobs} jobs)', samples,
        'all done ${formatDuration(Stats(walls).percentile(0.5))} at p50$ideal');
  } finally {
    await d.close();
  }
}

Future<List<Row>> _agentRows(
  List<String> fake,
  Duration? spawn,
  BenchOptions o,
  Future<HubInfo> Function() discover,
  void Function(String) say,
) async {
  say('agents: ${o.runs} one at a time, then ${o.agents} at once');
  final d = Driver(SuperServer(claude: ClaudeCode(command: fake), agentServer: ['agent-server'], jobs: o.jobs, name: 'bench-lead', discover: discover));
  try {
    Map<String, Object?> args(List<String> names) => {
      'task': 'bench',
      'agents': [for (final name in names) {'name': name, 'goal': 'report at once'}],
    };
    await d.job('agents', args(['warm']));
    final one = [for (var i = 0; i < o.runs; i++) await d.job('agents', args(['solo$i']))];
    final (many, wall) = await d.jobs('agents', args([for (var i = 0; i < o.agents; i++) 'team$i']));
    final over = spawn == null ? '' : '; ${formatDuration(Stats(one).percentile(0.5) - spawn)} over a bare agent at p50';
    return [
      Row('agent start-up, one at a time', one, 'call to done$over'),
      Row('agents, ${o.agents} at once (${o.jobs} jobs)', many, 'all done ${formatDuration(wall)}'),
    ];
  } finally {
    await d.close();
  }
}

Map<String, Object?> _writeArgs(String prefix, int files) => {
  'task': 'bench',
  'contract': 'none',
  'files': [for (var i = 0; i < files; i++) {'path': 'w/$prefix-$i.html', 'purpose': 'a page'}],
};

/// [lines] lines of code-like text, with one `mark 0` line in the middle.
String benchText(int lines) => [
  for (var i = 1; i <= lines; i++)
    i == (lines + 1) ~/ 2 ? 'mark 0\n' : '  final value$i = compute($i, "line $i of the sample");\n',
].join();

/// The command that runs the fake: a kernel snapshot of it when [BenchOptions.snapshot], so
/// every process skips compiling it.
Future<List<String>> _fakeCommand(BenchOptions o, Directory work, void Function(String) say) async {
  final source = o.fake ?? _findFake();
  if (o.snapshot) {
    final out = '${work.path}${Platform.pathSeparator}fake_claude.dill';
    say('compiling $source');
    final r = await Process.run(Platform.resolvedExecutable, ['compile', 'kernel', source, '-o', out]);
    if (r.exitCode == 0) return [Platform.resolvedExecutable, out];
    say('could not compile it, so it runs from source: ${'${r.stderr}'.trim()}');
  }
  return [Platform.resolvedExecutable, source];
}

String _findFake() {
  final script = Platform.script;
  for (final file in [
    File('test/fake_claude.dart'),
    if (script.scheme == 'file') File.fromUri(script.resolve('../test/fake_claude.dart')),
  ]) {
    if (file.existsSync()) return file.absolute.path;
  }
  throw StateError('cannot find test/fake_claude.dart: run from continues/ or pass --fake');
}

/// Runs [fake] with [flags] on [prompt], start to exit.
Future<Duration> _spawn(List<String> fake, List<String> flags, String prompt) async {
  final clock = Stopwatch()..start();
  final p = await Process.start(fake.first, [...fake.skip(1), ...flags]);
  p.stdin.write(prompt);
  await p.stdin.close();
  await Future.wait([p.stdout.drain<void>(), p.stderr.drain<void>()]);
  final code = await p.exitCode;
  if (code != 0) throw StateError('the fake exited with $code');
  return clock.elapsed;
}

/// A writer that answers at once, in a few chunks, so only the server is timed.
class _Instant extends ClaudeCode {
  _Instant() : super(command: const ['unused']);

  static final _reply = '<p>${'x' * 60}</p>\n' * 20;

  @override
  Future<void> write(String prompt, void Function(String text) onText, {String system = '', String? model}) async {
    for (var i = 0; i < _reply.length; i += 400) {
      onText(_reply.substring(i, min(i + 400, _reply.length)));
    }
  }
}

/// Drives a server the way Claude Code does over stdio, and notes when each
/// job's done, failed or skipped line first shows up in a result.
class Driver {
  Driver(ContinuesServer server) {
    done = server.serve(_in.stream, _onFrame);
  }

  static const timeout = Duration(minutes: 2);
  static final _ended = RegExp(r'^(done|failed|skipped) #(\d+)\b.*$', multiLine: true);
  static final _queued = RegExp(r'^queued #(\d+)', multiLine: true);

  final clock = Stopwatch()..start();

  /// Each job's end line and when it came in, on [clock].
  final ended = <int, ({String line, Duration at})>{};

  final _in = StreamController<String>();
  final _replies = <Object?, Completer<Map<String, Object?>>>{};
  late final Future<void> done;
  var _ids = 0;

  void _onFrame(String line) {
    final m = jsonDecode(line) as Map<String, Object?>;
    _replies.remove(m['id'])?.complete(m);
  }

  /// Calls [tool] and returns its text; an error result throws.
  Future<String> call(String tool, [Map<String, Object?> args = const {}]) async {
    final id = ++_ids;
    final reply = _replies[id] = Completer();
    _in.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'tools/call',
      'params': {'name': tool, 'arguments': args},
    }));
    final m = await reply.future.timeout(timeout);
    final r = m['result'];
    if (r is! Map) throw StateError('$tool: ${m['error']}');
    final text = ((r['content']! as List).single as Map)['text']! as String;
    final at = clock.elapsed;
    for (final end in _ended.allMatches(text)) {
      ended.putIfAbsent(int.parse(end[2]!), () => (line: end[0]!, at: at));
    }
    if (r['isError'] == true) throw StateError('$tool failed: $text');
    return text;
  }

  /// Calls [tool], which queues one job, and times it from the call to its done line.
  Future<Duration> job(String tool, Map<String, Object?> args) async {
    final (each, _) = await jobs(tool, args);
    return each.single;
  }

  /// Calls [tool] and times each job it queues, and all of them, from the call to their done lines.
  Future<(List<Duration>, Duration)> jobs(String tool, Map<String, Object?> args) async {
    final start = clock.elapsed;
    final text = await call(tool, args);
    final ids = [for (final m in _queued.allMatches(text)) int.parse(m[1]!)];
    if (ids.isEmpty) throw StateError('$tool queued nothing: $text');
    final deadline = start + timeout;
    while (!ids.every(ended.containsKey)) {
      final left = deadline - clock.elapsed;
      if (left <= Duration.zero) {
        throw StateError('never saw the end of ${[for (final id in ids) if (!ended.containsKey(id)) '#$id'].join(', ')}');
      }
      await call('wait', {'ms': min(left.inMilliseconds, 30000)});
    }
    for (final id in ids) {
      final line = ended[id]!.line;
      if (!line.startsWith('done')) throw StateError(line);
    }
    final each = [for (final id in ids) ended[id]!.at - start];
    return (each, each.reduce((a, b) => a > b ? a : b));
  }

  Future<void> close() async {
    await _in.close();
    await done;
  }
}
