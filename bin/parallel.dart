import 'package:continues/continues.dart';

import 'src/cli.dart';

const _usage = '''usage: parallel [--name <agent>] [--jobs <n>]

MCP server on stdin/stdout for Claude Code. Like continues it connects to
the uide hub for the current folder, but write and edit hand the text to
Claude Code writers (claude -p, on your Claude Code login), one per file,
that stream their files into the workspace up to n at once (default 8).

  --name <agent>  the name on the hub (default claude-parallel)
  --jobs <n>      writers that stream at once, 1 or more (default 8)
  -h, --help      print this and exit''';

/// The options of `parallel`.
final parallelOptions = [Option('--name', readName), Option('--jobs', readCount(1))];

Future<void> main(List<String> args) async {
  final parsed = await parseOrExit('parallel', _usage, args, parallelOptions);
  await serveStdio(ParallelServer(
    claude: ClaudeCode(),
    jobs: parsed.get<int>('--jobs') ?? 8,
    name: parsed.get<String>('--name') ?? 'claude-parallel',
  ));
}
