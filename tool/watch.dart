/// Prints what happens on a uide hub, live: every read and write, stream,
/// message and thought, with who did it. Run one window for everything, or
/// one per agent with --who.
///
///   dart run tool/watch.dart [--who <name>[,<name>...]] [--kind <kind>[,<kind>...]]
///                            [--summary [<seconds>]] [--no-color] [--hub <ws url | folder>]
///
/// Without --hub it uses the nearest `.uide/hub.json` above the current folder,
/// and looks it up again on every reconnect, so a restarted hub on a new port
/// is found. --kind keeps only those kinds of event (see [kinds]); --summary
/// prints a table of counts per agent every N seconds (default 10) instead of
/// each event. Colors are off with --no-color, NO_COLOR, or when stdout is not
/// a terminal.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

const _colors = [36, 33, 35, 32, 34, 91, 92, 93, 94, 95, 96];

/// The event kinds --kind accepts. `other` is every event the watcher does
/// not know, shown by its name so new hub events are never silently lost.
const kinds = {'op', 'stream', 'msg', 'think', 'gone', 'presence', 'fs', 'error', 'other'};

/// Hub events that are noise in a terminal (per-document traffic for open
/// editors, which the watcher never opens) and are dropped even as `other`.
const _quiet = {'edit', 'reset', 'editors'};

/// The width of the name column; longer names are clipped with `…`.
const nameWidth = 14;

const usage =
    'usage: dart run tool/watch.dart [--who <name>[,<name>...]] [--kind <kind>[,<kind>...]]\n'
    '                                [--summary [<seconds>]] [--no-color] [--hub <ws url | folder>]\n'
    'kinds: op, stream, msg, think, gone, presence, fs, error, other';

/// The parsed command line.
class WatchOptions {
  WatchOptions({this.hub, Set<String>? who, Set<String>? kinds, this.summary, this.color = true})
    : who = who ?? {},
      kinds = kinds ?? {};

  final String? hub;

  /// Agent names to show; empty shows everyone.
  final Set<String> who;

  /// Event kinds to show; empty shows all.
  final Set<String> kinds;

  /// The summary period, or null to print each event.
  final Duration? summary;
  final bool color;
}

/// Parses [args]; throws a [FormatException] whose message says what is wrong.
WatchOptions parseArgs(List<String> args) {
  String? hub;
  final who = <String>{};
  final kindSet = <String>{};
  Duration? summary;
  var color = true;
  List<String> list(String s) => [for (final w in s.split(',')) if (w.trim().isNotEmpty) w.trim()];
  String value(int i) {
    if (i + 1 >= args.length || args[i + 1].startsWith('--')) throw FormatException('${args[i]} needs a value');
    return args[i + 1];
  }

  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    switch (a) {
      case '--hub':
        hub = value(i);
        i++;
      case '--who':
        who.addAll(list(value(i)));
        i++;
      case '--kind':
        for (final k in list(value(i))) {
          if (!kinds.contains(k)) throw FormatException('unknown kind "$k"');
          kindSet.add(k);
        }
        i++;
      case '--summary':
        var seconds = 10;
        if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
          final n = int.tryParse(args[++i]);
          if (n == null || n < 1) throw FormatException('--summary takes a whole number of seconds, got "${args[i]}"');
          seconds = n;
        }
        summary = Duration(seconds: seconds);
      case '--no-color':
        color = false;
      case '--help' || '-h':
        throw const FormatException('');
      default:
        throw FormatException('unknown argument "$a"');
    }
  }
  return WatchOptions(hub: hub, who: who, kinds: kindSet, summary: summary, color: color);
}

/// The kind --kind filters [ev] by.
String kindOf(Object? ev) => ev is String && kinds.contains(ev) && ev != 'other' ? ev : 'other';

/// Who an event is by: the actor, the sender of a message, or a name.
String actorOf(Map<String, Object?> e) => '${e['by'] ?? e['from'] ?? e['name'] ?? ''}';

/// Whether [e] passes the --who and --kind filters. Presence always passes
/// --who (it is the roster, not anyone's act), and a message passes when it
/// is to a watched name as well as from one.
bool passes(Map<String, Object?> e, {Set<String> who = const {}, Set<String> only = const {}}) {
  final ev = e['ev'];
  if (ev is String && _quiet.contains(ev)) return false;
  if (only.isNotEmpty && !only.contains(kindOf(ev))) return false;
  if (who.isEmpty || ev == 'presence') return true;
  return who.contains(actorOf(e)) || (ev == 'msg' && who.contains('${e['to']}'));
}

