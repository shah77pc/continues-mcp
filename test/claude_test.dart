import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:continues/src/claude.dart';
import 'package:test/test.dart';

/// A stand-in for the claude CLI: `dart fake.dart <mode> <dir> [claude flags...]`.
const _fake = r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  final mode = args[0], dir = args[1];
  if (mode == 'child') {
    await Future<void>.delayed(const Duration(seconds: 60));
    return;
  }
  void out(Object m) => stdout.writeln(jsonEncode(m));
  void text(String t) => out({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': t}}});
  void start() => out({'type': 'stream_event', 'event': {'type': 'message_start'}});
  Future<void> nap(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
  Future<void> spawn(ProcessStartMode how) async {
    final child = await Process.start(Platform.resolvedExecutable, [Platform.script.toFilePath(), 'child', dir], mode: how);
    File('$dir/child').writeAsStringSync('${child.pid}');
  }
  final result = {
    'type': 'result', 'subtype': 'success', 'is_error': false, 'result': ' all done ', 'num_turns': 3,
    'usage': {'input_tokens': 1, 'cache_read_input_tokens': 3, 'cache_creation_input_tokens': 0},
  };
  final prompt = await stdin.transform(utf8.decoder).join();
  File('$dir/prompt').writeAsStringSync(prompt);
  switch (mode) {
    case 'write':
      stdout.writeln('not json');
      stdout.add([0xff, 0xfe, 0x0a]);
      out([1, 2]);
      start();
      text('hello ');
      out({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta'}}});
      text('wörld');
      out(result);
    case 'restart':
      start();
      text('a');
      start();
      text('a');
      out(result);
    case 'max_tokens':
      text('a');
      out({...result, 'stop_reason': 'max_tokens'});
    case 'error':
      out({'type': 'result', 'is_error': true, 'subtype': 'error_max_turns', 'result': 'too many turns'});
    case 'fail':
      stderr.write('x' * 3000);
      stderr.write('boom');
      await stderr.flush();
      exitCode = 3;
    case 'silent':
      await nap(60000);
    case 'hang':
      text('a');
      out(result);
      await nap(60000);
    case 'tree':
      await spawn(ProcessStartMode.normal);
      text('a');
      await nap(60000);
    case 'holder':
      await spawn(ProcessStartMode.inheritStdio);
      out(result);
      await stdout.flush();
      exit(0);
    case 'tool':
      out({'type': 'assistant', 'message': {'content': [{'type': 'tool_use', 'id': 't1', 'name': 'check'}]}});
      await nap(1500);
      out({'type': 'user', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 't1'}]}});
      out(result);
    case 'quiet-after-tool':
      out({'type': 'assistant', 'message': {'content': [{'type': 'tool_use', 'id': 't1', 'name': 'check'}]}});
      out({'type': 'user', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 't1'}]}});
      await nap(60000);
  }
}
''';

late Directory dir;
late String script;

ClaudeCode fake(
  String mode, {
  Duration idle = const Duration(seconds: 30),
  Duration agentIdle = const Duration(seconds: 30),
  Duration agentToolIdle = const Duration(seconds: 30),
  Duration exitGrace = const Duration(seconds: 15),
}) =>
    ClaudeCode(
      command: [Platform.resolvedExecutable, script, mode, dir.path],
      idle: idle,
      agentIdle: agentIdle,
      agentToolIdle: agentToolIdle,
      exitGrace: exitGrace,
    );

Matcher fails(String code, [Object message = anything]) =>
    throwsA(isA<ClaudeException>().having((e) => e.code, 'code', code).having((e) => e.message, 'message', message));

Future<bool> alive(int pid) async {
  if (Platform.isWindows) {
    final r = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/NH']);
    return RegExp('\\b$pid\\b').hasMatch('${r.stdout}');
  }
  return (await Process.run('kill', ['-0', '$pid'])).exitCode == 0;
}

/// Waits up to [limit] for [condition] to hold.
Future<bool> eventually(FutureOr<bool> Function() condition, {Duration limit = const Duration(seconds: 15)}) async {
  final clock = Stopwatch()..start();
  while (clock.elapsed < limit) {
    if (await condition()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return condition();
}

Future<int> childPid() async {
  final file = File('${dir.path}/child');
  expect(await eventually(file.existsSync), isTrue, reason: 'the fake started its child');
  late int pid;
  expect(await eventually(() => int.tryParse(file.readAsStringSync()) != null), isTrue);
  pid = int.parse(file.readAsStringSync());
  addTearDown(() => Process.killPid(pid, ProcessSignal.sigkill));
  return pid;
}

void main() {
  late Directory scripts;
  setUpAll(() async {
    scripts = await Directory.systemTemp.createTemp('claude-test-fake');
    script = '${scripts.path}${Platform.pathSeparator}fake.dart';
    await File(script).writeAsString(_fake);
  });
  tearDownAll(() => scripts.delete(recursive: true).then<void>((_) {}, onError: (_) {}));
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('claude-test');
  });
  tearDown(() => dir.delete(recursive: true).then<void>((_) {}, onError: (_) {}));

  group('write', () {
    test('streams the text and skips lines that are not messages', () async {
      final out = StringBuffer();
      await fake('write').write('the prompt', out.write);
      expect(out.toString(), 'hello wörld');
      expect(File('${dir.path}/prompt').readAsStringSync(), 'the prompt');
    });

    test('a second reply after text fails with restarted', () async {
      await expectLater(fake('restart').write('p', (_) {}), fails('restarted'));
    });

    test('a cut-off reply fails with max_tokens', () async {
      await expectLater(fake('max_tokens').write('p', (_) {}), fails('max_tokens'));
    });

    test('a reported error comes out with its subtype', () async {
      await expectLater(fake('error').write('p', (_) {}), fails('error_max_turns', 'too many turns'));
    });

    test('an exit with no result fails with the code and the end of stderr', () async {
      await expectLater(
        fake('fail').write('p', (_) {}),
        fails('claude_failed', allOf(startsWith('Claude Code exited with code 3: '), endsWith('xboom'), hasLength(lessThan(600)))),
      );
    });

    test('silence past the idle limit fails with timeout', () async {
      final clock = Stopwatch()..start();
      await expectLater(
        fake('silent', idle: const Duration(milliseconds: 1500)).write('p', (_) {}),
        fails('timeout', 'Claude Code went silent for 1500 ms'),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
    });

    test('what onText throws comes out as it is', () async {
      await expectLater(fake('write').write('p', (_) => throw StateError('full')), throwsStateError);
    });

    test('a run that lingers after its result is ended and the result kept', () async {
      final clock = Stopwatch()..start();
      final out = StringBuffer();
      await fake('hang', exitGrace: const Duration(milliseconds: 300)).write('p', out.write);
      expect(out.toString(), 'a');
      expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
    });

    test('a child that holds its output open does not keep the run going', () async {
      final clock = Stopwatch()..start();
      await fake('holder').write('p', (_) {});
      await childPid();
      expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
    });
  });

  group('agent', () {
    Future<({String report, int turns, double? cached})> run(ClaudeCode claude, {Future<void>? stop}) =>
        claude.agent('task', hubServer: ['hub', '--x'], system: 's', workingDirectory: dir.path, stop: stop);

    test('returns the trimmed report, the turns and the cached share', () async {
      final r = await run(fake('write'));
      expect(r.report, 'all done');
      expect(r.turns, 3);
      expect(r.cached, 0.75);
    });

    test('an open tool call gets the longer idle limit', () async {
      final r = await run(fake('tool', agentIdle: const Duration(milliseconds: 300), agentToolIdle: const Duration(seconds: 30)));
      expect(r.report, 'all done');
    });

    test('once its tool calls are answered the shorter limit applies again', () async {
      await expectLater(
        run(fake('quiet-after-tool', agentIdle: const Duration(seconds: 1), agentToolIdle: const Duration(minutes: 5))),
        fails('timeout', 'Claude Code went silent for 1 second'),
      );
    });

    test('stop kills the whole process tree', () async {
      final stop = Completer<void>();
      final done = run(fake('tree'), stop: stop.future);
      final pid = await childPid();
      expect(await alive(pid), isTrue);
      stop.complete();
      await expectLater(done, fails('stopped'));
      expect(await eventually(() async => !await alive(pid)), isTrue, reason: 'the child of the stopped run is gone');
    });

    test('a timeout kills the whole process tree', () async {
      final done = run(fake('tree', agentIdle: const Duration(seconds: 4)));
      final pid = await childPid();
      await expectLater(done, fails('timeout'));
      expect(await eventually(() async => !await alive(pid)), isTrue, reason: 'the child of the silent run is gone');
    });

    test('a stop that fails still stops it', () async {
      final stop = Completer<void>();
      final done = run(fake('silent'), stop: stop.future);
      await eventually(() => File('${dir.path}/prompt').existsSync());
      stop.completeError(StateError('gone'));
      await expectLater(done, fails('stopped'));
    });
  });

  group('Unfence', () {
    String run(String reply, int chunk) {
      final u = Unfence();
      final out = StringBuffer();
      for (var i = 0; i < reply.length; i += chunk) {
        out.write(u.add(reply.substring(i, min(i + chunk, reply.length))));
      }
      return (out..write(u.close())).toString();
    }

    final cases = {
      '```\n```': '',
      '```dart': '',
      '': '',
      '  indented\nnext\n': '  indented\nnext\n',
      '\n\n  indented': '  indented\n',
      '````md\n```\ninner\n```\n````\n': '```\ninner\n```\n',
      '```\r\na\r\n```\r\n': 'a\r\n',
      '```\na\n\n\n```': 'a\n',
      '```\nlast\n``': 'last\n``\n',
      'a\n```': 'a\n```\n',
      '```\n\n```': '',
      '```\n😀 x\n```': '😀 x\n',
    };
    for (final MapEntry(key: reply, value: file) in cases.entries) {
      test('turns ${jsonEncode(reply)} into ${jsonEncode(file)}', () {
        for (var chunk = 1; chunk <= max(1, reply.length); chunk++) {
          expect(run(reply, chunk), file, reason: 'in chunks of $chunk');
        }
      });
    }

    test('a long line goes out as it streams, not all at the end', () {
      final u = Unfence();
      expect(u.add('```\n'), '');
      var out = 0;
      for (var i = 0; i < 1000; i++) {
        out += u.add('abcdefghij').length;
      }
      expect(out, 10000);
      expect(u.close(), '\n');
    });
  });

  group('Pool', () {
    test('runs at most size at once, in the order they came', () async {
      final pool = Pool(2);
      var now = 0, most = 0;
      final order = <int>[];
      await Future.wait([
        for (var i = 0; i < 6; i++)
          pool.run(() async {
            order.add(i);
            most = max(most, ++now);
            await Future<void>.delayed(const Duration(milliseconds: 10));
            now--;
          }),
      ]);
      expect(most, 2);
      expect(order, [0, 1, 2, 3, 4, 5]);
      expect((pool.running, pool.waiting), (0, 0));
    });

    test('a failing task gives its slot to the next', () async {
      final pool = Pool(1);
      final first = pool.run<void>(() async => throw StateError('x'));
      final second = pool.run(() async => 2);
      await expectLater(first, throwsStateError);
      expect(await second, 2);
      expect(pool.running, 0);
    });

    test('a cancelled task leaves the line and never runs', () async {
      final pool = Pool(1);
      final gate = Completer<void>();
      final cancel = Completer<void>();
      final ran = <int>[];
      final first = pool.run(() async {
        ran.add(1);
        await gate.future;
      });
      final second = pool.run(() async => ran.add(2), cancel: cancel.future);
      final third = pool.run(() async => ran.add(3));
      expect(pool.waiting, 2);
      cancel.complete();
      await expectLater(second, fails('stopped', 'stopped before it started'));
      expect(pool.waiting, 1);
      gate.complete();
      await first;
      await third;
      expect(ran, [1, 3]);
      expect(pool.running, 0);
    });

    test('a cancel after the task started changes nothing', () async {
      final pool = Pool(1);
      final cancel = Completer<void>();
      final r = pool.run(() async {
        cancel.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return 'ok';
      }, cancel: cancel.future);
      expect(await r, 'ok');
      expect(await pool.run(() async => 1), 1);
    });

    test('a size below 1 still runs tasks', () async {
      expect(await Pool(0).run(() async => 'ran'), 'ran');
    });
  });
}
