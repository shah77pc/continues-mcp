import 'package:continues/continues.dart';

import 'src/cli.dart';

const _usage = '''usage: continues [--name <agent>] [--cps <n>]

MCP server on stdin/stdout for Claude Code. It connects to the uide hub for
the current folder (UIDE_URL first, else the nearest .uide/hub.json) and
types writes in the background at n characters per second (default 300;
0 types each write in one go).

  --name <agent>  the name on the hub (default claude-continues)
  --cps <n>       characters per second, 0 or more (default 300)
  -h, --help      print this and exit''';

/// The options of `continues`.
final continuesOptions = [Option('--name', readName), Option('--cps', readCount(0))];

Future<void> main(List<String> args) async {
  final parsed = await parseOrExit('continues', _usage, args, continuesOptions);
  await serveStdio(ContinuesServer(
    name: parsed.get<String>('--name') ?? 'claude-continues',
    cps: parsed.get<int>('--cps') ?? 300,
  ));
}
