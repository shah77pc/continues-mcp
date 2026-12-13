import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';
import 'package:test/test.dart';
import 'package:uide_server/uide_server.dart';

import 'session.dart';

void main() {
  late Directory dir, log;
  late UideServer hub;
  late Session ui;

  final config = {
    'lead': 'lead',
    'owns': ['web/', 'README.md'],
    'owners': {
      'ui': ['web/', 'README.md'],
      'api': ['app.py'],
      'db': ['web/schema.sql'],
    },
  };

  ClaudeCode fake() => ClaudeCode(command: [Platform.resolvedExecutable, File('test/fake_claude.dart').absolute.path, log.path]);

  Session agent(Map<String, Object?>? config, {String name = 'ui', int depth = 0}) => Session(AgentServer(
    claude: fake(),
    agentServer: ['agent-server', '--agent'],
    name: name,
    depth: depth,
    config: config == null ? null : jsonEncode({'root': dir.path, ...config}),
    discover: () async => hub.info,
  ));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owns');
    log = await Directory.systemTemp.createTemp('owns-log');
    hub = await UideServer.start(root: dir.path, port: 0);
    ui = agent(config);
  });

  tearDown(() async {
    await ui.close();
    await hub.close();
    await dir.delete(recursive: true);
    await log.delete(recursive: true);
  });

  /// Every Claude Code run started so far.
  List<Map<String, Object?>> runs() => [
    for (final f in log.listSync().whereType<File>()) jsonDecode(f.readAsStringSync()) as Map<String, Object?>,
  ];

  test('an agent with owns changes its own files', () async {
    expect((await ui.tool('rewrite', {'path': 'web/index.html', 'text': '<p>hi</p>\n'})).text, startsWith('queued #1'));
    expect((await ui.tool('type', {'path': './WEB\\app.js', 'text': 'go();\n'})).text, startsWith('queued #2'));
    expect((await ui.tool('type', {'path': 'readme.md', 'text': '# ui\n'})).text, startsWith('queued #3'));
    await ui.waitFor('done #3', before: await ui.waitFor('done #2', before: await ui.waitFor('done #1')));
    expect(File('${dir.path}/web/index.html').readAsStringSync(), '<p>hi</p>\n');
    // It still reads anything.
    expect((await ui.tool('read', {'path': 'app.py'})).text, isNot(contains('not_yours')));
  });

  test('a change outside its owns fails and names who to ask', () async {
    for (final (tool, args, error) in [
      ('type', {'path': 'app.py', 'text': 'x'}, "not_yours: app.py is api's part; ask api with say"),
      ('edit', {'path': 'web/../app.py', 'edits': [{'old': 'a', 'new': 'b'}]}, "not_yours: app.py is api's part"),
      ('rewrite', {'path': 'web/schema.sql', 'text': 'x'}, "not_yours: web/schema.sql is db's part; ask db with say"),
      ('rewrite', {'path': 'notes.txt', 'text': 'x'}, "not_yours: notes.txt is nobody's part; ask lead with say"),
      ('type', {'path': 'web', 'text': 'x'}, "not_yours: web is nobody's part"),
      ('type', {'path': '../outside.txt', 'text': 'x'}, 'not_yours: ../outside.txt is outside the workspace'),
    ]) {
      final r = await ui.tool(tool, args);
      expect(r.error, isTrue, reason: '$tool $args');
      expect(r.text, startsWith(error));
    }
    expect(File('${dir.path}/app.py').existsSync(), isFalse);
  });

  test('an agent without owns changes any file', () async {
    final free = agent(null, name: 'free');
    try {
      expect((await free.tool('rewrite', {'path': 'app.py', 'text': 'x\n'})).text, startsWith('queued #1'));
      await free.waitFor('done #1');
    } finally {
      await free.close();
    }
  });

  test('sub-agents own a part of their agent\'s files, and get its checks', () async {
    final lead = agent({
      ...config,
      'checks': [
        {'name': 'test', 'run': ['dart', 'test']},
      ],
    }, name: 'ui', depth: 1);
    try {
      for (final (args, error) in [
        ({'agents': [{'name': 'nav', 'goal': 'x', 'owns': ['app.py']}]}, 'bad_input: nav: app.py is outside your own files (web/, README.md)'),
        ({'agents': [{'name': 'nav', 'goal': 'x', 'owns': ['web']}]}, 'bad_input: nav: web is outside your own files'),
        ({'agents': [{'name': 'nav', 'goal': 'x'}], 'checks': [{'name': 'rm', 'run': ['rm']}]}, 'bad_input: only the lead sets checks'),
        ({'agents': [{'name': 'nav', 'goal': 'x', 'owns': ['web/nav/']}, {'name': 'bar', 'goal': 'y', 'owns': ['web/Nav/']}]},
            'bad_input: bar and nav both own web/Nav/'),
      ]) {
        final r = await lead.tool('agents', {'task': 't', ...args});
        expect(r.error, isTrue);
        expect(r.text, contains(error));
      }
      expect(runs(), isEmpty);

      await lead.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'nav', 'goal': 'the nav bar', 'owns': ['web/nav/']},
          {'name': 'rest', 'goal': 'the rest'},
        ],
      });
      await lead.waitFor('done #2', before: await lead.waitFor('done #1'));
      final started = {
        for (final run in runs()) RegExp(r'YOU ARE: (\S+)').firstMatch(run['prompt']! as String)![1]: run,
      };
      final env = (((started['ui-nav']!['mcp']! as Map)['mcpServers']! as Map)['continues'] as Map)['env'] as Map;
      final nav = jsonDecode(env[AgentServer.configVariable] as String) as Map;
      expect(nav['lead'], 'ui');
      expect(Directory(nav['root']! as String).resolveSymbolicLinksSync().toLowerCase(),
          dir.resolveSymbolicLinksSync().toLowerCase());
      expect(nav['owns'], ['web/nav/']);
      expect(nav['checks'], [
        {'name': 'test', 'run': ['dart', 'test']},
      ]);
      expect(nav['owners'], {
        ...config['owners']! as Map,
        'ui-nav': ['web/nav/'],
        'ui-rest': ['web/', 'README.md'],
      });
      final args = (started['ui-nav']!['args']! as List).join(' | ');
      expect(started['ui-nav']!['prompt'], contains('YOUR FILES: web/nav/'));
      expect(args, contains('mcp__continues__check runs the checks ui set up'));
      expect(args, isNot(contains('You cannot run commands')));
      expect(started['ui-nav']!['prompt'], allOf(contains('- nav: the nav bar (owns web/nav/)'), contains('- rest: the rest (owns web/, README.md)')));

      // The sub-agent's own server holds it to its part, and names the owner.
      final sub = agent(nav.cast<String, Object?>(), name: 'ui-nav');
      try {
        expect((await sub.tool('rewrite', {'path': 'web/index.html', 'text': 'x'})).text,
            startsWith("not_yours: web/index.html is ui-rest's part; ask ui-rest with say"));
        expect((await sub.tool('rewrite', {'path': 'web/nav/bar.js', 'text': 'x'})).text, startsWith('queued #1'));
        await sub.waitFor('done #1');
      } finally {
        await sub.close();
      }
    } finally {
      await lead.close();
    }
  });

  test('an agent keeps off a folder it gave a sub-agent while that one runs', () async {
    final lead = agent(config, name: 'ui', depth: 1);
    try {
      await lead.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'nav', 'goal': 'HANG', 'owns': ['web/nav/']},
        ],
      });
      await lead.waitFor('#1 agent nav started');
      expect((await lead.tool('rewrite', {'path': 'web/nav/bar.js', 'text': 'x'})).text,
          startsWith("not_yours: web/nav/bar.js is ui-nav's part; ask ui-nav with say"));
      expect((await lead.tool('rewrite', {'path': 'web/index.html', 'text': 'x'})).text, startsWith('queued #2'));
      await lead.tool('stop', {'name': 'nav'});
      await lead.waitFor('failed #1');
      expect((await lead.tool('rewrite', {'path': 'web/nav/bar.js', 'text': 'x'})).text, startsWith('queued #3'));
      await lead.waitFor('done #3');
    } finally {
      await lead.close();
    }
  });

  test('a sub-agent cannot take the hub name of another agent on the team', () async {
    final lead = agent({
      ...config,
      'owners': {...config['owners']! as Map, 'ui-nav': ['app.py']},
    }, name: 'ui', depth: 1);
    try {
      final r = await lead.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'nav', 'goal': 'x'},
        ],
      });
      expect(r.error, isTrue);
      expect(r.text, contains('bad_input: the name nav is taken'));
      expect(runs(), isEmpty);
    } finally {
      await lead.close();
    }
  });

  test('an agent without owns keeps off the files of its running sub-agents', () async {
    final free = agent({'lead': 'lead'}, name: 'free', depth: 1);
    try {
      await free.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'nav', 'goal': 'HANG', 'owns': ['web/nav/']},
        ],
      });
      await free.waitFor('#1 agent nav started');
      expect((await free.tool('rewrite', {'path': 'web/nav/bar.js', 'text': 'x'})).text,
          startsWith("not_yours: web/nav/bar.js is free-nav's part; ask free-nav with say"));
      expect((await free.tool('rewrite', {'path': 'app.py', 'text': 'x'})).text, startsWith('queued #2'));
      final stopped = await free.tool('stop', {'name': 'nav'});
      await free.waitFor('failed #1', before: stopped.text);
      expect((await free.tool('rewrite', {'path': 'web/nav/bar.js', 'text': 'x'})).text, startsWith('queued #3'));
      await free.waitFor('done #3');
    } finally {
      await free.close();
    }
  });

  test('a bad config stops the agent server from starting', () {
    for (final bad in ['not json', '[]', '{"owns": "web/"}', '{"checks": [{"name": "t"}]}', '{"owners": {"a": ["/abs"]}}']) {
      expect(
        () => AgentServer(claude: ClaudeCode(), agentServer: ['x'], name: 'a', config: bad),
        throwsFormatException,
        reason: bad,
      );
    }
  });
}
