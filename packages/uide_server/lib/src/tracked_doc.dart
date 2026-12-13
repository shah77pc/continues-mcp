/// A local copy of a file an agent follows, kept current from hub events, and
/// the span other agents changed in it since the agent last looked.
///
/// The MCP bridge keeps one [TrackedDoc] per file an agent has read or written.
/// Hub `edit` and `reset` events update the copy with no round trip, so a
/// result can tell the agent what others changed without a fresh read. The
/// logic matches the `continues` server's `Doc`; it lives here so both the
/// bridge and that server can share it.
library;

import 'dart:math';

class TrackedDoc {
  TrackedDoc(this.path, this.text, this.version);

  final String path;
  String text;
  int version;

  /// The span of [text] other agents changed since the last [takeReport], as
  /// UTF-16 offsets, or null when they changed nothing.
  int? _from, _to;
  final _by = <String>{};

  bool get changedByOthers => _from != null;

  /// Applies an `edit` event: [start]..[end] of the text at version [pv]
  /// became [insert]. [other] names the agent when it was not this one.
  /// Returns false when the event does not follow [version]; the copy then
  /// needs a fresh read.
  bool applyEdit(int start, int end, String insert, {required int pv, required int v, String? other}) {
    if (pv != version || start < 0 || start > end || end > text.length) return false;
    text = text.replaceRange(start, end, insert);
    version = v;
    final delta = insert.length - (end - start);
    var from = _from, to = _to;
    if (from != null && to != null) {
      if (end <= from) {
        from += delta;
        to += delta;
      } else if (start < to) {
        from = min(from, start);
        to = max(to + delta, start + insert.length);
      }
    }
    if (other != null) {
      from = min(from ?? start, start);
      to = max(to ?? start + insert.length, start + insert.length);
      _by.add(other);
    }
    _from = from == null ? null : from.clamp(0, text.length);
    _to = to == null ? null : to.clamp(_from!, text.length);
    return true;
  }

  /// Replaces the whole text, from a `reset` event or a fresh read. A change
  /// span no longer maps onto the new text, so it grows to the whole file.
  void replace(String newText, int v, {String? other}) {
    text = newText;
    version = v;
    if (other != null) _by.add(other);
    if (other != null || _from != null) {
      _from = 0;
      _to = text.length;
    }
  }

  /// What other agents changed since the last call, with the changed lines
  /// numbered, or null when nothing changed. Forgets the change.
  String? takeReport({int maxLines = 40}) {
    final from = _from, to = _to;
    if (from == null || to == null) return null;
    final who = _by.isEmpty ? 'someone' : _by.join(', ');
    _from = _to = null;
    _by.clear();
    final first = lineAt(text, from);
    if (to == from) return '$path v$version: $who removed text at line $first';
    final last = lineAt(text, to - 1);
    final range = first == last ? 'line $first' : 'lines $first-$last';
    return '$path v$version: $who changed $range:\n${numbered(text, first, min(last, first + maxLines - 1))}'
        '${last - first >= maxLines ? '\n[${last - first + 1 - maxLines} more lines; read the file for all of them]' : ''}';
  }
}

/// The 1-based line holding UTF-16 offset [offset] of [text].
int lineAt(String text, int offset) {
  var line = 1;
  for (var i = 0; i < offset && i < text.length; i++) {
    if (text.codeUnitAt(i) == 0x0A) line++;
  }
  return line;
}

/// Lines [first]..[last] of [text] (1-based, inclusive) as `<n><tab><line>`.
String numbered(String text, [int first = 1, int? last]) {
  final lines = text.split('\n');
  if (lines.length > 1 && lines.last.isEmpty) lines.removeLast();
  final end = min(last ?? lines.length, lines.length);
  return [for (var n = first; n <= end; n++) '$n\t${lines[n - 1]}'].join('\n');
}
