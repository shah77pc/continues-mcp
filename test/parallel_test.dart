import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:continues/continues.dart';
import 'package:continues/src/claude.dart';
import 'package:test/test.dart';
import 'package:uide_server/client.dart';
import 'package:uide_server/uide_server.dart';

import 'session.dart';

void main() {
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
      '```python\nprint(1)\n\nprint(2)\n```\n': 'print(1)\n\nprint(2)\n',
      '\n```\na\n```': 'a\n',
      'plain\ntext': 'plain\ntext\n',
      '# Doc\n\n```bash\nrun\n```\n': '# Doc\n\n```bash\nrun\n```\n',
      '```md\n# Doc\n```bash\nrun\n```\n```\n': '# Doc\n```bash\nrun\n```\n',
      '``inline`` code\n': '``inline`` code\n',
    };
    for (final MapEntry(key: reply, value: file) in cases.entries) {
      test('turns ${jsonEncode(reply)} into ${jsonEncode(file)}', () {
        for (var chunk = 1; chunk <= reply.length; chunk++) {
          expect(run(reply, chunk), file, reason: 'in chunks of $chunk');
        }
      });
    }
  });

  test('a missing claude program fails with no_claude', () async {
    final claude = ClaudeCode(command: ['no-such-claude-program']);
    await expectLater(
      claude.write('hi', (_) {}),
      throwsA(isA<ClaudeException>().having((e) => e.code, 'code', 'no_claude')),
    );
  });

  late Directory dir, log;
  late UideServer hub;
  late Session s;
  late IdeClient bob;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('parallel');
    log = await Directory.systemTemp.createTemp('parallel-log');
    hub = await UideServer.start(root: dir.path, port: 0);
    final fake = File('test/fake_claude.dart').absolute.path;
    final claude = ClaudeCode(command: [Platform.resolvedExecutable, fake, log.path]);
    s = Session(ParallelServer(claude: claude, jobs: 2, name: 'agent', discover: () async => hub.info));
    bob = await IdeClient.connect(url: hub.wsUri, name: 'bob');
  });

  tearDown(() async {
    await s.close();
    await bob.close();
    await hub.close();
    await dir.delete(recursive: true);
    await log.delete(recursive: true);
  });

  String onDisk(String path) => File('${dir.path}/$path').readAsStringSync();

  /// Every writer started so far: `{args, prompt}`.
  List<Map<String, Object?>> runs() => [
    for (final f in log.listSync().whereType<File>()) jsonDecode(f.readAsStringSync()) as Map<String, Object?>,
  ];

  test('lists its tools', () async {
    final init = (await s.request('initialize', {'protocolVersion': '2025-06-18'}))['result']! as Map;
    expect((init['serverInfo']! as Map)['name'], 'continues-parallel');
    final tools = ((await s.request('tools/list'))['result']! as Map)['tools']! as List;
    expect([for (final t in tools) (t as Map)['name']], ['write', 'edit', 'read', 'files', 'say', 'wait']);
  });

  test('write runs one Claude Code writer per file and strips the fence', () async {
    final queued = await s.tool('write', {
      'task': 'a tiny site',
      'contract': 'app.py serves web/index.html',
      'files': [
        {'path': 'app.py', 'purpose': 'the server', 'provides': 'main()'},
        {'path': 'web/index.html', 'purpose': 'the page'},
      ],
    });
    expect(queued.text, startsWith('queued #1: write app.py\nqueued #2: write web/index.html'));
    final seen = await s.waitFor('done #2', before: await s.waitFor('done #1'));
    expect(seen, contains('wrote web/index.html'));
    expect(onDisk('app.py'), "print('app.py')\n");
    expect(onDisk('web/index.html'), '<p>web/index.html</p>\n');

    final started = runs();
    expect(started, hasLength(2));
    for (final run in started) {
      expect(run['prompt'], allOf(contains('app.py serves web/index.html'), contains('- web/index.html: the page')));
      final args = (run['args']! as List).join(' | ');
      expect(args, allOf(startsWith('-p | --output-format | stream-json'), contains('--tools |  | --strict-mcp-config')));
      expect(args, contains('--setting-sources |  |'));
      expect(args, endsWith('--model | claude-opus-5-5'));
    }
  });

  test('edit sends the file as it is and replaces it', () async {
    await bob.write('a.txt', 'one\n');
    await s.tool('edit', {
      'files': [
        {'path': 'a.txt', 'change': 'shout'},
      ],
    });
    await s.waitFor('done #1');
    expect(onDisk('a.txt'), 'ONE\n');
    expect(runs().single['prompt'], contains('Change to make: shout'));
  });

  /// The system prompt a writer was started with.
  String system(Map<String, Object?> run) {
    final args = run['args']! as List;
    return args[args.indexOf('--system-prompt') + 1] as String;
  }

  test('edit still writes a file of 150 lines out whole', () async {
    final text = [for (var i = 1; i <= 150; i++) 'line $i${i == 75 ? ' old' : ''}\n'].join();
    await bob.write('small.txt', text);
    await s.tool('edit', {
      'files': [
        {'path': 'small.txt', 'change': 'replace old with new'},
      ],
    });
    expect(await s.waitFor('done #1'), contains('wrote small.txt (${text.length} chars, v'));
    expect(onDisk('small.txt'), text.replaceAll('old', 'new'));
    final run = runs().single;
    expect(system(run), contains('Reply with only the contents of that file'));
    expect(run['prompt'], allOf(contains('<file>\n$text</file>'), isNot(contains('<<<<<<< SEARCH'))));
  });

  group('edit on a file over 150 lines', () {
    final big = [for (var i = 1; i <= 200; i++) 'line $i${i % 60 == 10 ? ' old' : ''}\n'].join();
    final changed = big.replaceAll('old', 'new');

    Future<String> edit(String change) async {
      await bob.write('big.txt', big);
      await s.tool('edit', {
        'files': [
          {'path': 'big.txt', 'change': change},
        ],
      });
      return s.waitFor(RegExp('(done|failed) #1'));
    }

    test('applies the writer\'s search/replace blocks as one batch', () async {
      expect(await edit('replace old with new'), contains('done #1: edited big.txt (4 replacements, v'));
      expect(onDisk('big.txt'), changed);
      final run = runs().single;
      expect(system(run), contains('search/replace blocks'));
      expect(run['prompt'], allOf(contains('<file>\n$big</file>'), contains('<<<<<<< SEARCH\n'), endsWith('NO CHANGES')));
    });

    test('reads blocks inside a code fence', () async {
      expect(await edit('FENCED: replace old with new'), contains('done #1: edited big.txt (4 replacements, v'));
      expect(onDisk('big.txt'), changed);
    });

    test('writes the file out whole once when a block is broken', () async {
      expect(await edit('BROKEN: replace old with new'),
          contains('done #1: wrote big.txt (patch failed: block 1 has no >>>>>>> REPLACE line; rewrote ${changed.length} chars, v'));
      expect(onDisk('big.txt'), changed);
      expect([for (final run in runs()) system(run).contains('search/replace')], unorderedEquals([true, false]));
    });

    test('writes the file out whole once when a block does not match', () async {
      expect(await edit('MISMATCH: replace old with new'), contains('done #1: wrote big.txt (patch failed: '));
      expect(onDisk('big.txt'), changed);
      expect(runs(), hasLength(2));
    });

    test('leaves the file as it was when the writer finds nothing to change', () async {
      expect(await edit('NOTHING TO DO'), contains('done #1: left big.txt as it was (the writer found nothing to change'));
      expect(onDisk('big.txt'), big);
      expect(runs(), hasLength(1));
    });

    test('shows the characters received while the blocks come in', () async {
      await bob.write('big.txt', big);
      await s.tool('edit', {
        'files': [
          {'path': 'big.txt', 'change': 'SLOW: replace old with new'},
        ],
      });
      final seen = StringBuffer();
      final progress = RegExp(r'your jobs on it: #1 edit big\.txt \(\d+ chars typed\)'), ended = RegExp('(done|failed) #1');
      for (var i = 0; i < 300 && !progress.hasMatch('$seen') && !ended.hasMatch('$seen'); i++) {
        seen.writeln((await s.tool('read', {'path': 'big.txt'})).text);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect('$seen', matches(progress));
      expect(await s.waitFor('done #1', before: '$seen'), contains('edited big.txt (4 replacements, v'));
    });
  });

  test('a cut-off reply fails the job and leaves the file as it was', () async {
    await bob.write('a.txt', 'keep\n');
    await s.tool('edit', {
      'files': [
        {'path': 'a.txt', 'change': 'CUT OFF'},
      ],
    });
    expect(await s.waitFor('failed #1'), contains('max_tokens'));
    expect(onDisk('a.txt'), 'keep\n');
  });

  test('a Claude Code error fails the job with its message', () async {
    await bob.write('a.txt', 'keep\n');
    await s.tool('edit', {
      'files': [
        {'path': 'a.txt', 'change': 'NOT LOGGED IN'},
      ],
    });
    expect(await s.waitFor('failed #1'), contains('Not logged in'));
    expect(onDisk('a.txt'), 'keep\n');
  });

  test('bad input fails before anything is queued', () async {
    final r = await s.tool('write', {
      'task': 't',
      'contract': 'c',
      'files': [
        {'path': 'a.txt', 'purpose': 'p'},
        {'path': 'a.txt', 'purpose': 'q'},
      ],
    });
    expect(r.error, isTrue);
    expect(r.text, contains('a.txt is listed twice'));
    expect(runs(), isEmpty);
  });

  test('model runs every writer in the call on that model', () async {
    await bob.write('a.txt', 'one\n');
    await s.tool('edit', {
      'files': [
        {'path': 'a.txt', 'change': 'shout'},
      ],
      'model': 'claude-haiku-5-5',
    });
    await s.waitFor('done #1');
    await s.tool('write', {
      'task': 't',
      'contract': 'c',
      'files': [
        {'path': 'b.txt', 'purpose': 'p'},
        {'path': 'c.txt', 'purpose': 'q'},
      ],
      'model': 'claude-haiku-5-5',
    });
    await s.waitFor('done #3', before: await s.waitFor('done #2'));
    final started = runs();
    expect(started, hasLength(3));
    for (final run in started) {
      expect((run['args']! as List).join(' | '), endsWith('--model | claude-haiku-5-5'));
    }
    final bad = await s.tool('edit', {
      'files': [
        {'path': 'a.txt', 'change': 'shout'},
      ],
      'model': 'haiku; rm -rf',
    });
    expect(bad.error, isTrue);
    expect(bad.text, contains('is not a model name'));
  });

  test('two spellings of one path count as listed twice', () async {
    final r = await s.tool('edit', {
      'files': [
        {'path': 'web/a.txt', 'change': 'x'},
        {'path': './web//a.txt', 'change': 'y'},
      ],
    });
    expect(r.error, isTrue);
    expect(r.text, contains('web/a.txt is listed twice'));
    final queued = await s.tool('edit', {
      'files': [
        {'path': r'.\web\b.txt', 'change': 'x'},
      ],
    });
    expect(queued.text, startsWith('queued #1: edit web/b.txt'));
  });

  test('a big CRLF file is sent with \\n and keeps its \\r\\n', () async {
    final big = [for (var i = 1; i <= 200; i++) 'line $i${i % 60 == 10 ? ' old' : ''}\r\n'].join();
    await bob.write('crlf.txt', big);
    await s.tool('edit', {
      'files': [
        {'path': 'crlf.txt', 'change': 'replace old with new'},
      ],
    });
    expect(await s.waitFor(RegExp('(done|failed) #1')), contains('done #1: edited crlf.txt (4 replacements, v'));
    expect(onDisk('crlf.txt'), big.replaceAll('old', 'new'));
    expect(runs().single['prompt'], isNot(contains('\r')));
  });

  test('the patch failure in a done line is one line', () async {
    final big = [for (var i = 1; i <= 200; i++) 'line $i${i % 60 == 10 ? ' old' : ''}\n'].join();
    await bob.write('big.txt', big);
    await s.tool('edit', {
      'files': [
        {'path': 'big.txt', 'change': 'MISMATCH: replace old with new'},
      ],
    });
    expect(await s.waitFor(RegExp('(done|failed) #1')), matches(RegExp(r'done #1: wrote big\.txt \(patch failed: [^\n]+; rewrote')));
  });

  group('search/replace replies', () {
    late Session w;
    late Scripted writer;
    final head = [for (var i = 1; i <= 200; i++) 'line $i\n'].join();

    setUp(() {
      writer = Scripted();
      w = Session(ParallelServer(claude: writer, name: 'scripted', discover: () async => hub.info));
    });
    tearDown(() => w.close());

    Future<String> edit(String text, String reply, {String? rewrite}) async {
      await bob.write('doc.md', text);
      writer.replies.addAll([reply, if (rewrite != null) rewrite]);
      await w.tool('edit', {
        'files': [
          {'path': 'doc.md', 'change': 'c'},
        ],
      });
      return w.waitFor(RegExp('(done|failed) #1'));
    }

    test('reads a reply with \\r\\n line breaks', () async {
      final reply = '<<<<<<< SEARCH\r\nline 5\r\n=======\r\nline five\r\n>>>>>>> REPLACE\r\n';
      expect(await edit(head, reply), contains('done #1: edited doc.md (1 replacement, v'));
      expect(onDisk('doc.md'), head.replaceFirst('line 5\n', 'line five\n'));
    });

    test('splits a block at the right ======= when the file has one', () async {
      final text = 'Title\n=======\nold\n$head';
      final reply = '<<<<<<< SEARCH\nTitle\n=======\nold\n=======\nTitle\n=======\nnew\n>>>>>>> REPLACE\n';
      expect(await edit(text, reply), contains('done #1: edited doc.md (1 replacement, v'));
      expect(onDisk('doc.md'), 'Title\n=======\nnew\n$head');
    });

    test('rewrites the file when no ======= split fits it', () async {
      final reply = '<<<<<<< SEARCH\nnope\n=======\nnah\n=======\nx\n>>>>>>> REPLACE\n';
      expect(await edit(head, reply, rewrite: 'whole\n'),
          contains('done #1: wrote doc.md (patch failed: block 1 has more than one ======= line; rewrote'));
      expect(onDisk('doc.md'), 'whole\n');
    });

    test('changes the last line of a file with no final line break', () async {
      final text = '${head}end';
      expect(await edit(text, '<<<<<<< SEARCH\nend\n=======\nfin\n>>>>>>> REPLACE\n'), contains('done #1: edited doc.md'));
      expect(onDisk('doc.md'), '${head}fin');
    });

    test('an empty reply rewrites the file', () async {
      expect(await edit(head, '', rewrite: 'whole\n'), contains('patch failed: the reply was empty; rewrote'));
    });
  });
}

/// A writer that sends [replies] in turn, whatever it is asked.
class Scripted extends ClaudeCode {
  Scripted() : super(command: const ['unused']);

  final replies = <String>[];

  @override
  Future<void> write(String prompt, void Function(String text) onText, {String system = '', String? model}) async {
    final reply = replies.removeAt(0);
    for (var i = 0; i < reply.length; i += 7) {
      onText(reply.substring(i, min(i + 7, reply.length)));
    }
  }
}
