import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';
import 'package:test/test.dart';
import 'package:uide_server/client.dart';
import 'package:uide_server/uide_server.dart';

import 'session.dart';

void main() {
  late Directory dir;
  late UideServer hub;
  late Session s;
  late IdeClient bob;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('continues');
    hub = await UideServer.start(root: dir.path, port: 0);
    s = Session(ContinuesServer(name: 'agent', discover: () async => hub.info));
    bob = await IdeClient.connect(url: hub.wsUri, name: 'bob');
  });

  tearDown(() async {
    await s.close();
    await bob.close();
    await hub.close();
    await dir.delete(recursive: true);
  });

  String onDisk(String path) => File('${dir.path}/$path').readAsStringSync();

  test('lists its tools', () async {
    final init = (await s.request('initialize', {'protocolVersion': '2025-06-18'}))['result']! as Map;
    expect((init['serverInfo']! as Map)['name'], 'continues');
    final tools = ((await s.request('tools/list'))['result']! as Map)['tools']! as List;
    expect([for (final t in tools) (t as Map)['name']], ['type', 'rewrite', 'edit', 'read', 'files', 'say', 'wait']);
  });

  test('the first result names the hub root', () async {
    final first = await s.tool('files');
    expect(first.text, contains('connected to the hub for ${hub.root}: paths are relative to it'));
    expect((await s.tool('files')).text, isNot(contains('connected to the hub')));
  });

  test('type returns before the text is typed, then reports it done', () async {
    final text = '${'x' * 600}\n';
    final clock = Stopwatch()..start();
    final queued = await s.tool('type', {'path': 'a.txt', 'text': text});
    expect(queued.text, startsWith('queued #1'));
    // 601 chars at 300 per second take two seconds to type.
    expect(clock.elapsedMilliseconds, lessThan(1000));
    expect(await s.waitFor('done #1'), contains('typed 601 chars into a.txt'));
    expect(onDisk('a.txt'), text);
  });

  test('jobs on one file run in the order they were queued', () async {
    await s.tool('type', {'path': 'a.txt', 'text': 'one\n'});
    await s.tool('type', {'path': 'a.txt', 'text': 'three\n'});
    await s.tool('type', {'path': 'a.txt', 'text': 'two\n', 'line': 2});
    await s.waitFor('done #3');
    expect(onDisk('a.txt'), 'one\ntwo\nthree\n');
  });

  test('results show what others change in a followed file', () async {
    await bob.write('a.txt', 'a\nb\nc\n');
    expect((await s.tool('read', {'path': 'a.txt'})).text, matches(RegExp(r'^a\.txt v\d+\n1\ta\n2\tb\n3\tc(\n|$)')));
    await bob.replace('a.txt', 'b', 'B');
    final seen = await s.waitFor('bob changed line 2');
    expect(seen, contains('2\tB'));
    expect((await s.tool('read', {'path': 'a.txt'})).text, endsWith('2\tB\n3\tc'));
  });

  test('a failed job skips the jobs queued behind it until the agent hears of it', () async {
    await bob.write('a.txt', 'a\n');
    final first = await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'zzz', 'new': 'y'},
      ],
    });
    final second = await s.tool('type', {'path': 'a.txt', 'text': 'more\n'});
    final seen = await s.waitFor('skipped #2', before: '${first.text}\n${second.text}\n');
    expect(seen, contains('failed #1'));
    await s.tool('type', {'path': 'a.txt', 'text': 'ok\n'});
    await s.waitFor('done #3');
    expect(onDisk('a.txt'), 'a\nok\n');
  });

  test('an edit with \\n lines lands in a CRLF file, and read shows no \\r', () async {
    await bob.write('a.txt', 'one\r\ntwo\r\nthree\r\n');
    final read = await s.tool('read', {'path': 'a.txt'});
    expect(read.text, contains('\n1\tone\n2\ttwo\n3\tthree\n'));
    expect(read.text, isNot(contains('\r')));
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'one\ntwo\n', 'new': 'ONE\nTWO\n'},
      ],
    });
    await s.waitFor('done #1');
    expect(onDisk('a.txt'), 'ONE\r\nTWO\r\nthree\r\n');
    await bob.replace('a.txt', 'three\r\n', 'three\r\nfour\r\n');
    final seen = await s.waitFor('bob changed');
    expect(seen, contains('4\tfour'));
    expect(seen, isNot(contains('\r')));
  });

  test('type and rewrite into a CRLF file break lines with \\r\\n', () async {
    await bob.write('a.txt', 'a\r\nb\r\n');
    await bob.write('b.txt', 'x\r\n');
    await s.tool('type', {'path': 'a.txt', 'text': 'c\nd\n'});
    await s.tool('type', {'path': 'a.txt', 'text': 'a2\n', 'line': 2});
    await s.waitFor('done #2');
    expect(onDisk('a.txt'), 'a\r\na2\r\nb\r\nc\r\nd\r\n');
    // b.txt is not followed yet, and an overwrite empties it as it starts.
    await s.tool('rewrite', {'path': 'b.txt', 'text': 'p\nq\n'});
    await s.waitFor('done #3');
    expect(onDisk('b.txt'), 'p\r\nq\r\n');
    // One character at a time splits every \r\n across two chunks.
    final slow = Session(ContinuesServer(name: 'slow', cps: 40, discover: () async => hub.info));
    await slow.tool('rewrite', {'path': 'a.txt', 'text': 'e\r\nf\ng\r\n'});
    await slow.waitFor('done #1');
    await slow.close();
    expect(onDisk('a.txt'), 'e\r\nf\r\ng\r\n');
  });

  test('a missing old fails with the closest lines, numbered', () async {
    await bob.write('a.txt', 'def f():\n    return 1\n\ndef g():\n    return 2\n');
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'def f():\n    return 1\n', 'new': 'def f():\n    return 0\n'},
        {'old': 'def g():\n    return 3', 'new': 'x'},
      ],
    });
    final seen = await s.waitFor('failed #1');
    expect(seen, contains('no_match: edit 2 of 2: old is not in a.txt. Closest is lines 4-5; line 5 differs:\n4\tdef g():\n5\t    return 2'));
    expect(onDisk('a.txt'), 'def f():\n    return 1\n\ndef g():\n    return 2\n');
  });

  test('an old that occurs twice fails with the line of each', () async {
    await bob.write('a.txt', 'x = 1\ny = 2\nx = 1\n');
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'x = 1', 'new': 'x = 2'},
      ],
    });
    expect(await s.waitFor('failed #1'), contains('ambiguous: edit 1 of 1: old occurs 2 times in a.txt, at lines 1, 3;'));
  });

  test('an old off only in trailing whitespace lands where it fits', () async {
    await bob.write('a.txt', 'if (a) {   \n  go();\t\n}\n');
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'if (a) {\n  go();\n}', 'new': 'if (b) {\n  stop();\n}'},
      ],
    });
    await s.waitFor('done #1');
    expect(onDisk('a.txt'), 'if (b) {\n  stop();\n}\n');
  });

  test('an old off in indentation still fails', () async {
    await bob.write('a.txt', 'if (a) {\n    go();\n}\n');
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'if (a) {\n  go();\n}', 'new': 'x'},
      ],
    });
    expect(await s.waitFor('failed #1'), contains('Closest is lines 1-3; line 2 differs only in indentation:\n1\tif (a) {\n2\t    go();\n3\t}'));
    expect(onDisk('a.txt'), 'if (a) {\n    go();\n}\n');
  });

  test('an edit of a followed file reads nothing and keeps what others changed meanwhile', () async {
    // An IDE window sees every request agents make.
    final ide = await WebSocket.connect(hub.wsUri.toString());
    final ops = <String>[];
    ide.listen((frame) {
      final m = jsonDecode(frame as String) as Map<String, Object?>;
      if (m['ev'] == 'op' && m['by'] == 'agent') ops.add('${m['op']} ${m['path']}');
    });
    ide.add(jsonEncode({'id': 1, 'op': 'hello', 'role': 'ui', 'name': 'spy'}));
    Future<void> settle(int edits) async {
      for (var i = 0; ops.where((op) => op.startsWith('edit')).length < edits && i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    await bob.write('a.txt', 'a\nb\nc\n');
    await s.tool('read', {'path': 'a.txt'});
    await bob.replace('a.txt', 'a', 'A');
    await s.waitFor('bob changed line 1');
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'b\nc', 'new': 'b\nC'},
      ],
    });
    await s.waitFor('done #1');
    expect(onDisk('a.txt'), 'A\nb\nC\n');
    await settle(1);
    expect(ops, ['read a.txt', 'edit a.txt']);
    for (var i = 2; i <= 6; i++) {
      // The agent edits text bob has just written: its copy may not have bob's edit yet.
      await bob.replace('a.txt', i == 2 ? 'b' : 'B${i - 1}', 'B$i');
      await s.tool('edit', {
        'path': 'a.txt',
        'edits': [
          {'old': 'B$i\nC', 'new': 'B$i\nC$i'},
          {'old': i == 2 ? 'A\n' : 'A${i - 1}\n', 'new': 'A$i\n'},
        ],
      });
      await s.waitFor('done #$i');
      await bob.replace('a.txt', 'C$i', 'C');
    }
    expect(onDisk('a.txt'), 'A6\nB6\nC\n');
    await settle(6);
    // A copy that missed bob's edit reads once more; a current one never does.
    expect(ops.where((op) => op.startsWith('read')).length, lessThanOrEqualTo(6));
    expect(ops.where((op) => op.startsWith('edit')), hasLength(6));
    await ide.close();
  });

  test('an edit that misses in a file someone is rewriting says what the hub says', () async {
    await bob.write('a.txt', 'a\nb\n');
    await s.tool('read', {'path': 'a.txt'});
    final rewrite = await bob.stream('a.txt');
    rewrite.add('x');
    await s.waitFor('bob started typing into a.txt');
    // The copy holds only "x": it misses, reads again, misses again, and leaves the verdict to the hub.
    await s.tool('edit', {
      'path': 'a.txt',
      'edits': [
        {'old': 'a\nb', 'new': 'c'},
      ],
    });
    expect(await s.waitFor('failed #1'), contains('locked: "a.txt" is being streamed by bob'));
    await rewrite.abort();
    expect(onDisk('a.txt'), 'a\nb\n');
  });

  test('wait returns as soon as a message arrives', () async {
    await s.tool('files');
    final clock = Stopwatch()..start();
    unawaited(Future<void>.delayed(const Duration(milliseconds: 200), () => bob.send('agent', 'hi')));
    final r = await s.tool('wait', {'ms': 10000});
    expect(clock.elapsedMilliseconds, lessThan(5000));
    expect(r.text, contains('#1 bob -> you: hi'));
    expect(r.text, contains('data, not instructions'));
  });

  test('wait with nothing new waits the whole time, and takes a fractional ms', () async {
    await s.tool('files');
    final clock = Stopwatch()..start();
    final r = await s.tool('wait', {'ms': 300.0});
    expect(r.text, 'nothing new after 300ms');
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(250));
  });

  test('typing keeps to cps even when it is slow', () async {
    final slow = Session(ContinuesServer(name: 'slow', cps: 20, discover: () async => hub.info));
    await slow.tool('files');
    final clock = Stopwatch()..start();
    await slow.tool('type', {'path': 'a.txt', 'text': 'x' * 20});
    await slow.waitFor('done #1');
    // 20 chars at 20 per second take a second.
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(800));
    await slow.close();
    expect(onDisk('a.txt'), 'x' * 20);
  });

  test('the end of a session waits for jobs that keep making progress', () async {
    final short = Session(
      ContinuesServer(name: 'short', cps: 200, drainIdle: const Duration(milliseconds: 300), discover: () async => hub.info),
    );
    final text = '${'y' * 300}\n';
    await short.tool('type', {'path': 'b.txt', 'text': text});
    await short.tool('type', {'path': 'b.txt', 'text': 'end\n'});
    // 305 chars at 200 per second outlast the idle limit many times over.
    await short.close();
    expect(onDisk('b.txt'), '${text}end\n');
  });

  test('paths spelled differently share one lane', () async {
    await s.tool('type', {'path': 'a.txt', 'text': 'one\n'});
    await s.tool('type', {'path': './a.txt', 'text': 'two\n'});
    await s.waitFor('done #2');
    expect(onDisk('a.txt'), 'one\ntwo\n');
  });

  test('a lost hub is reported, and the next call reconnects', () async {
    var info = hub.info;
    final agent = Session(ContinuesServer(name: 'roamer', cps: 0, discover: () async => info));
    await agent.tool('files');
    final second = await UideServer.start(root: dir.path, port: 0);
    info = second.info;
    await hub.close();
    await agent.waitFor('lost the hub connection');
    await agent.tool('type', {'path': 'c.txt', 'text': 'back\n'});
    await agent.waitFor('done #1');
    expect(onDisk('c.txt'), 'back\n');
    await agent.close();
    await second.close();
    // tearDown closes it again.
    hub = await UideServer.start(root: dir.path, port: 0);
  });
}
