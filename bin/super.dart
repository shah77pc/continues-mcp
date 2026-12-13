import 'dart:io';

import 'package:continues/continues.dart';

import 'src/cli.dart';

const _usage = '''usage: super [--name <agent>] [--jobs <n>] [--depth <d>] [--sub-jobs <k>]
       super --agent --name <agent> [--depth <d>] [--jobs <k>]

MCP server on stdin/stdout for Claude Code. Like parallel it connects to the
uide hub for the current folder and hands whole files to Claude Code writers;
it also starts full Claude Code agents (claude -p, on your Claude Code
login) that work in the workspace at the same time. Up to n writers and n
agents run at once (default 8). Each agent may split its part among up to k
sub-agents of its own (default 2), d levels deep (default 1, at most 3; 0
turns it off): every level multiplies how many agents can run at once.

With --agent it is the server such an agent works through: continues, with
every write applied at once, plus agents, stop and status while --depth is
above 0 (default 0), and check when the lead set checks. --jobs is then how
many sub-agents run at once (default 2). It finds its checks and the files
the agent may change in the CONTINUES_AGENT environment variable.

  --name <agent>   the name on the hub (default claude-super)
  --jobs <n>       writers and agents that run at once, 1 or more
  --depth <d>      levels of sub-agents, 0 to 3
  --sub-jobs <k>   sub-agents each agent runs at once, 1 or more
  --agent          serve one agent of a team
  -h, --help       print this and exit''';

/// The options of `super`.
final superOptions = [
  Option('--name', readName),
  Option('--jobs', readCount(1)),
  Option('--depth', readCount(0, 3)),
  Option('--sub-jobs', readCount(1)),
];

/// The flags of `super`.
const superFlags = {'--agent'};

/// Throws [UsageError] for options that do not go together.
void validateSuper(Parsed parsed) {
  if (!parsed.flags.contains('--agent')) return;
  if (parsed.values.containsKey('--sub-jobs')) {
    throw UsageError('--sub-jobs is for the lead; with --agent, --jobs is how many sub-agents run at once');
  }
  if (!parsed.values.containsKey('--name')) throw UsageError('--agent needs --name, the agent\'s name on the hub');
}

Future<void> main(List<String> args) async {
  final parsed = await parseOrExit('super', _usage, args, superOptions, flags: superFlags, validate: validateSuper);
  final name = parsed.get<String>('--name') ?? 'claude-super';
  final jobs = parsed.get<int>('--jobs'), depth = parsed.get<int>('--depth');
  // This same program serves the agents: compiled, or run as a script by dart.
  final agentServer = [...selfCommand(), '--agent'];
  final ContinuesServer server;
  if (!parsed.flags.contains('--agent')) {
    server = SuperServer(
      claude: ClaudeCode(),
      agentServer: agentServer,
      jobs: jobs ?? 8,
      depth: depth ?? 1,
      subJobs: parsed.get<int>('--sub-jobs') ?? 2,
      name: name,
    );
  } else {
    try {
      server = AgentServer(
        claude: ClaudeCode(),
        agentServer: agentServer,
        name: name,
        depth: depth ?? 0,
        jobs: jobs ?? 2,
        config: Platform.environment[AgentServer.configVariable],
      );
    } on FormatException catch (e) {
      const variable = AgentServer.configVariable;
      await fail('super', e.message.startsWith(variable) ? e.message : '$variable: ${e.message}');
    }
  }
  await serveStdio(server);
}
