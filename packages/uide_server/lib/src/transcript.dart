/// Follows a Claude Code session transcript and reports the agent's reasoning
/// as it is written, so the IDE can show what the agent is thinking.
///
/// Claude Code appends each assistant message to a JSONL file under
/// `<config>/projects/<encoded-cwd>/<session-id>.jsonl`. This tails that file
/// from its end (never replaying history) and calls back with each new
/// `thinking`, `text` and `tool_use` block. It reads the file directly — the
/// transcript is the session's own, shown only in the user's own IDE.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A block of agent output from the transcript: [kind] is `thinking`, `text`
/// or `tool`, and [text] is the reasoning text or, for a tool, its name.
typedef ThoughtSink = void Function(String kind, String text);

class TranscriptTail {
  TranscriptTail({
    required this.onThought,
    Map<String, String>? environment,
    this.poll = const Duration(milliseconds: 300),
  }) : _env = environment ?? Platform.environment;

  final ThoughtSink onThought;
  final Map<String, String> _env;
  final Duration poll;

  Timer? _timer;
  RandomAccessFile? _file;
  final _pending = <int>[];
  var _started = false;

  /// Resolves the transcript path, seeks to its end, and polls for new lines.
  /// Does nothing (no error) when the session id or file cannot be found; the
  /// feature just stays dark.
  void start() {
    if (_started) return;
    _started = true;
    _timer = Timer.periodic(poll, (_) => _tick());
  }

  Future<void> stop() async {
    _started = false;
    _timer?.cancel();
    _timer = null;
    final file = _file;
    _file = null;
    await file?.close();
  }

  Future<void> _tick() async {
    try {
      var file = _file;
      if (file == null) {
        final path = _findTranscript();
        if (path == null) return;
        file = await File(path).open();
        _file = file;
        // Skip history: start at the current end.
        await file.setPosition(await file.length());
      }
      final length = await file.length();
      final pos = await file.position();
      if (length < pos) {
        // Truncated or rotated: start over from the top.
        await file.setPosition(0);
        _pending.clear();
        return;
      }
      if (length == pos) return;
      final chunk = await file.read(length - pos);
      _pending.addAll(chunk);
      final lastNl = _pending.lastIndexOf(0x0A);
      if (lastNl < 0) return;
      final lines = utf8.decode(_pending.sublist(0, lastNl), allowMalformed: true);
      _pending.removeRange(0, lastNl + 1);
      for (final line in lines.split('\n')) {
        if (line.trim().isNotEmpty) _emit(line);
      }
    } catch (_) {
      // A transient read error: drop this tick and try again next time.
    }
  }

  void _emit(String line) {
    final Object? frame;
    try {
      frame = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (frame is! Map || frame['type'] != 'assistant' || frame['isSidechain'] == true) return;
    final message = frame['message'];
    final content = message is Map ? message['content'] : null;
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map) continue;
      switch (block['type']) {
        case 'thinking' when block['thinking'] is String:
          onThought('thinking', block['thinking'] as String);
        case 'text' when block['text'] is String:
          onThought('text', block['text'] as String);
        case 'tool_use' when block['name'] is String:
          onThought('tool', block['name'] as String);
      }
    }
  }

  /// The current session's transcript file, or null if it cannot be located.
  String? _findTranscript() {
    final id = _env['CLAUDE_CODE_SESSION_ID']?.trim();
    if (id == null || id.isEmpty) return null;
    final config = _env['CLAUDE_CONFIG_DIR']?.trim();
    final home = _env['USERPROFILE']?.trim().isNotEmpty == true ? _env['USERPROFILE']!.trim() : _env['HOME']?.trim();
    final claude = config != null && config.isNotEmpty ? config : (home == null ? null : p.join(home, '.claude'));
    if (claude == null) return null;
    final projects = Directory(p.join(claude, 'projects'));
    if (!projects.existsSync()) return null;
    final name = '$id.jsonl';
    for (final dir in projects.listSync().whereType<Directory>()) {
      final file = File(p.join(dir.path, name));
      if (file.existsSync()) return file.path;
    }
    return null;
  }
}
