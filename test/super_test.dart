import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';
import 'package:test/test.dart';
import 'package:uide_server/uide_server.dart';

import 'session.dart';

void main() {
  late Directory dir, log;
  late UideServer hub;
  late Session s;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('super');
    log = await Directory.systemTemp.createTemp('super-log');
    hub = await UideServer.start(root: dir.path, port: 0);
    final fake = File('test/fake_claude.dart').absolute.path;
    final claude = ClaudeCode(command: [Platform.resolvedExecutable, fake, log.path]);
    s = Session(SuperServer(
      claude: claude,
      agentServer: ['agent-server', '--agent'],
      jobs: 2,
      name: 'lead',
      discover: () async => hub.info,
    ));
  });

  tearDown(() async {
    await s.close();
    await hub.close();
    await dir.delete(recursive: true);
    await log.delete(recursive: true);
  });

  /// Every Claude Code run started so far.
  List<Map<String, Object?>> runs() => [
    for (final f in log.listSync().whereType<File>()) jsonDecode(f.readAsStringSync()) as Map<String, Object?>,
  ];

  String real(String path) => Directory(path).resolveSymbolicLinksSync().toLowerCase();

  test('lists its tools', () async {
    final init = (await s.request('initialize', {'protocolVersion': '2025-06-18'}))['result']! as Map;
    expect((init['serverInfo']! as Map)['name'], 'continues-super');
    final tools = ((await s.request('tools/list'))['result']! as Map)['tools']! as List;
    expect([for (final t in tools) (t as Map)['name']], ['write', 'edit', 'agents', 'stop', 'status', 'read', 'files', 'say', 'wait']);
  });

  test('agents runs one Claude Code agent per goal in the workspace and reports back', () async {
    final queued = await s.tool('agents', {
      'task': 'a tiny site',
      'contract': 'ui owns web/, api owns app.py',
      'agents': [
        {'name': 'ui', 'goal': 'build the page', 'model': 'sonnet'},
        {'name': 'api', 'goal': 'build the server'},
      ],
    });
    expect(queued.text, 'queued #1: agent ui\nqueued #2: agent api');
    final seen = await s.waitFor('done #2', before: await s.waitFor('done #1'));
    expect(seen, allOf(contains('agent ui finished (3 turns'), contains('report from ui'), contains('report from api')));
    final status = (await s.tool('status')).text;
    expect(status, matches(RegExp(r'^ui: done \d+s, 1 tool call, last: read notes\.md\napi: done ')));

    final started = runs();
    expect(started, hasLength(2));
    for (final run in started) {
      final args = (run['args']! as List).join(' | ');
      expect(args, allOf(startsWith('-p | --output-format | stream-json'), contains('--tools | Read,Glob,Grep |')));
      expect(args, allOf(contains('--allowedTools | mcp__continues |'), contains('--permission-prompts | none |')));
      expect(args, contains('--setting-sources |  |'));
      expect(run['prompt'], allOf(contains('ui owns web/'), contains('- api: build the server')));
      expect(real(run['cwd']! as String), real(dir.path));
      expect(run['uide'], '${hub.info.ws}');
      final who = RegExp(r'YOU ARE: (\S+)').firstMatch(run['prompt']! as String)![1];
      expect(((run['mcp']! as Map)['mcpServers']! as Map)['continues'], {
        'command': 'agent-server',
        'args': ['--agent', '--name', who, '--depth', '1', '--jobs', '2'],
      });
      // One level down by default: each agent may split its part.
      expect(args, contains('mcp__continues__agents, up to 2 running at once'));
      expect(args, endsWith(who == 'ui' ? '--model | sonnet' : '--model | claude-opus-5-5'));
      // Without checks or owns its server gets no config, and it is told it cannot run commands.
      expect(args, allOf(contains('You cannot run commands.'), isNot(contains('mcp__continues__check'))));
    }
  });

  test('agents takes checks for every agent it starts, and owns for each', () async {
    final tools = ((await s.request('tools/list'))['result']! as Map)['tools']! as List;
    final schema = (tools.cast<Map>().firstWhere((t) => t['name'] == 'agents')['inputSchema']! as Map)['properties']! as Map;
    expect(((schema['checks']! as Map)['items']! as Map)['required'], ['name', 'run']);
    expect(((((schema['agents']! as Map)['items']! as Map)['properties']! as Map)['owns']! as Map)['type'], 'array');
    final init = (await s.request('initialize', {'protocolVersion': '2025-06-18'}))['result']! as Map;
    expect(init['instructions'], allOf(contains('except the checks you give an agents call'), contains('Give each agent owns')));
  });

  test('agents hands each agent its checks, its files and who owns the rest', () async {
    await s.tool('agents', {
      'task': 'a tiny site',
      'agents': [
        {'name': 'ui', 'goal': 'build the page', 'owns': ['web/', './web/', 'README.md']},
        {'name': 'api', 'goal': 'build the server', 'owns': ['app.py']},
        {'name': 'docs', 'goal': 'write the docs'},
      ],
      'checks': [
        {'name': 'test', 'run': ['dart', 'test'], 'cwd': 'pkg/'},
        {'name': 'lint', 'run': ['dart', 'analyze']},
      ],
    });
    await s.waitFor('done #3', before: await s.waitFor('done #2', before: await s.waitFor('done #1')));
    final started = {
      for (final run in runs()) RegExp(r'YOU ARE: (\S+)').firstMatch(run['prompt']! as String)![1]: run,
    };
    Map<String, Object?> configOf(String who) {
      final server = ((started[who]!['mcp']! as Map)['mcpServers']! as Map)['continues'] as Map;
      return jsonDecode((server['env']! as Map)[AgentServer.configVariable] as String) as Map<String, Object?>;
    }

    final ui = configOf('ui');
    expect(real(ui['root']! as String), real(dir.path));
    expect(ui['lead'], 'lead');
    expect(ui['owns'], ['web/', 'README.md']);
    expect(ui['checks'], [
      {'name': 'test', 'run': ['dart', 'test'], 'cwd': 'pkg'},
      {'name': 'lint', 'run': ['dart', 'analyze']},
    ]);
    final owners = {
      'ui': ['web/', 'README.md'],
      'api': ['app.py'],
    };
    expect(ui['owners'], owners);
    expect(configOf('api')['owns'], ['app.py']);
    // An agent without owns may change any file, but still gets the checks.
    expect(configOf('docs')['owns'], isEmpty);
    expect(configOf('docs')['owners'], owners);

    final args = (started['ui']!['args']! as List).join(' | ');
    expect(started['ui']!['prompt'], contains('YOUR FILES: web/, README.md'));
    expect(args, contains('mcp__continues__check runs the checks lead set up'));
    // One system prompt for the whole call, so the prompt cache can share it.
    String systemOf(String who) {
      final a = started[who]!['args']! as List;
      return a[a.indexOf('--append-system-prompt') + 1] as String;
    }

    expect(systemOf('ui'), systemOf('api'));
    expect(args, allOf(contains('test: dart test in pkg/; lint: dart analyze'), contains('Run them before you report')));
    expect(args, allOf(contains('the checks you ran and how they ended'), isNot(contains('You cannot run commands'))));
    expect(started['ui']!['prompt'], allOf(contains('- ui: build the page (owns web/, README.md)'), contains('- docs: write the docs\n')));

    // What the lead hands over is what the agent's server works from.
    final agent = Session(AgentServer(
      claude: ClaudeCode(),
      agentServer: ['agent-server', '--agent'],
      name: 'ui',
      depth: 0,
      config: jsonEncode(ui),
      discover: () async => hub.info,
    ));
    try {
      final tools = ((await agent.request('tools/list'))['result']! as Map)['tools']! as List;
      expect([for (final t in tools) (t as Map)['name']], ['type', 'rewrite', 'edit', 'read', 'files', 'say', 'wait', 'check']);
      expect((await agent.tool('rewrite', {'path': 'app.py', 'text': 'x'})).text, startsWith("not_yours: app.py is api's part"));
      expect((await agent.tool('check', {'name': 'test'})).text, contains('not_found: test runs in pkg, which does not exist'));
    } finally {
      await agent.close();
    }
  });

  test('bad checks and owns fail before anything starts', () async {
    for (final (extra, error) in [
      ({'checks': 'dart test'}, 'checks must be a list'),
      ({'checks': [{'name': 'a b', 'run': ['x']}]}, 'check names use only'),
      ({'checks': [{'name': 't', 'run': <String>[]}]}, 'run must be a non-empty list of strings'),
      ({'checks': [{'name': 't', 'run': [1]}]}, 'run must be a non-empty list of strings'),
      ({'checks': [{'name': 't', 'run': ['x'], 'cwd': '../up'}]}, 'cwd must be a repo-relative folder'),
      ({'checks': [{'name': 't', 'run': ['x'], 'cwd': 'C:/abs'}]}, 'cwd must be a repo-relative folder'),
      ({'checks': [{'name': 't', 'run': ['x']}, {'name': 't', 'run': ['y']}]}, 'the check t is listed twice'),
    ]) {
      final r = await s.tool('agents', {'task': 't', 'agents': [{'name': 'a', 'goal': 'x'}], ...extra});
      expect(r.error, isTrue);
      expect(r.text, contains(error));
    }
    for (final (owns, error) in [
      ('web/', 'a: owns must be a list of paths'),
      (['/etc/'], 'a: owns: "/etc/" is not a repo-relative file or folder'),
      (['../x'], 'is not a repo-relative file or folder'),
      ([''], 'is not a repo-relative file or folder'),
    ]) {
      final r = await s.tool('agents', {'task': 't', 'agents': [{'name': 'a', 'goal': 'x', 'owns': owns}]});
      expect(r.error, isTrue);
      expect(r.text, contains(error));
    }
    expect(runs(), isEmpty);
  });

  test('stop ends a running agent and frees its name', () async {
    await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'slow', 'goal': 'HANG'},
      ],
    });
    await s.waitFor('#1 agent slow started');
    expect((await s.tool('stop', {'name': 'slow'})).text, startsWith('stopping slow'));
    expect(await s.waitFor('failed #1'), contains('(agent slow): stopped'));
    final again = await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'slow', 'goal': 'quick this time'},
      ],
    });
    expect(again.text, startsWith('queued #2: agent slow'));
    await s.waitFor('done #2');
  });

  test('stop ends a queued agent at once and frees its name', () async {
    final one = Session(SuperServer(
      claude: ClaudeCode(command: await fakeClaude(log.path)),
      agentServer: ['agent-server', '--agent'],
      jobs: 1,
      name: 'lead',
      discover: () async => hub.info,
    ));
    try {
      await one.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'busy', 'goal': 'HANG'},
          {'name': 'next', 'goal': 'x'},
        ],
      });
      await one.waitFor('#1 agent busy started');
      expect((await one.tool('status')).text, contains('\nnext: queued'));
      final stopped = await one.tool('stop', {'name': 'next'});
      // It does not wait for busy to give up the only slot.
      expect(await one.waitFor('failed #2', before: stopped.text), contains('(agent next): stopped: stopped before it started'));
      expect((await one.tool('status')).text, matches(RegExp(r'^busy: running \d+s, .*\nnext: stopped 0s, 0 tool calls')));
      final again = await one.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'next', 'goal': 'x'},
          {'name': 'last', 'goal': 'x'},
        ],
      });
      expect(again.text, startsWith('queued #3: agent next\nqueued #4: agent last'));
      // The fake logs its run before its first tool call, so stopping it sooner would leave no log.
      var status = '';
      for (var i = 0; i < 200 && !status.contains('1 tool call'); i++) {
        status = (await one.tool('status')).text.split('\n').first;
        if (!status.contains('1 tool call')) await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final ended = await one.tool('stop', {'name': 'busy'});
      await one.waitFor('done #4', before: await one.waitFor('done #3', before: ended.text));
      // A name started again moves to the end of status.
      expect((await one.tool('status')).text, matches(RegExp(r'^busy: stopped .*\nnext: done .*\nlast: done ')));
    } finally {
      await one.close();
    }
    // The agent stopped while queued never ran.
    expect(runs(), hasLength(3));
  });

  test('no two agents are given the same path', () async {
    final both = await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'ui', 'goal': 'x', 'owns': ['web/']},
        {'name': 'api', 'goal': 'y', 'owns': ['app.py', './WEB/']},
      ],
    });
    expect(both.error, isTrue);
    expect(both.text, contains('bad_input: api and ui both own WEB/'));
    expect(runs(), isEmpty);

    await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'ui', 'goal': 'HANG', 'owns': ['web/']},
      ],
    });
    final api = {
      'task': 't',
      'agents': [
        {'name': 'api', 'goal': 'y', 'owns': ['web/']},
      ],
    };
    final taken = await s.tool('agents', api);
    expect(taken.text, contains('bad_input: api and ui both own web/'));
    await s.waitFor('#1 agent ui started', before: taken.text);
    final stopped = await s.tool('stop', {'name': 'ui'});
    await s.waitFor('failed #1', before: stopped.text);
    // Once it has ended its files are free again.
    expect((await s.tool('agents', api)).text, startsWith('queued #2: agent api'));
    await s.waitFor('done #2');
  });

  test('an agent server starts sub-agents one level down, named after it', () async {
    final agent = Session(AgentServer(
      claude: ClaudeCode(command: [Platform.resolvedExecutable, File('test/fake_claude.dart').absolute.path, log.path]),
      agentServer: ['agent-server', '--agent'],
      name: 'ui',
      discover: () async => hub.info,
    ));
    try {
      final tools = ((await agent.request('tools/list'))['result']! as Map)['tools']! as List;
      expect([for (final t in tools) (t as Map)['name']], containsAllInOrder(['type', 'rewrite', 'edit', 'wait', 'agents', 'stop', 'status']));
      final queued = await agent.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'nav', 'goal': 'the nav bar'},
        ],
      });
      expect(queued.text, 'queued #1: agent nav (on the hub as ui-nav)');
      expect(await agent.waitFor('done #1'), contains('report from ui-nav'));
      final run = runs().single;
      expect(((run['mcp']! as Map)['mcpServers']! as Map)['continues'], {
        'command': 'agent-server',
        'args': ['--agent', '--name', 'ui-nav', '--depth', '0', '--jobs', '2'],
      });
      final args = (run['args']! as List).join(' | ');
      expect(args, allOf(contains('led by ui.'), isNot(contains('mcp__continues__agents'))));
      // Who it is comes last in the prompt, so the system prompt is the same for every agent of a call.
      expect(run['prompt'], contains('YOU ARE: ui-nav\nYOUR GOAL: the nav bar'));
      expect(args, isNot(contains('ui-nav')));
      expect((await agent.tool('status')).text, startsWith('nav: done'));
    } finally {
      await agent.close();
    }
  });

  test('with depth 0 agents cannot start agents', () async {
    final flat = Session(SuperServer(
      claude: ClaudeCode(command: [Platform.resolvedExecutable, File('test/fake_claude.dart').absolute.path, log.path]),
      agentServer: ['agent-server', '--agent'],
      depth: 0,
      name: 'lead',
      discover: () async => hub.info,
    ));
    try {
      await flat.tool('agents', {
        'task': 't',
        'agents': [
          {'name': 'solo', 'goal': 'x'},
        ],
      });
      await flat.waitFor('done #1');
      final run = runs().single;
      expect((((run['mcp']! as Map)['mcpServers']! as Map)['continues'] as Map)['args'], ['--agent', '--name', 'solo', '--depth', '0', '--jobs', '2']);
      expect((run['args']! as List).join(' | '), isNot(contains('mcp__continues__agents')));
    } finally {
      await flat.close();
    }
  });

  test('closing the session stops the agents it started', () async {
    await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'slow', 'goal': 'HANG'},
      ],
    });
    await s.waitFor('#1 agent slow started');
    // The fake hangs for an hour unless it is stopped.
    await s.close().timeout(const Duration(seconds: 20));
  });

  test('status shows what each agent is doing, and what it did once it ends', () async {
    expect((await s.tool('status')).text, startsWith('no agents yet'));
    await s.tool('agents', {
      'task': 't',
      'agents': [
        {'name': 'slow', 'goal': 'HANG'},
      ],
    });
    await s.waitFor('#1 agent slow started');
    var status = '';
    for (var i = 0; i < 100 && !status.contains('writing'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      status = (await s.tool('status')).text;
    }
    expect(status, matches(RegExp(r'^slow: running \d+s, 1 tool call, now: writing edit \(15 chars\)')));
    await s.tool('stop', {'name': 'slow'});
    await s.waitFor('failed #1');
    expect((await s.tool('status')).text, matches(RegExp(r'^slow: stopped \d+s, 1 tool call, last: read notes\.md')));
  });

  test('bad agents fail before anything starts', () async {
    for (final (agents, error) in [
      ([{'name': 'a', 'goal': 'x'}, {'name': 'a', 'goal': 'y'}], 'a is listed twice'),
      ([{'name': 'a b', 'goal': 'x'}], 'agent names use only'),
      ([{'name': 'lead', 'goal': 'x'}], 'the name lead is taken'),
      ([{'name': 'a', 'goal': 'x', 'model': '--evil'}], 'is not a model name'),
    ]) {
      final r = await s.tool('agents', {'task': 't', 'agents': agents});
      expect(r.error, isTrue);
      expect(r.text, contains(error));
    }
    expect((await s.tool('stop', {'name': 'nobody'})).text, contains('not_found'));
    expect(runs(), isEmpty);
  });
}
