/// Stands in for `claude -p --output-format stream-json`: reads the prompt
/// from stdin, logs it with its arguments to `<log dir>/<pid>.json`, and
/// streams a reply the prompt picks, three characters per event. Given
/// `--mcp-config` it is an agent: it also logs where it runs, its UIDE_URL
/// and its MCP config, says one line and reads `notes.md` (without waiting
/// for the result), and reports back with no reply text. Told to HANG, it
/// first starts writing an edit and never finishes it.
///
/// A writer whose system prompt asks for search/replace blocks answers a
/// change with one block per line of the `<file>` holding "old", turning it
/// into "new": wrapped in a code fence when told FENCED, with blocks that are
/// never closed when told BROKEN, and searching for text not in the file when
/// told MISMATCH. Told NOTHING TO DO it says NO CHANGES; told SLOW it waits
/// 30 ms between events. A whole-file writer told "old with new" sends the
/// `<file>` back with every "old" turned into "new". Told `REPLY FILE: <path>`,
/// any writer replies with exactly that file's text, before every other mode.
///
/// usage: dart fake_claude.dart <log dir> [claude flags...]
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

Future<void> main(List<String> args) async {
  final prompt = await stdin.transform(utf8.decoder).join();
  final mcp = args.indexOf('--mcp-config');
  _log('${args.first}/$pid.json', jsonEncode({
    'args': args.skip(1).toList(),
    'prompt': prompt,
    'cwd': Directory.current.path,
    'uide': Platform.environment['UIDE_URL'],
    if (mcp > 0) 'mcp': jsonDecode(File(args[mcp + 1]).readAsStringSync()),
  }));

  void emit(Map<String, Object?> line) => stdout.writeln(jsonEncode(line));
  void event(Map<String, Object?> e) => emit({'type': 'stream_event', 'event': e, 'parent_tool_use_id': null});

  if (mcp > 0) {
    emit({'type': 'system', 'subtype': 'init', 'tools': <String>[], 'mcp_servers': <String>[]});
    emit({
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Reading the notes first.'},
          {'type': 'tool_use', 'id': 'toolu_1', 'name': 'mcp__continues__read', 'input': {'path': 'notes.md'}},
        ],
      },
      'parent_tool_use_id': null,
    });
    await stdout.flush();
    if (prompt.contains('HANG')) {
      event({
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'tool_use', 'id': 'toolu_2', 'name': 'mcp__continues__edit', 'input': <String, Object?>{}},
      });
      event({
        'type': 'content_block_delta',
        'index': 0,
        'delta': {'type': 'input_json_delta', 'partial_json': '{"path": "a.md"'},
      });
      await stdout.flush();
      await Future<void>.delayed(const Duration(hours: 1));
    }
    final name = RegExp(r'YOU ARE: (\S+)').firstMatch(prompt)?[1];
    emit({'type': 'result', 'subtype': 'success', 'is_error': false, 'num_turns': 3, 'result': 'report from $name\n'});
    await stdout.flush();
    return;
  }

  final path = RegExp(r'YOUR FILE: (\S+)').firstMatch(prompt)?[1] ?? '';
  if (prompt.contains('NOT LOGGED IN')) {
    emit({'type': 'result', 'subtype': 'success', 'is_error': true, 'result': 'Not logged in · Please run /login'});
    await stdout.flush();
    exit(1);
  }
  final system = args.indexOf('--system-prompt');
  final patch = system > 0 && args[system + 1].contains('search/replace');
  final file = RegExp(r'<file>\n([\s\S]*)</file>').firstMatch(prompt)?[1] ?? '';
  final reply = RegExp(r'REPLY FILE: (\S+)').firstMatch(prompt)?[1];
  final (text, stop) = switch (prompt) {
    _ when reply != null => (File(reply).readAsStringSync(), 'end_turn'),
    _ when prompt.contains('CUT OFF') => ('half a fi', 'max_tokens'),
    _ when patch => (_blocks(prompt, file), 'end_turn'),
    _ when prompt.contains('old with new') => (file.replaceAll('old', 'new'), 'end_turn'),
    _ when prompt.contains('<file>\none\n</file>') => ('ONE\n', 'end_turn'),
    _ when path.endsWith('.py') => ("```python\nprint('$path')\n```\n", 'end_turn'),
    _ => ('<p>$path</p>\n', 'end_turn'),
  };

  emit({'type': 'system', 'subtype': 'init', 'tools': <String>[], 'mcp_servers': <String>[]});
  event({
    'type': 'message_start',
    'message': {'id': 'msg_1', 'model': 'claude-opus-5-5'},
  });
  event({
    'type': 'content_block_start',
    'index': 0,
    'content_block': {'type': 'text', 'text': ''},
  });
  for (var i = 0; i < text.length; i += 3) {
    event({
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text.substring(i, min(i + 3, text.length))},
    });
    await stdout.flush();
    if (prompt.contains('SLOW')) await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  event({'type': 'content_block_stop', 'index': 0});
  event({
    'type': 'message_delta',
    'delta': {'stop_reason': stop},
  });
  event({'type': 'message_stop'});
  emit({'type': 'result', 'subtype': 'success', 'is_error': false, 'stop_reason': stop, 'result': text});
  await stdout.flush();
}

/// Writes [text] to [path] whole: built outside the log dir and moved in, so
/// a test listing the log never reads half a log.
void _log(String path, String text) {
  final part = File('${Directory.systemTemp.path}/fake_claude.$pid.json');
  try {
    part.writeAsStringSync(text, flush: true);
    part.renameSync(path);
  } on FileSystemException {
    File(path).writeAsStringSync(text);
    if (part.existsSync()) part.deleteSync();
  }
}

/// The search/replace reply to [prompt] for [file].
String _blocks(String prompt, String file) {
  if (prompt.contains('NOTHING TO DO')) return 'NO CHANGES\n';
  final blocks = [
    for (final line in file.split('\n'))
      if (line.contains('old'))
        '<<<<<<< SEARCH\n${prompt.contains('MISMATCH') ? '$line!' : line}\n=======\n${line.replaceAll('old', 'new')}\n'
            '${prompt.contains('BROKEN') ? '' : '>>>>>>> REPLACE\n'}',
  ].join('\n');
  return prompt.contains('FENCED') ? '```diff\n$blocks```\n' : blocks;
}