/// The text of one event, without time or name, or null when there is
/// nothing to say. Never throws on odd fields.
String? describe(Map<String, Object?> e, {bool color = true}) {
  String dim(String s) => color ? _dim(s) : s;
  final path = '${e['path'] ?? ''}';
  final ev = e['ev'];
  switch (ev) {
    case 'op':
      return '${e['op'] ?? '?'} $path'.trimRight();
    case 'stream':
      return switch (e['state']) {
        'begin' => 'typing into $path',
        'end' => 'done typing $path',
        'abort' => 'stopped typing $path${e['reason'] == null ? '' : ' (${clip('${e['reason']}', 80)})'}',
        final s => 'stream ${s ?? '?'} $path',
      };
    case 'msg':
      final to = e['to'];
      return 'says to ${to == '*' ? 'everyone' : to ?? '?'}: ${clip('${e['text'] ?? ''}')}';
    case 'think':
      return dim('${e['kind'] == 'tool' ? 'tool' : 'thinks'}: ${clip('${e['text'] ?? ''}')}');
    case 'gone':
      return e['to'] == null ? '$path deleted' : '$path moved to ${e['to']}';
    case 'presence':
      final clients = e['clients'];
      final names = [
        if (clients is List)
          for (final c in clients)
            if (c is Map && c['name'] != null) '${c['name']}',
      ];
      return dim('online: ${names.isEmpty ? 'nobody' : names.join(', ')}');
    case 'fs':
      final paths = e['paths'];
      final list = paths is List ? [for (final p in paths) '$p'] : const <String>[];
      if (list.isEmpty) return null;
      return dim('files changed: ${clip(list.join(', '), 120)}');
    case 'error':
      return 'error: ${clip('${e['message'] ?? e['code'] ?? e['error'] ?? ''}')}';
    case String() when !_quiet.contains(ev):
      return dim('$ev${path.isEmpty ? '' : ' $path'}');
    default:
      return null;
  }
}

/// One printed line for [e] at [now], or null when it is filtered out or
/// has nothing to say.
String? formatEvent(
  Map<String, Object?> e, {
  Set<String> who = const {},
  Set<String> only = const {},
  bool color = true,
  DateTime? now,
}) {
  if (!passes(e, who: who, only: only)) return null;
  final text = describe(e, color: color);
  if (text == null) return null;
  final t = now ?? DateTime.now();
  final time = '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';
  final by = actorOf(e);
  // Every line has the name column, blank when nobody, so texts align.
  final cell = nameCell(by);
  return '${color ? _dim(time) : time} ${by.isEmpty || !color ? cell : _paint(by, cell)} $text';
}

String _two(int n) => n.toString().padLeft(2, '0');

/// [s] on one line, at most [max] characters, never splitting a surrogate pair.
String clip(String s, [int max = 160]) {
  final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  final runes = one.runes;
  if (runes.length <= max) return one;
  return '${String.fromCharCodes(runes.take(max - 1))}…';
}

/// [name] padded or clipped to exactly [width] characters.
String nameCell(String name, [int width = nameWidth]) {
  final runes = name.runes.toList();
  if (runes.length <= width) return name + ' ' * (width - runes.length);
  return '${String.fromCharCodes(runes.take(width - 1))}…';
}

/// The ANSI color for [name], the same on every run and machine (FNV-1a, not
/// [String.hashCode], which Dart does not promise to keep stable).
int colorFor(String name) {
  var h = 0x811c9dc5;
  for (final u in utf8.encode(name)) {
    h = ((h ^ u) * 0x01000193) & 0xFFFFFFFF;
  }
  return _colors[h % _colors.length];
}

String _paint(String name, String text) => '\x1B[${colorFor(name)}m$text\x1B[0m';

String _dim(String s) => '\x1B[2m$s\x1B[0m';

/// The wait before reconnect attempt [failures] (1 for the first): doubling
/// from 1 s, capped at 30 s.
Duration backoff(int failures) => Duration(seconds: math.min(30, 1 << (failures - 1).clamp(0, 5)));

/// Counts of events per agent and kind, for --summary.
class Summary {
  final _period = <String, Map<String, int>>{};
  final _total = <String, int>{};

  /// Counts [e] if it passes the filters.
  void add(Map<String, Object?> e, {Set<String> who = const {}, Set<String> only = const {}}) {
    if (e['ev'] == 'presence' || !passes(e, who: who, only: only)) return;
    final by = actorOf(e).isEmpty ? '(hub)' : actorOf(e);
    final row = _period.putIfAbsent(by, () => {});
    final k = kindOf(e['ev']);
    row[k] = (row[k] ?? 0) + 1;
    _total[by] = (_total[by] ?? 0) + 1;
  }

  bool get isQuiet => _period.isEmpty;

