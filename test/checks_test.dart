import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';
import 'package:test/test.dart';
import 'package:uide_server/uide_server.dart';

import 'session.dart';

void main() {
  late Directory dir;
  late UideServer hub;
  final dart = Platform.resolvedExecutable;
  final sessions = <Session>[];

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('checks');
    hub = await UideServer.start(root: dir.path, port: 0);
  });

  tearDown(() async {
    for (final s in sessions) {
      await s.close();
    }
    sessions.clear();
    await hub.close();
    await dir.delete(recursive: true);
  });

  /// Writes a dart script into the workspace and returns its path.
  String script(String name, String code) => (File('${dir.path}/$name')..writeAsStringSync(code)).path;

  /// An agent's server whose lead set [checks].
  Session agent(List<Map<String, Object?>> checks, {String name = 'ui', int depth = 0, Duration? timeout}) {
    final s = Session(AgentServer(
      claude: ClaudeCode(command: ['no-claude']),
      agentServer: ['agent-server', '--agent'],
      name: name,
      depth: depth,
      config: jsonEncode({'root': dir.path, 'lead': 'lead', 'checks': checks}),
      checkTimeout: timeout ?? const Duration(minutes: 10),
      discover: () async => hub.info,
    ));
    sessions.add(s);
    return s;
  }

  Future<List<Object?>> toolNames(Session s) async => [
    for (final t in ((await s.request('tools/list'))['result']! as Map)['tools']! as List) (t as Map)['name'],
  ];

  String real(String path) => Directory(path).resolveSymbolicLinksSync().toLowerCase();

  test('an agent gets check only when the lead set checks, after its other tools', () async {
    final checks = [
      {'name': 'test', 'run': ['dart', 'test'], 'cwd': 'pkg'},
    ];
    final plain = Session(AgentServer(claude: ClaudeCode(), agentServer: ['agent-server'], name: 'a', depth: 0));
    sessions.add(plain);
    expect(await toolNames(plain), ['type', 'rewrite', 'edit', 'read', 'files', 'say', 'wait']);
    expect(await toolNames(agent(checks)), ['type', 'rewrite', 'edit', 'read', 'files', 'say', 'wait', 'check']);
    final deep = agent(checks, name: 'b', depth: 1);
    expect(await toolNames(deep), ['type', 'rewrite', 'edit', 'read', 'files', 'say', 'wait', 'agents', 'stop', 'status', 'check']);
    final tools = ((await deep.request('tools/list'))['result']! as Map)['tools']! as List;
    final check = tools.cast<Map>().firstWhere((t) => t['name'] == 'check');
    final name = ((check['inputSchema']! as Map)['properties']! as Map)['name']! as Map;
    expect(name['enum'], ['test']);
    expect(name['description'], contains('test: dart test in pkg/'));
    // Only the lead sets commands: an agent's agents tool takes none.
    final agents = tools.cast<Map>().firstWhere((t) => t['name'] == 'agents');
    expect(((agents['inputSchema']! as Map)['properties']! as Map).keys, isNot(contains('checks')));
    final init = (await deep.request('initialize', {'protocolVersion': '2025-06-18'}))['result']! as Map;
    expect(init['instructions'], contains('check runs one of the checks the lead set up and waits for it: test.'));
  });

  test('check runs a command and returns its exit code and the end of its output, cleaned up', () async {
    final out = script('out.dart', r'''
import 'dart:io';
void main() {
  stdout.write('\x1B[32mgreen\x1B[0m\n10%\r50%\r100%\r\n');
  stderr.writeln('on stderr');
  exitCode = 3;
}
''');
    final s = agent([
      {'name': 'test', 'run': [dart, out]},
    ]);
    final r = await s.tool('check', {'name': 'test'});
    expect(r.error, isFalse);
    expect(r.text, matches(RegExp(r'^exit 3 in \d+\.\ds\n')));
    expect(r.text, allOf(contains('green\n100%'), contains('on stderr')));
    expect(r.text, isNot(anyOf(contains('50%'), contains('\x1B'), contains('\r'))));
  });

  test('check keeps only the last 80 lines and 8000 characters', () async {
    final many = script('many.dart', "void main() { for (var i = 0; i < 500; i++) { print('line \$i'); } }\n");
    final wide = script('wide.dart', "void main() { print('y' * 20000); }\n");
    final s = agent([
      {'name': 'many', 'run': [dart, many]},
      {'name': 'wide', 'run': [dart, wide]},
    ]);
    final r = (await s.tool('check', {'name': 'many'})).text;
    expect(r, allOf(contains('\n[earlier output cut]\nline 420\n'), endsWith('line 499'), isNot(contains('line 419\n'))));
    final w = (await s.tool('check', {'name': 'wide'})).text;
    expect(w, contains('[earlier output cut]'));
    expect(w.length, lessThan(8100));
  });

  test('check runs in its cwd, and an unknown check lists the ones there are', () async {
    Directory('${dir.path}/pkg').createSync();
    final where = script('where.dart', "import 'dart:io';\nvoid main() { print(Directory.current.path); }\n");
    final s = agent([
      {'name': 'here', 'run': [dart, where], 'cwd': 'pkg'},
      {'name': 'gone', 'run': [dart, where], 'cwd': 'missing/'},
    ]);
    final r = await s.tool('check', {'name': 'here'});
    expect(r.text, startsWith('exit 0 in '));
    expect(r.text.split('\n')[1].toLowerCase(), real('${dir.path}/pkg'));
    final gone = await s.tool('check', {'name': 'gone'});
    expect(gone.error, isTrue);
    expect(gone.text, contains('not_found: gone runs in missing, which does not exist'));
    final unknown = await s.tool('check', {'name': 'nope'});
    expect(unknown.error, isTrue);
    expect(unknown.text, contains('not_found: no check named nope; the checks are here, gone'));
  });

  test('a check that runs too long is killed with everything it started', () async {
    final ticker = script('ticker.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  while (true) {
    File(args[0]).writeAsStringSync('x', mode: FileMode.append);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
''');
    final tree = script('tree.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  await Process.start(Platform.resolvedExecutable, args);
  print('started');
  await Future<void>.delayed(const Duration(hours: 1));
}
''');
    final ticks = File('${dir.path}/ticks.txt');
    final s = agent([
      {'name': 'hang', 'run': [dart, tree, ticker, ticks.path]},
    ], timeout: const Duration(seconds: 6));
    final r = await s.tool('check', {'name': 'hang'});
    expect(r.text, startsWith('timeout after 6.0s: killed\nstarted'));
    expect(ticks.existsSync(), isTrue, reason: 'the child never started, so nothing was proven');
    final before = ticks.lengthSync();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(ticks.lengthSync(), before, reason: 'the child of the check still runs');
  });

  test('checks in one folder never overlap, across agent servers', () async {
    final log = File('${dir.path}/log.txt');
    final slow = script('slow.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  File(args[0]).writeAsStringSync('start $pid\n', mode: FileMode.append, flush: true);
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  File(args[0]).writeAsStringSync('end $pid\n', mode: FileMode.append, flush: true);
}
''');
    final checks = [
      {'name': 'slow', 'run': [dart, slow, log.path]},
    ];
    final ui = agent(checks), api = agent(checks, name: 'api');
    final results = await Future.wait([ui.tool('check', {'name': 'slow'}), api.tool('check', {'name': 'slow'})]);
    final lines = log.readAsLinesSync();
    expect(lines, hasLength(4));
    for (final i in [0, 2]) {
      final pid = lines[i].substring('start '.length);
      expect(lines.sublist(i, i + 2), ['start $pid', 'end $pid']);
    }
    expect([for (final r in results) r.text], anyElement(contains('after waiting')));
  });

  test('closing the session kills a check that still runs', () async {
    final ticker = script('ticker.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  while (true) {
    File(args[0]).writeAsStringSync('x', mode: FileMode.append);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
''');
    final ticks = File('${dir.path}/ticks.txt');
    final s = agent([
      {'name': 'hang', 'run': [dart, ticker, ticks.path]},
    ]);
    sessions.remove(s);
    final running = s.tool('check', {'name': 'hang'});
    for (var i = 0; i < 100 && !ticks.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await s.close().timeout(const Duration(seconds: 20));
    expect((await running).text, startsWith('exit '));
    final before = ticks.lengthSync();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(ticks.lengthSync(), before);
  });

  test('a check still waiting for its folder when the session ends never runs', () async {
    final ticker = script('ticker.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  while (true) {
    File(args[0]).writeAsStringSync('x', mode: FileMode.append);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
''');
    final mark = script('mark.dart', "import 'dart:io';\nvoid main(List<String> args) { File(args[0]).writeAsStringSync('ran'); }\n");
    final ticks = File('${dir.path}/ticks.txt'), ran = File('${dir.path}/ran.txt');
    final checks = [
      {'name': 'hang', 'run': [dart, ticker, ticks.path]},
      {'name': 'mark', 'run': [dart, mark, ran.path]},
    ];
    final holder = agent(checks), waiter = agent(checks, name: 'api');
    sessions.remove(waiter);
    final held = holder.tool('check', {'name': 'hang'});
    for (var i = 0; i < 100 && !ticks.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final waiting = waiter.tool('check', {'name': 'mark'});
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await waiter.close().timeout(const Duration(seconds: 10));
    final r = await waiting;
    expect(r.error, isTrue);
    expect(r.text, contains('stopped: the session ended while waiting for'));
    sessions.remove(holder);
    await holder.close();
    await held;
    expect(ran.existsSync(), isFalse);
  });

  /// The lock file the servers take for checks in [folder], as checks.dart names it.
  String lockFile(String folder) {
    var h = 0x811c9dc5;
    for (final unit in real(folder).codeUnits) {
      h = ((h ^ unit) * 0x01000193) & 0xFFFFFFFF;
    }
    final sep = Platform.pathSeparator;
    return '${Directory.systemTemp.path}${sep}continues-check-${h.toRadixString(16).padLeft(8, '0')}.lck';
  }

  test('a folder lock another process holds frees the moment that process dies', () async {
    final holder = script('holder.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  final f = File(args[0]).openSync(mode: FileMode.append)..lockSync(FileLock.exclusive);
  print('locked ${f.path}');
  await Future<void>.delayed(const Duration(hours: 1));
}
''');
    final hello = script('hello.dart', "void main() { print('hello'); }\n");
    final p = await Process.start(dart, [holder, lockFile(dir.path)]);
    addTearDown(p.kill);
    await p.stdout.transform(utf8.decoder).firstWhere((s) => s.contains('locked'));
    final s = agent([
      {'name': 'hello', 'run': [dart, hello]},
    ]);
    final r = s.tool('check', {'name': 'hello'});
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final killed = Stopwatch()..start();
    p.kill(ProcessSignal.sigkill);
    final text = (await r).text;
    expect(text, allOf(startsWith('exit 0 in '), contains('after waiting'), endsWith('hello')));
    expect(killed.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test('a lock file left behind by a dead holder never blocks a check', () async {
    File(lockFile(dir.path)).writeAsStringSync('12345 gone\n');
    addTearDown(() => File(lockFile(dir.path)).delete().then<void>((_) {}, onError: (_) {}));
    final hello = script('hello.dart', "void main() { print('hello'); }\n");
    final s = agent([
      {'name': 'hello', 'run': [dart, hello]},
    ]);
    final r = await s.tool('check', {'name': 'hello'});
    expect(r.text, allOf(startsWith('exit 0 in '), isNot(contains('after waiting')), endsWith('hello')));
  });

  test('checks waiting for one folder in one process run in the order they came', () async {
    final log = File('${dir.path}/order.txt');
    final slow = script('slow.dart', r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  File(args[0]).writeAsStringSync('${args[1]}\n', mode: FileMode.append, flush: true);
  await Future<void>.delayed(const Duration(milliseconds: 300));
}
''');
    final names = ['a', 'b', 'c', 'd'];
    final calls = <Future<Object?>>[];
    for (final n in names) {
      final s = agent([
        {'name': 'slow', 'run': [dart, slow, log.path, n]},
      ], name: n);
      await s.request('initialize', {'protocolVersion': '2025-06-18'});
      calls.add(s.tool('check', {'name': 'slow'}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await Future.wait(calls);
    expect(log.readAsLinesSync(), names);
  });

  test('a check whose cwd is a file says so', () async {
    File('${dir.path}/plain.txt').writeAsStringSync('x');
    final s = agent([
      {'name': 'odd', 'run': [dart, '--version'], 'cwd': 'plain.txt'},
    ]);
    final r = await s.tool('check', {'name': 'odd'});
    expect(r.error, isTrue);
    expect(r.text, contains('not_found: odd runs in plain.txt, which is not a folder'));
  });

  test('cutting the output never splits a surrogate pair', () async {
    final emoji = script('emoji.dart', r'''
import 'dart:convert';
import 'dart:io';
void main() { stdout.add(utf8.encode('${'\u{1F600}' * 9000}z')); }
''');
    final s = agent([
      {'name': 'emoji', 'run': [dart, emoji]},
    ]);
    final r = await s.tool('check', {'name': 'emoji'});
    final text = r.text.substring(r.text.indexOf('[earlier output cut]\n') + '[earlier output cut]\n'.length);
    expect(text, isNotEmpty);
    expect(text.codeUnitAt(0) & 0xFC00, 0xD800, reason: 'the tail starts with half a pair');
    expect(text, endsWith('\u{1F600}z'));
    expect(text.substring(0, text.length - 1).runes.every((c) => c == 0x1F600), isTrue);
  });

  test('the agent config keeps owns paths whole and turns down bad ones', () async {
    AgentServer server(Map<String, Object?> config) => AgentServer(
      claude: ClaudeCode(command: ['no-claude']),
      agentServer: ['agent-server', '--agent'],
      name: 'ui',
      depth: 0,
      config: jsonEncode({'root': dir.path, 'lead': 'lead', ...config}),
      discover: () async => hub.info,
    );
    for (final bad in [
      {'owns': ['/abs/file.dart']},
      {'owns': ['../out.dart']},
      {'owns': 'lib/'},
      {'owners': {'api': ['C:/x']}},
      {'checks': [{'name': 'bad name', 'run': ['dart']}]},
      {'checks': [{'name': 't', 'run': []}]},
      {'tools': ['Write']},
      {'root': 5},
    ]) {
      expect(() => server(bad), throwsFormatException, reason: '$bad');
    }
    expect(() => AgentServer(claude: ClaudeCode(), agentServer: ['a'], name: 'ui', depth: 0, config: '[1]'),
        throwsFormatException);
    expect(() => AgentServer(claude: ClaudeCode(), agentServer: ['a'], name: 'ui', depth: 0, config: '{oops'),
        throwsA(isFormatException.having((e) => e.message, 'message', startsWith('CONTINUES_AGENT is not JSON: '))));
    // pkg/. names the folder pkg/, so everything in it is the agent's.
    final s = Session(server({
      'owns': ['pkg/.'],
      'owners': {
        'api': ['api\\'],
      },
    }));
    sessions.add(s);
    expect((await s.tool('type', {'path': 'pkg/a.txt', 'text': 'x'})).text, startsWith('queued #'));
    final other = await s.tool('type', {'path': 'api/b.txt', 'text': 'x'});
    expect(other.text, contains("not_yours: api/b.txt is api's part; ask api with say"));
  });
}
