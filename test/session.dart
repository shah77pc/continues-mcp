import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';
import 'package:test/test.dart';

/// One MCP session, driven the way Claude Code drives the server over stdio.
class Session {
  Session(ContinuesServer server) {
    done = server.serve(_in.stream, _onFrame);
  }

  final _in = StreamController<String>();
  final _replies = <Object?, Completer<Map<String, Object?>>>{};
  late final Future<void> done;
  var _ids = 0;

  void _onFrame(String line) {
    final m = jsonDecode(line) as Map<String, Object?>;
    _replies.remove(m['id'])?.complete(m);
  }

  Future<Map<String, Object?>> request(String method, [Map<String, Object?>? params]) {
    final id = ++_ids;
    final reply = _replies[id] = Completer();
    _in.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params}));
    return reply.future.timeout(
      const Duration(seconds: 40),
      onTimeout: () {
        _replies.remove(id);
        throw TimeoutException('no reply to $method #$id ${jsonEncode(params)}');
      },
    );
  }

  Future<({String text, bool error})> tool(String name, [Map<String, Object?> args = const {}]) async {
    final r = (await request('tools/call', {'name': name, 'arguments': args}))['result']! as Map;
    return (text: ((r['content']! as List).single as Map)['text']! as String, error: r['isError']! as bool);
  }

  /// Calls wait until the results so far contain [pattern], for at most
  /// [within] (less than the default test timeout, so a miss fails with what
  /// was seen); returns them.
  Future<String> waitFor(Pattern pattern, {String before = '', Duration within = const Duration(seconds: 25)}) async {
    final seen = StringBuffer(before);
    final clock = Stopwatch()..start();
    bool found() => seen.toString().contains(pattern);
    while (!found() && clock.elapsed < within) {
      final left = (within - clock.elapsed).inMilliseconds.clamp(1, 2000);
      seen.writeln((await tool('wait', {'ms': left})).text);
    }
    if (!found()) fail('never saw $pattern in ${clock.elapsed.inMilliseconds} ms:\n$seen');
    return seen.toString();
  }

  Future<void> close() async {
    await _in.close();
    await done;
  }
}

/// The command that runs test/fake_claude.dart logging to [logDir]: a kernel
/// snapshot compiled once per change of the fake and shared by every test
/// file, so a run starts without compiling the fake from source each time
/// (and is far less likely to be killed before it logs). Falls back to the
/// source when the snapshot cannot be built.
Future<List<String>> fakeClaude(String logDir) async =>
    [Platform.resolvedExecutable, await (_fake ??= _fakeSnapshot()), logDir];

Future<String>? _fake;

Future<String> _fakeSnapshot() async {
  final source = File('test/fake_claude.dart').absolute;
  final bytes = await source.readAsBytes();
  var hash = 0x811c9dc5;
  for (final b in bytes) {
    hash = ((hash ^ b) * 0x01000193) & 0xffffffff;
  }
  final cache = Directory('.dart_tool/fake_claude').absolute;
  final dill = File('${cache.path}/${hash.toRadixString(16)}.dill');
  if (dill.existsSync()) return dill.path;
  try {
    await cache.create(recursive: true);
    // Built under a name of its own, then moved into place, so test files
    // building it at once never run a half-written snapshot.
    final part = '${dill.path}.$pid.${DateTime.now().microsecondsSinceEpoch}';
    final r = await Process.run(Platform.resolvedExecutable, ['compile', 'kernel', source.path, '-o', part]);
    if (r.exitCode != 0) return source.path;
    try {
      await File(part).rename(dill.path);
    } on FileSystemException {
      // Another test file moved its copy in first.
      if (File(part).existsSync()) await File(part).delete();
    }
    return dill.existsSync() ? dill.path : source.path;
  } on Object {
    return source.path;
  }
}