  /// The table for the period since the last call, then starts a new period.
  /// Columns are the kinds seen, then the period's sum and the running total.
  List<String> take() {
    final cols = [for (final k in kinds) if (_period.values.any((r) => r.containsKey(k))) k];
    final names = _period.keys.toList()..sort();
    final w = [for (final k in cols) math.max(k.length, _widest(names.map((n) => _period[n]![k] ?? 0)))];
    final sums = {for (final n in names) n: _period[n]!.values.fold(0, (a, b) => a + b)};
    final ws = math.max(3, _widest(sums.values));
    final wt = math.max(5, _widest(names.map((n) => _total[n]!)));
    String row(String name, List<String> cells, String sum, String total) => [
      nameCell(name),
      for (var i = 0; i < cells.length; i++) cells[i].padLeft(w[i]),
      sum.padLeft(ws),
      total.padLeft(wt),
    ].join('  ').trimRight();
    final out = [
      row('agent', cols, 'sum', 'total'),
      for (final n in names)
        row(n, [for (final k in cols) '${_period[n]![k] ?? 0}'], '${sums[n]}', '${_total[n]}'),
    ];
    _period.clear();
    return out;
  }

  static int _widest(Iterable<int> ns) => ns.fold(0, (a, n) => math.max(a, '$n'.length));
}

Future<void> main(List<String> args) async {
  final WatchOptions o;
  try {
    o = parseArgs(args);
  } on FormatException catch (e) {
    if (e.message.isNotEmpty) stderr.writeln(e.message);
    stderr.writeln(usage);
    exit(e.message.isEmpty ? 0 : 64);
  }
  final hub = o.hub;
  final fixed = hub != null && (hub.startsWith('ws://') || hub.startsWith('wss://'));
  String? resolve() => fixed ? hub : findHub(hub ?? Directory.current.path);
  var url = resolve();
  if (url == null) {
    stderr.writeln('no running uide hub found; pass --hub ws://127.0.0.1:<port>/ws');
    exit(1);
  }
  final color = o.color && stdout.hasTerminal && stdout.supportsAnsiEscapes && !Platform.environment.containsKey('NO_COLOR');
  String dim(String s) => color ? _dim(s) : s;
  final title = [
    o.who.isEmpty ? 'all agents' : o.who.join(', '),
    if (o.kinds.isNotEmpty) 'kinds ${o.kinds.join(', ')}',
    if (o.summary != null) 'summary every ${o.summary!.inSeconds}s',
  ].join('; ');
  stdout.writeln('watching $url ($title); Ctrl+C stops');

  final summary = o.summary == null ? null : Summary();
  void flush() {
    if (summary == null || summary.isQuiet) return;
    final t = DateTime.now();
    stdout.writeln(dim('${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}'));
    summary.take().forEach(stdout.writeln);
  }

  if (summary != null) Timer.periodic(o.summary!, (_) => flush());
  WebSocket? live;
  var stopping = false;
  ProcessSignal.sigint.watch().listen((_) async {
    if (stopping) exit(130);
    stopping = true;
    flush();
    await live?.close();
    exit(0);
  });

  var failures = 0;
  String? lastError;
  while (true) {
    try {
      url = resolve() ?? url;
      final ws = await WebSocket.connect(url!).timeout(const Duration(seconds: 10));
      live = ws;
      // A hub that vanishes without closing (sleep, killed) is noticed by ping.
      ws.pingInterval = const Duration(seconds: 15);
      if (failures > 0) stdout.writeln(dim('connected to $url'));
      failures = 0;
      lastError = null;
      ws.add(jsonEncode({'id': 1, 'op': 'hello', 'role': 'ui', 'name': 'terminal', 'events': true}));
      await for (final frame in ws) {
        final Object? m;
        try {
          m = jsonDecode('$frame');
        } on FormatException {
          continue; // One bad frame is not worth a reconnect.
        }
        if (m is! Map) continue;
        final e = m.cast<String, Object?>();
        if (e['ev'] == null) {
          // A reply: only a refused hello matters.
          if (e['error'] != null) stdout.writeln(dim('hub refused: ${clip('${e['error']}')}'));
          continue;
        }
        if (summary != null) {
          summary.add(e, who: o.who, only: o.kinds);
        } else {
          final line = formatEvent(e, who: o.who, only: o.kinds, color: color);
          if (line != null) stdout.writeln(line);
        }
      }
      live = null;
      failures = 1;
      stdout.writeln(dim('hub closed the connection; reconnecting'));
    } catch (e) {
      live = null;
      failures++;
      final text = '$e';
      // Say it once per outage, not every retry.
      if (text != lastError) stdout.writeln(dim('hub unreachable ($text); retrying'));
      lastError = text;
    }
    if (stopping) return;
    await Future<void>.delayed(backoff(failures));
  }
}

/// The ws address in the nearest readable `.uide/hub.json` at or above [from].
String? findHub(String from) {
  for (Directory? d = Directory(from).absolute; d != null; d = d.parent.path == d.path ? null : d.parent) {
    final f = File('${d.path}${Platform.pathSeparator}.uide${Platform.pathSeparator}hub.json');
    try {
      if (!f.existsSync()) continue;
      final j = jsonDecode(f.readAsStringSync());
      if (j is Map && j['ws'] is String) return j['ws'] as String;
    } on Object {
      // Half-written or unreadable: look further up.
    }
  }
  return null;
}
