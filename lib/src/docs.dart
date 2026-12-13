/// Local copies of the files an agent follows, kept current from hub events,
/// what other agents changed in them since the agent last looked, and how
/// an agent's edits match such a copy.
library;

import 'dart:math';
import 'dart:typed_data';

class Doc {
  Doc(this.path, this.text, this.version);

  final String path;
  String text;
  int version;

  /// Whether an event did not follow [version]: [text] is behind the hub
  /// until the next [replace].
  bool stale = false;

  /// The span of [text] other agents changed since the last [takeReport],
  /// as UTF-16 offsets, or null when they changed nothing.
  int? _from, _to;
  final _by = <String>{};

  bool get changedByOthers => _from != null;

  /// Applies an `edit` event: [start]..[end] of the text at version [pv]
  /// became [insert]. [other] names the agent when it was not this one.
  /// Returns false when the event does not follow [version]; the copy then
  /// needs a fresh read. Only the event that leaves the copy behind returns
  /// false: later ones until the next [replace] wait for that read, and an
  /// event the copy already holds is skipped.
  bool applyEdit(int start, int end, String insert, {required int pv, required int v, String? other}) {
    if (pv < version && v <= version) return true;
    if (stale) {
      if (other != null) _by.add(other);
      return true;
    }
    if (pv != version || start < 0 || start > end || end > text.length) {
      stale = true;
      return false;
    }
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
    stale = false;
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
    var first = lineAt(text, from);
    if (to == from) {
      // Removed at the very end, after the last line break: that is the last line.
      if (from == text.length && from > 0 && text.codeUnitAt(from - 1) == 0x0A) first--;
      return '$path v$version: $who removed text at line $first';
    }
    var last = first;
    for (var i = from; i < to - 1; i++) {
      if (text.codeUnitAt(i) == 0x0A) last++;
    }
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

/// Lines [first]..[last] of [text] (1-based, inclusive) as `<n><tab><line>`,
/// without the `\r` of a `\r\n` line break: an agent copies what it sees.
String numbered(String text, [int first = 1, int? last]) {
  final out = StringBuffer();
  var any = false;
  for (var n = 1, start = 0; last == null || n <= last; n++) {
    final nl = text.indexOf('\n', start);
    // After a final line break there is no further line.
    if (nl < 0 && start == text.length && n > 1) break;
    if (n >= first) {
      var end = nl < 0 ? text.length : nl;
      if (end > start && text.codeUnitAt(end - 1) == 0x0D) end--;
      if (any) out.write('\n');
      out
        ..write(n)
        ..write('\t')
        ..write(text.substring(start, end));
      any = true;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return out.toString();
}

/// Whether most of [text]'s line breaks are `\r\n`.
bool usesCrlf(String text) {
  var crlf = 0, lf = 0;
  for (var nl = text.indexOf('\n'); nl >= 0; nl = text.indexOf('\n', nl + 1)) {
    if (nl > 0 && text.codeUnitAt(nl - 1) == 0x0D) {
      crlf++;
    } else {
      lf++;
    }
  }
  return crlf > lf;
}

/// [text] with every line break `\r\n` when [crlf]; a `\r\n` already there
/// is not doubled. Unchanged otherwise.
String withEol(String text, {required bool crlf}) => crlf ? text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n') : text;

/// An edit that does not fit the file. [code] is `no_match`, `ambiguous` or
/// `bad_input`; [message] starts with it and says how to fix the edit.
class EditMismatch implements Exception {
  EditMismatch(this.code, String message) : message = '$code: $message';

  final String code;
  final String message;

  @override
  String toString() => message;
}

/// [edits] (`{old, new, all?}`, each in the text the previous one left) as
/// edits whose old occurs in [doc]'s text exactly as the hub will match it.
/// In a CRLF file `\n` in old and new becomes `\r\n`. An old that matches
/// nowhere exactly but at one place once trailing whitespace and line
/// endings are ignored becomes that place's text, with whole lines around
/// it if its text alone occurs more than once. Throws [EditMismatch] naming
/// the edit: with the closest lines when an old matches nowhere, and the
/// line of each match when it matches more than once without `all`.
List<Map<String, Object?>> exactEdits(Doc doc, List<Map<String, Object?>> edits) {
  final crlf = usesCrlf(doc.text);
  var text = doc.text;
  final exact = <Map<String, Object?>>[];
  for (var i = 0; i < edits.length; i++) {
    final which = 'edit ${i + 1} of ${edits.length}';
    final old = edits[i]['old'], replacement = edits[i]['new'], all = edits[i]['all'] == true;
    if (old is! String || replacement is! String) throw EditMismatch('bad_input', '$which needs old and new strings');
    if (old.isEmpty) throw EditMismatch('bad_input', '$which has an empty old');
    final o = withEol(old, crlf: crlf), n = withEol(replacement, crlf: crlf);
    final hits = _occurrences(text, o, limit: all ? 1 : _maxHits);
    if (hits.length == 1 || (all && hits.isNotEmpty)) {
      exact.add({'old': o, 'new': n, if (all) 'all': true});
      text = text.replaceAll(o, n);
      continue;
    }
    if (hits.isNotEmpty) {
      final times = hits.length < _maxHits ? '${hits.length} times' : '$_maxHits or more times';
      throw EditMismatch('ambiguous', '$which: old occurs $times in ${doc.path}, ${_where(text, hits)}; '
          'add lines around it to make it unique, or set all: true');
    }
    final loose = _looseMatches(text, old);
    if (all && loose.length > 1) {
      // Each place as its own edit, from the last so the earlier ones keep their offsets.
      final apart = <(int, int)>[];
      for (final m in loose) {
        if (apart.isEmpty || m.$1 >= apart.last.$2) apart.add(m);
      }
      for (final (start, end) in apart.reversed) {
        exact.add(_looseEdit(text, start, end, n));
        text = text.replaceRange(start, end, n);
      }
      continue;
    }
    if (loose.length > 1) {
      throw EditMismatch('ambiguous', '$which: old is not in ${doc.path} as given, and matches ${loose.length} places '
          'once trailing whitespace is ignored, ${_where(text, [for (final (at, _) in loose) at])}; '
          'add lines around it to make it unique');
    }
    if (loose.isEmpty) throw EditMismatch('no_match', '$which: old is not in ${doc.path}${_closest(text, old)}');
    final (start, end) = loose.single;
    exact.add(_looseEdit(text, start, end, n));
    text = text.replaceRange(start, end, n);
  }
  return exact;
}

/// The most occurrences an ambiguous message counts.
const _maxHits = 1000;

/// An exact edit putting [n] in place of [start]..[end] of [text]. The
/// matched text can occur elsewhere with other trailing whitespace; whole
/// lines around it make it unique.
Map<String, Object?> _looseEdit(String text, int start, int end, String n) {
  var (from, to) = (start, end);
  while (_occurrences(text, text.substring(from, to), limit: 2).length > 1) {
    (from, to) = (_lineBefore(text, from), _lineAfter(text, to));
  }
  return {'old': text.substring(from, to), 'new': '${text.substring(from, start)}$n${text.substring(end, to)}'};
}

/// Where [pattern] starts in [text], overlapping ones included, up to [limit].
List<int> _occurrences(String text, String pattern, {int limit = _maxHits}) {
  final at = <int>[];
  var i = text.indexOf(pattern);
  while (i >= 0 && at.length < limit) {
    at.add(i);
    i = i < text.length ? text.indexOf(pattern, i + 1) : -1;
  }
  return at;
}

/// The lines [offsets] of [text] are on, as `at lines 4, 19, 33`.
String _where(String text, List<int> offsets) {
  // One pass: the offsets come in order.
  final lines = <int>{};
  var line = 1, i = 0;
  for (final o in offsets.take(20)) {
    for (; i < o && i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) line++;
    }
    lines.add(line);
  }
  if (lines.length == 1) return 'all on line ${lines.single}';
  return 'at lines ${lines.join(', ')}${offsets.length > 20 ? ', ...' : ''}';
}

/// The start of the line holding offset [from] of [text], or of the line
/// before when [from] already starts one.
int _lineBefore(String text, int from) {
  if (from == 0) return 0;
  final before = text.codeUnitAt(from - 1) == 0x0A ? from - 2 : from - 1;
  return before < 0 ? 0 : text.lastIndexOf('\n', before) + 1;
}

/// The end of the line holding offset [to] of [text], past its line break,
/// or of the line after when [to] already ends one.
int _lineAfter(String text, int to) {
  final nl = to < text.length ? text.indexOf('\n', to) : -1;
  return nl < 0 ? text.length : nl + 1;
}

/// Each line of [text] as the (start, end) offsets of its content, without
/// its `\n` or `\r\n`; after a final line break, an empty last line.
List<(int, int)> _lines(String text) {
  final lines = <(int, int)>[];
  var start = 0;
  for (var nl = text.indexOf('\n'); nl >= 0; nl = text.indexOf('\n', start)) {
    lines.add((start, nl > start && text.codeUnitAt(nl - 1) == 0x0D ? nl - 1 : nl));
    start = nl + 1;
  }
  lines.add((start, text.length));
  return lines;
}

/// Whether line [want] of an old fits line [have] of a file once trailing
/// whitespace is ignored. [atStart]: old goes on before it, so it must start
/// the line; [atEnd]: old goes on after it, so it must end the line.
bool _fits(String want, String have, {required bool atStart, required bool atEnd}) => switch ((atStart, atEnd)) {
  (true, true) => have.trimRight() == want.trimRight(),
  (true, false) => have.startsWith(want) || have.trimRight() == want.trimRight(),
  (false, true) => have.trimRight().endsWith(want.trimRight()),
  (false, false) => have.contains(want) || (want.trimRight().isNotEmpty && have.trimRight().endsWith(want.trimRight())),
};

/// The (start, end) offsets of each place [old] matches [text] once trailing
/// whitespace and line endings are ignored. Indentation and all else must
/// be exact. An old within one line matches only when its own trailing
/// whitespace stands for the end of a line.
List<(int, int)> _looseMatches(String text, String old) {
  final want = old.replaceAll('\r\n', '\n').split('\n');
  final lines = _lines(text);
  final first = want.first.trimRight(), last = want.last;
  final found = <(int, int)>[];
  if (want.length == 1) {
    if (first.isEmpty || first.length == want.first.length) return found;
    for (final (s, e) in lines) {
      final have = text.substring(s, e).trimRight();
      if (have.endsWith(first)) found.add((s + have.length - first.length, e));
    }
    return found;
  }
  for (var i = 0; i + want.length <= lines.length; i++) {
    final (s, e) = lines[i];
    final head = text.substring(s, e).trimRight();
    if (!head.endsWith(first)) continue;
    var j = 1;
    while (j < want.length - 1 && _fits(want[j], text.substring(lines[i + j].$1, lines[i + j].$2), atStart: true, atEnd: true)) {
      j++;
    }
    if (j < want.length - 1) continue;
    final (ls, le) = lines[i + j];
    final tail = text.substring(ls, le);
    final end = tail.startsWith(last) ? ls + last.length : (tail.trimRight() == last.trimRight() ? le : -1);
    if (end >= 0) found.add((s + head.length - first.length, end));
  }
  return found;
}

/// The end of a no_match message: the run of [text]'s lines most like
/// [old]'s once both are trimmed, numbered and clipped to [clip] lines,
/// with the first line there that old does not fit.
String _closest(String text, String old, {int clip = 8}) {
  if (text.isEmpty) return '; the file is empty';
  final want = old.replaceAll('\r\n', '\n').split('\n');
  final k = want.length > 1 && want.last.isEmpty ? want.length - 1 : want.length;
  final spans = _lines(text);
  if (spans.length > 1 && spans.last.$1 == text.length) spans.removeLast();
  final have = [for (final (s, e) in spans) text.substring(s, e)];
  final trimmed = [for (final h in have) h.trim()];
  final wanted = [for (var j = 0; j < min(k, 40); j++) want[j].trim()], wantedGrams = [for (final w in wanted) _bigrams(w)];
  // The score of the run from line i is the sum over j of how alike wanted
  // line j is to line i + j. Each file line adds to the runs it can be in,
  // and only for the wanted lines it shares a character pair with or equals.
  final rows = <int, List<int>>{}, same = <String, List<int>>{};
  for (var j = 0; j < wanted.length; j++) {
    for (final g in wantedGrams[j]) {
      (rows[g] ??= []).add(j);
    }
    (same[wanted[j]] ??= []).add(j);
  }
  final scores = Float64List(max(0, have.length - k) + 1);
  final shared = Int32List(wanted.length), touched = <int>[];
  for (var l = 0; l < have.length; l++) {
    final t = trimmed[l], grams = _bigrams(t);
    for (final g in grams) {
      for (final j in rows[g] ?? const <int>[]) {
        if (shared[j]++ == 0) touched.add(j);
      }
    }
    for (final j in touched) {
      final i = l - j;
      if (i >= 0 && i < scores.length) {
        scores[i] += wanted[j] == t ? 1 : 2 * shared[j] / (wantedGrams[j].length + grams.length);
      }
      shared[j] = 0;
    }
    touched.clear();
    // Equal lines without a shared pair: empty or one character.
    if (grams.isEmpty) {
      for (final j in same[t] ?? const <int>[]) {
        final i = l - j;
        if (i >= 0 && i < scores.length) scores[i] += 1;
      }
    }
  }
  var best = -1;
  var bestScore = 0.0;
  for (var i = 0; i < scores.length; i++) {
    if (scores[i] > bestScore) (best, bestScore) = (i, scores[i]);
  }
  if (best < 0) return ', and no line there is like it; read the file';
  final end = min(best + k, have.length);
  int? differs;
  for (var j = 0; j < want.length && best + j < have.length && differs == null; j++) {
    if (!_fits(want[j], have[best + j], atStart: j > 0, atEnd: j < want.length - 1)) differs = best + j;
  }
  final from = end - best <= clip || differs == null ? best : (differs - 2).clamp(best, end - clip);
  final to = min(end, from + clip);
  final how = differs == null
      ? ''
      : '; line ${differs + 1} differs${want[differs - best].trim() == trimmed[differs] ? ' only in indentation' : ''}';
  return '. Closest is ${best + 1 == end ? 'line $end' : 'lines ${best + 1}-$end'}$how:\n${numbered(text, from + 1, to)}'
      '${to < end ? '\n[${end - to} more lines]' : ''}';
}


Set<int> _bigrams(String s) => {for (var i = 0; i + 1 < s.length; i++) s.codeUnitAt(i) << 16 | s.codeUnitAt(i + 1)};
