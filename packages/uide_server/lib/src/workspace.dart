import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// A failure reported to the client as `{"ok": false, "code": ..., "error": ...}`.
class IdeError implements Exception {
  IdeError(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

/// Who caused a change; copied into every event as `cid` and `by`.
typedef Actor = ({int cid, String name});

/// Receives document events for the docs it watches.
abstract interface class Watcher {
  void send(String frame);

  /// Called when [doc] leaves the cache (deleted or moved).
  void forget(Doc doc);
}

/// Files above this size are refused instead of loaded into memory.
const maxFileBytes = 64 * 1024 * 1024;

/// A stream that sends nothing for this long is aborted and its lock released.
const streamIdleTimeout = Duration(minutes: 2);

/// Unwatched, idle docs are dropped from the cache after this long.
const docIdleTimeout = Duration(minutes: 1);

/// How long a claim lasts unless its holder asks otherwise or keeps editing.
const defaultClaimTtl = Duration(seconds: 60);

/// The longest a claim may ask to last.
const maxClaimTtl = Duration(minutes: 10);

/// How long a committed edit or an ended stream shows in `editors`.
const recentEditTtl = Duration(seconds: 30);

/// At most one `editors` event per doc in this window.
const editorsThrottle = Duration(milliseconds: 200);

/// Longest claim note, in UTF-16 code units; longer notes are cut.
const maxClaimNote = 200;

/// Directories whose churn is not reported as tree changes.
const _noisyDirs = {'.git', '.dart_tool', 'node_modules', 'build'};

/// The hub's own folder at the root (`hub.json`): hidden from listings and
/// tree events, and never changed through the hub.
const _hubDir = '.uide';

final _caseInsensitive = Platform.isWindows || Platform.isMacOS;
final _reservedWindowsName = RegExp(
  r'^(con|prn|aux|nul|com\d|lpt\d)(\..*)?$',
  caseSensitive: false,
);

/// One file's live contents. All mutations go through [Workspace] so every
/// change gets a version and reaches the watchers.
class Doc {
  Doc._(this.key, this.path, this.file, String text, {required this.exists})
    : _text = text,
      persisted = exists ? text : null;

  final String key;

  /// Workspace-relative path with '/' separators.
  final String path;
  final File file;
  bool exists;

  /// Last content known to be on disk; tells our own writes from external ones.
  String? persisted;
  int version = 0;

  /// Open streams: one exclusive `overwrite`, or any number of `append` and
  /// `insert` region streams.
  final streams = <StreamSession>[];
  final watchers = <Watcher>{};
  DateTime lastUsed = DateTime.now();

  final _claims = <_Claim>[];

  /// The latest committed edit or ended stream of each client, by cid.
  final _recent = <int, _Recent>{};

  Timer? _editorsTimer;
  DateTime? _editorsSentAt;
  String _editorsSent = '[]';
  Timer? _expiryTimer;
  DateTime? _expiryAt;

  String _text;
  // Streamed output not yet folded into _text, to be inserted at _pendingAt.
  // Keeps each chunk O(chunk) instead of copying the whole file. Chunks from
  // another insertion point fold it first.
  final _pending = StringBuffer();
  int _pendingAt = 0;

  String get text {
    _fold();
    return _text;
  }

  set text(String value) {
    _pending.clear();
    _text = value;
  }

  int get length => _text.length + _pending.length;

  /// On disk, or being created by an open stream: readable, watchable and
  /// listed, though disk only gets the text when a stream ends.
  bool get visible => exists || streams.isNotEmpty;

  StreamSession? get _exclusive {
    final s = streams.firstOrNull;
    return s != null && s.exclusive ? s : null;
  }

  void _fold() {
    if (_pending.isEmpty) return;
    _text = _text.replaceRange(_pendingAt, _pendingAt, _pending.toString());
    _pending.clear();
  }

  void _insertStreamed(int at, String chunk) {
    if (_pending.isNotEmpty && at != _pendingAt + _pending.length) _fold();
    if (_pending.isEmpty) _pendingAt = at;
    _pending.write(chunk);
  }

  /// What may reach disk: the text without the output of streams still open.
  String _diskText() {
    final open = streams.firstOrNull;
    if (open == null) return text;
    if (open.exclusive) return open._original!;
    final cut = [
      for (final s in streams)
        if (s.cursor > s.start) s._region,
    ]..sort((a, b) => a.start.compareTo(b.start));
    final all = text;
    if (cut.isEmpty) return all;
    final out = StringBuffer();
    var pos = 0;
    for (final r in cut) {
      if (r.start > pos) out.write(all.substring(pos, r.start));
      pos = max(pos, r.end);
    }
    out.write(all.substring(pos));
    return out.toString();
  }

  Future<void>? _flushing;
  bool _dirty = false;

  /// Completes once the current text, or a newer one, is on disk.
  /// Bursts of edits coalesce into one write.
  Future<void> flush() {
    _dirty = true;
    return _flushing ??= _drain();
  }

  Future<void> _drain() async {
    try {
      while (_dirty) {
        _dirty = false;
        final snapshot = _diskText();
        if (persisted == null) await file.parent.create(recursive: true);
        await file.writeAsString(snapshot, flush: true);
        persisted = snapshot;
      }
    } finally {
      _flushing = null;
    }
  }

  void _send(Map<String, Object?> event) {
    if (watchers.isEmpty) return;
    final frame = jsonEncode(event);
    for (final w in watchers) {
      w.send(frame);
    }
  }

  void _cancelTimers() {
    _editorsTimer?.cancel();
    _editorsTimer = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _expiryAt = null;
  }
}

/// An open stream into a [Doc]. An `overwrite` stream holds the doc's write
/// lock until it ends. An `append` or `insert` stream owns only its region,
/// the text it has inserted so far: [start, cursor).
class StreamSession {
  StreamSession._(this.id, this.doc, this.by, this.mode, int at, this._original, this._originalExisted)
    : _region = _Span(at, at, sticky: false);

  final String id;
  final Doc doc;
  final Actor by;
  final String mode;
  final _Span _region;

  /// The text an overwrite replaced, restored on abort. Null for regions.
  final String? _original;
  final bool _originalExisted;
  DateTime lastActivity = DateTime.now();
  bool _open = true;

  /// Whether the region ends with a newline, so the next chunk starts a line.
  bool _endsLine = false;

  int get start => _region.start;
  int get cursor => _region.end;
  bool get open => _open;
  bool get exclusive => mode == 'overwrite';
}

/// A range of a doc's text that follows every change to it: text replaced
/// before it moves it, text inserted at its end stays outside it.
class _Span {
  _Span(this.start, this.end, {required this.sticky});

  int start;
  int end;

  /// Whether text inserted exactly at [start] joins the span. True for
  /// claims and recent edits, where only the holder can insert; false for
  /// stream regions, so another stream's text at the boundary stays out.
  final bool sticky;

  /// Follows [a, b) being replaced by [n] code units. A replacement that
  /// overlaps the span joins it.
  void move(int a, int b, int n) {
    start = _moveStart(start, a, b, n);
    end = max(start, _moveEnd(end, a, b, n));
  }

  int _moveStart(int x, int a, int b, int n) {
    if (x < a) return x;
    if (x > b) return x + n - (b - a);
    if (a == b) return sticky ? x : x + n;
    return x == b ? a + n : a;
  }

  static int _moveEnd(int x, int a, int b, int n) {
    if (x < a) return x;
    if (x > b) return x + n - (b - a);
    return x == a ? x : a + n;
  }

  _Span copy() => _Span(start, end, sticky: sticky);
}

/// Advisory lines held by one client: from the start of its first line to
/// the end of its last, newline included.
class _Claim extends _Span {
  _Claim(this.id, this.by, super.start, super.end, {required this.tail, required this.note, required this.ttl, required this.until})
    : super(sticky: true);

  final String id;
  final Actor by;

  /// The last claimed line has no newline, so text inserted at [end] joins it.
  final bool tail;
  final String? note;
  final Duration ttl;
  DateTime until;

  bool live(DateTime now) => until.isAfter(now);
}

/// Where a client last committed an edit or ended a stream.
class _Recent extends _Span {
  _Recent(this.by, super.start, super.end, this.until) : super(sticky: true);

  final Actor by;
  final DateTime until;
}

/// Whether replacing [a, b) changes a claimed line: text inside the claim,
/// or an insertion at its start, or at its end when its last line is open.
bool _claimHit(int start, int end, bool tail, int a, int b) =>
    a == b ? start <= a && (a < end || (tail && a == end)) : a < end && b > start;

/// Whether replacing [a, b) overlaps or touches a stream region [start, cursor].
bool _regionHit(int start, int cursor, int a, int b) => a <= cursor && b >= start;

/// 1-based line of each of [offsets] in [text], in one pass.
Map<int, int> _linesAt(String text, Iterable<int> offsets) {
  final sorted = offsets.toSet().toList()..sort();
  final lines = <int, int>{};
  var line = 1;
  var next = text.indexOf('\n');
  for (final x in sorted) {
    while (next >= 0 && next < x) {
      line++;
      next = text.indexOf('\n', next + 1);
    }
    lines[x] = line;
  }
  return lines;
}

/// The last offset whose line a span covers: its last character, or its
/// position when empty.
int _lastOf(_Span s) => s.end > s.start ? s.end - 1 : s.start;

/// Lines in [text]; a final newline does not start another.
int _lineCount(String text) {
  if (text.isEmpty) return 0;
  var n = 0;
  for (var i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) {
    n++;
  }
  return text.endsWith('\n') ? n : n + 1;
}

/// Offset where 1-based [line] starts. `lineCount + 1` is the end of the
/// text; null past that.
int? _lineStart(String text, int line) {
  if (line < 1) return null;
  var at = 0;
  for (var k = 1; k < line; k++) {
    final nl = text.indexOf('\n', at);
    if (nl < 0) return k == line - 1 && at < text.length ? text.length : null;
    at = nl + 1;
  }
  return at;
}

/// The files under [root]: path confinement, the live document cache, and
/// every read and mutation agents and UIs perform.
class Workspace {
  Workspace._(this.root, this._broadcast, this._editorsTo) {
    _sweeper = Timer.periodic(const Duration(seconds: 15), (_) => _sweep());
  }

  /// [editors] delivers each doc's `editors` event; by default to its watchers.
  static Future<Workspace> open(
    String root,
    void Function(Map<String, Object?> event) broadcast, {
    void Function(Doc doc, String frame)? editors,
  }) async {
    final dir = Directory(root);
    if (!await dir.exists()) throw ArgumentError('workspace root does not exist: $root');
    return Workspace._(await dir.resolveSymbolicLinks(), broadcast, editors ?? _toWatchers);
  }

  static void _toWatchers(Doc doc, String frame) {
    for (final w in doc.watchers) {
      w.send(frame);
    }
  }

  /// Canonical absolute root.
  final String root;
  final void Function(Map<String, Object?> event) _broadcast;
  final void Function(Doc doc, String frame) _editorsTo;
  final _docs = <String, Future<Doc>>{};
  final _loaded = <String, Doc>{};
  late final Timer _sweeper;
  StreamSubscription<FileSystemEvent>? _fsWatch;
  final _fsPending = <String>{};
  Timer? _fsTimer;
  int _clock = 0;
  int _streamIds = 0;
  int _claimIds = 0;
  bool _closed = false;

  void close() {
    _closed = true;
    _sweeper.cancel();
    _fsTimer?.cancel();
    _fsWatch?.cancel();
    for (final d in _loaded.values) {
      d._cancelTimers();
    }
  }

  String _keyOf(String rel) => _caseInsensitive ? rel.toLowerCase() : rel;

  bool _inHubDir(String rel) {
    final key = _keyOf(rel);
    return key == _hubDir || key.startsWith('$_hubDir/');
  }

  void _checkMutable(String rel) {
    if (_inHubDir(rel)) throw IdeError('bad_path', '"$rel" is in $_hubDir/, which belongs to the hub');
  }

  /// Maps a client path to an absolute path inside [root], or throws.
  ///
  /// Rejects absolute paths, `..` escapes, drive and stream syntax, and
  /// symlinks leading outside the workspace. With [followLast] false the
  /// final segment is left unresolved, so a symlink itself can be moved or
  /// deleted instead of its target.
  Future<({String abs, String rel})> resolve(String input, {bool followLast = true}) async {
    final norm = p.posix.normalize(input.replaceAll('\\', '/'));
    if (input.contains('\x00') ||
        input.contains(':') ||
        p.posix.isAbsolute(norm) ||
        norm == '..' ||
        norm.startsWith('../')) {
      throw IdeError('bad_path', 'path must be relative to the workspace: "$input"');
    }
    final segments = norm == '.' ? const <String>[] : norm.split('/');
    if (Platform.isWindows &&
        segments.any((s) => _reservedWindowsName.hasMatch(s) || s.endsWith('.') || s.endsWith(' '))) {
      throw IdeError('bad_path', 'not a valid Windows file name: "$input"');
    }
    final followed = followLast || segments.isEmpty ? segments.length : segments.length - 1;
    var real = root;
    var existing = followed;
    for (; existing > 0; existing--) {
      final candidate = p.joinAll([root, ...segments.take(existing)]);
      if (await FileSystemEntity.type(candidate, followLinks: false) != FileSystemEntityType.notFound) {
        try {
          real = await File(candidate).resolveSymbolicLinks();
        } on FileSystemException {
          throw IdeError('bad_path', 'broken symlink: "$input"');
        }
        break;
      }
    }
    final abs = p.joinAll([real, ...segments.skip(existing)]);
    final atRoot = p.equals(abs, root);
    if (!atRoot && !p.isWithin(root, abs)) {
      throw IdeError('bad_path', 'path escapes the workspace: "$input"');
    }
    return (abs: abs, rel: atRoot ? '' : _relOf(abs));
  }

  String _relOf(String abs) => p.split(p.relative(abs, from: root)).join('/');

  /// The live doc for [input], loading it from disk on first use. A missing
  /// file yields a doc with `exists == false`.
  Future<Doc> doc(String input) async {
    final r = await resolve(input);
    final key = _keyOf(r.rel);
    final pending = _docs[key] ??= _load(key, r.rel, r.abs);
    try {
      final doc = await pending;
      doc.lastUsed = DateTime.now();
      return doc;
    } catch (_) {
      if (identical(_docs[key], pending)) _docs.remove(key);
      rethrow;
    }
  }

  Future<Doc> _load(String key, String rel, String abs) async {
    if (rel.isEmpty) throw IdeError('is_dir', 'the workspace root is a directory');
    final file = File(abs);
    final Doc doc;
    switch (await FileSystemEntity.type(abs)) {
      case FileSystemEntityType.notFound:
        doc = Doc._(key, rel, file, '', exists: false);
      case FileSystemEntityType.directory:
        throw IdeError('is_dir', '"$rel" is a directory');
      default:
        if (await file.length() > maxFileBytes) {
          throw IdeError('too_large', '"$rel" is over ${maxFileBytes ~/ (1024 * 1024)} MB');
        }
        final String text;
        try {
          text = utf8.decode(await file.readAsBytes());
        } on FormatException {
          throw IdeError('binary', '"$rel" is not UTF-8 text');
        }
        doc = Doc._(key, rel, file, text, exists: true);
    }
    doc.version = ++_clock;
    _loaded[key] = doc;
    return doc;
  }

  void _drop(Doc doc, {String? movedTo}) {
    _docs.remove(doc.key);
    _loaded.remove(doc.key);
    doc._cancelTimers();
    doc._send({'ev': 'gone', 'path': doc.path, 'to': ?movedTo});
    for (final w in doc.watchers) {
      w.forget(doc);
    }
    doc.watchers.clear();
  }

  /// Bumps [doc] to a fresh version and returns the previous one.
  int _bump(Doc doc) {
    final pv = doc.version;
    doc.version = ++_clock;
    return pv;
  }

  /// Moves every stream region, claim and recent edit in [doc] for [a, b)
  /// being replaced by [n] code units; [inserting] is the stream whose own
  /// chunk this is, and grows by it. Every change to a doc's text goes
  /// through here, so no span drifts.
  void _shift(Doc doc, int a, int b, int n, {StreamSession? inserting}) {
    // Index loops: a chunk allocates nothing here.
    final streams = doc.streams;
    for (var i = 0; i < streams.length; i++) {
      final s = streams[i];
      if (identical(s, inserting)) {
        s._region.end += n;
      } else {
        s._region.move(a, b, n);
      }
    }
    final claims = doc._claims;
    for (var i = 0; i < claims.length; i++) {
      claims[i].move(a, b, n);
    }
    if (doc._recent.isNotEmpty) {
      for (final r in doc._recent.values) {
        r.move(a, b, n);
      }
    }
  }

  /// Replaces [doc]'s whole text. Spans move through the changed middle
  /// only, so a rewrite that keeps most lines keeps the claims on them.
  void _replaceAll(Doc doc, String text) {
    if (doc.streams.isNotEmpty || doc._claims.isNotEmpty || doc._recent.isNotEmpty) {
      final old = doc.text;
      final common = min(old.length, text.length);
      var head = 0;
      while (head < common && old.codeUnitAt(head) == text.codeUnitAt(head)) {
        head++;
      }
      var tail = 0;
      while (tail < common - head && old.codeUnitAt(old.length - 1 - tail) == text.codeUnitAt(text.length - 1 - tail)) {
        tail++;
      }
      _shift(doc, head, old.length - tail, text.length - tail - head);
    }
    doc.text = text;
  }

  /// The first live claim on [doc] held by someone other than [by] for
  /// which [hit] holds.
  _Claim? _claimOf(Doc doc, Actor by, [bool Function(_Claim c)? hit]) {
    if (doc._claims.isEmpty) return null;
    final now = DateTime.now();
    for (final c in doc._claims) {
      if (c.by.cid != by.cid && c.live(now) && (hit == null || hit(c))) return c;
    }
    return null;
  }

  /// `locked` naming who holds [holder] (a [StreamSession] or a claim) and its lines.
  IdeError _locked(Doc doc, Object holder) {
    if (holder is StreamSession && holder.exclusive) {
      return IdeError('locked', '"${doc.path}" is being streamed by ${holder.by.name}');
    }
    final (by, span, verb) = holder is StreamSession
        ? (holder.by, holder._region, 'is streaming')
        : ((holder as _Claim).by, holder, 'claimed');
    final lines = _linesAt(doc.text, [span.start, _lastOf(span)]);
    return IdeError('locked', '"${doc.path}": ${by.name} $verb lines ${lines[span.start]}-${lines[_lastOf(span)]}');
  }

  /// Refuses everything while an overwrite stream holds [doc].
  void _checkExclusive(Doc doc) {
    final s = doc._exclusive;
    if (s != null) throw _locked(doc, s);
  }

  void _checkBase(Doc doc, int? base) {
    if (base != null && base != doc.version) {
      throw IdeError('conflict', '"${doc.path}" changed (now v${doc.version}, you had v$base); re-read and retry');
    }
  }

  /// Refuses [applied], a batch of replacements each in the text the
  /// previous one left, if any would touch another client's stream region
  /// or claimed lines. Checks copies, so nothing moves unless all pass.
  void _checkRanges(Doc doc, List<(int, int, String)> applied, Actor by) {
    final now = DateTime.now();
    final probes = <(Object, _Span)>[
      for (final s in doc.streams)
        if (s.by.cid != by.cid) (s, s._region.copy()),
      for (final c in doc._claims)
        if (c.by.cid != by.cid && c.live(now)) (c, c.copy()),
    ];
    if (probes.isEmpty) return;
    for (final (a, b, text) in applied) {
      for (final (holder, span) in probes) {
        final hit = holder is _Claim
            ? _claimHit(span.start, span.end, holder.tail, a, b)
            : _regionHit(span.start, span.end, a, b);
        if (hit) throw _locked(doc, holder);
      }
      for (final (_, span) in probes) {
        span.move(a, b, text.length);
      }
    }
  }

  /// Extends [cid]'s live claims on [doc]: the holder is still at work.
  void _renew(Doc doc, int cid, DateTime now) {
    if (doc._claims.isEmpty) return;
    for (final c in doc._claims) {
      if (c.by.cid == cid && c.live(now)) c.until = now.add(c.ttl);
    }
  }

  /// Records [start, end) as [by]'s latest edit of [doc].
  _Recent _record(Doc doc, Actor by, int start, int end) {
    final r = doc._recent[by.cid] = _Recent(by, start, end, DateTime.now().add(recentEditTtl));
    _expireLater(doc, r.until);
    return r;
  }

  Map<String, Object?> _edit(Doc doc, int pv, int start, int end, String text, Actor by) => {
    'ev': 'edit',
    'path': doc.path,
    'start': start,
    'end': end,
    'text': text,
    'v': doc.version,
    'pv': pv,
    'cid': by.cid,
    'by': by.name,
  };

  void _reset(Doc doc, int pv, Actor by) => doc._send({
    'ev': 'reset',
    'path': doc.path,
    'text': doc.text,
    'v': doc.version,
    'pv': pv,
    'cid': by.cid,
    'by': by.name,
  });

  Future<List<Map<String, Object?>>> list(String input) async {
    final r = await resolve(input);
    final dir = Directory(r.abs);
    final onDisk = await dir.exists();
    final entries = <({String name, bool dir})>[];
    final names = <String>{};
    if (onDisk) {
      await for (final e in dir.list(followLinks: false)) {
        final name = p.basename(e.path);
        if (name == '.git' || (r.rel.isEmpty && _inHubDir(name))) continue;
        final isDir = e is Directory || (e is Link && await FileSystemEntity.isDirectory(e.path));
        entries.add((name: name, dir: isDir));
        names.add(_keyOf(name));
      }
    }
    // Files a stream is creating show up before they reach disk, with any
    // folders they will create.
    final prefix = r.rel.isEmpty ? '' : '${r.rel}/';
    final under = _keyOf(prefix);
    for (final d in _loaded.values) {
      if (d.exists || d.streams.isEmpty || !d.key.startsWith(under)) continue;
      final rest = d.path.substring(prefix.length);
      final slash = rest.indexOf('/');
      final name = slash < 0 ? rest : rest.substring(0, slash);
      if (names.add(_keyOf(name))) entries.add((name: name, dir: slash >= 0));
    }
    if (!onDisk && entries.isEmpty) throw IdeError('not_found', 'no directory "$input"');
    entries.sort((a, b) {
      if (a.dir != b.dir) return a.dir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return [
      for (final e in entries) {'name': e.name, 'path': r.rel.isEmpty ? e.name : '${r.rel}/${e.name}', 'dir': e.dir},
    ];
  }

  /// Replaces the whole file. Refused while any stream is open on it or
  /// another client claims any of its lines.
  Future<Doc> write(String input, String text, {required Actor by, int? base}) async {
    final doc = await this.doc(input);
    _checkMutable(doc.path);
    final open = doc.streams.firstOrNull;
    if (open != null) throw _locked(doc, open);
    final claim = _claimOf(doc, by);
    if (claim != null) throw _locked(doc, claim);
    _checkBase(doc, base);
    final created = !doc.exists;
    final pv = _bump(doc);
    _replaceAll(doc, text);
    doc.exists = true;
    _reset(doc, pv, by);
    _renew(doc, by.cid, DateTime.now());
    await doc.flush();
    if (created) _treeChanged(doc.path);
    return doc;
  }

  /// Applies [edits] atomically: either all match or nothing changes.
  ///
  /// Each edit is `{"old": s, "new": s, "all"?: bool}` (exact text, must be
  /// unique unless `all`) or `{"start": i, "end"?: j, "text": s}` (UTF-16
  /// offsets into the text as left by the previous edit). Allowed while
  /// other clients stream, unless it touches their region or claimed lines.
  Future<Doc> edit(String input, List<Object?> edits, {required Actor by, int? base}) async {
    final doc = await this.doc(input);
    if (!doc.exists) throw IdeError('not_found', '"$input" does not exist');
    _checkMutable(doc.path);
    _checkExclusive(doc);
    _checkBase(doc, base);
    if (edits.isEmpty) throw IdeError('bad_request', '"edits" is empty');
    var text = doc.text;
    final applied = <(int, int, String)>[];
    for (final e in edits) {
      if (e is! Map<String, Object?>) throw IdeError('bad_request', 'each edit must be an object');
      final old = e['old'];
      if (old != null) {
        final replacement = e['new'];
        if (old is! String || old.isEmpty || replacement is! String) {
          throw IdeError('bad_request', 'search edits need a non-empty "old" and a "new" string');
        }
        final first = text.indexOf(old);
        if (first < 0) throw IdeError('no_match', 'text not found in "${doc.path}": ${_preview(old)}');
        if (e['all'] == true) {
          final out = StringBuffer();
          var from = 0;
          var shift = 0;
          for (var i = first; i >= 0; i = text.indexOf(old, from)) {
            out
              ..write(text.substring(from, i))
              ..write(replacement);
            applied.add((i + shift, i + shift + old.length, replacement));
            shift += replacement.length - old.length;
            from = i + old.length;
          }
          out.write(text.substring(from));
          text = out.toString();
        } else {
          if (text.indexOf(old, first + 1) >= 0) {
            throw IdeError('ambiguous', 'text occurs more than once in "${doc.path}"; add context or set "all": true');
          }
          text = text.replaceRange(first, first + old.length, replacement);
          applied.add((first, first + old.length, replacement));
        }
      } else {
        final start = e['start'];
        final end = e['end'] ?? start;
        final insert = e['text'] ?? '';
        if (start is! int || end is! int || insert is! String) {
          throw IdeError('bad_request', 'range edits need integer "start"/"end" and a "text" string');
        }
        if (start < 0 || end < start || end > text.length) {
          throw IdeError('bad_range', 'range $start..$end is outside 0..${text.length}');
        }
        text = text.replaceRange(start, end, insert);
        applied.add((start, end, insert));
      }
    }
    _checkRanges(doc, applied, by);
    _Recent? mark;
    for (final (start, end, insert) in applied) {
      final pv = _bump(doc);
      _shift(doc, start, end, insert.length);
      final stop = start + insert.length;
      if (mark == null) {
        mark = _record(doc, by, start, stop);
      } else {
        mark
          ..start = min(mark.start, start)
          ..end = max(mark.end, stop);
      }
      doc._send(_edit(doc, pv, start, end, insert, by));
    }
    doc.text = text;
    _renew(doc, by.cid, DateTime.now());
    _editorsChanged(doc);
    await doc.flush();
    return doc;
  }

  static String _preview(String s) {
    final line = s.split('\n').first;
    return jsonEncode(line.length > 60 ? '${line.substring(0, 60)}…' : line);
  }

  /// Opens a stream. `overwrite` starts empty and locks the whole file until
  /// it ends or aborts. `append` and `insert` (at offset [at], or at the
  /// start of 1-based [line]) are region streams: many can be open at once,
  /// next to other clients' edits.
  Future<StreamSession> beginStream(String input, {required String mode, int? at, int? line, required Actor by}) async {
    final doc = await this.doc(input);
    _checkMutable(doc.path);
    if (mode != 'overwrite' && mode != 'append' && mode != 'insert') {
      throw IdeError('bad_request', '"mode" must be overwrite, append or insert');
    }
    if (at != null && line != null) throw IdeError('bad_request', 'give "at" or "line", not both');
    _checkExclusive(doc);
    final StreamSession s;
    if (mode == 'overwrite') {
      final open = doc.streams.firstOrNull;
      if (open != null) throw _locked(doc, open);
      final claim = _claimOf(doc, by);
      if (claim != null) throw _locked(doc, claim);
      s = StreamSession._('s${++_streamIds}', doc, by, mode, 0, doc.text, doc.exists);
      final pv = _bump(doc);
      _replaceAll(doc, '');
      _reset(doc, pv, by);
    } else {
      final int point;
      if (mode == 'append') {
        point = doc.length;
      } else if (line != null) {
        final text = doc.text;
        point = _lineStart(text, line) ??
            (throw IdeError('bad_range', '"line" must be within 1..${_lineCount(text) + 1} in "${doc.path}"'));
      } else if (at != null && at >= 0 && at <= doc.length) {
        point = at;
      } else {
        throw IdeError('bad_range', 'insert needs "at" within 0..${doc.length} or a "line"');
      }
      for (final o in doc.streams) {
        // Inside another region its text would split; at either end it is fine.
        if (o.start < point && point < o.cursor) throw _locked(doc, o);
      }
      final claim = _claimOf(doc, by, (c) => _claimHit(c.start, c.end, c.tail, point, point));
      if (claim != null) throw _locked(doc, claim);
      s = StreamSession._('s${++_streamIds}', doc, by, mode, point, null, doc.exists);
    }
    doc.streams.add(s);
    // A new file shows in the tree while it is typed.
    if (!doc.exists && doc.streams.length == 1) _treeChanged(doc.path);
    _renew(doc, by.cid, DateTime.now());
    _streamEvent(s, 'begin');
    _editorsChanged(doc);
    return s;
  }

  /// Hot path: one chunk of streamed text. Synchronous, and O(chunk) plus
  /// the doc's open streams and claims.
  void chunk(StreamSession s, String text) {
    if (!s._open) throw IdeError('no_stream', 'stream ${s.id} is closed');
    final now = DateTime.now();
    s.lastActivity = now;
    if (text.isEmpty) return;
    final doc = s.doc;
    final at = s.cursor;
    final pv = _bump(doc);
    doc._insertStreamed(at, text);
    _shift(doc, at, at, text.length, inserting: s);
    if (doc.watchers.isNotEmpty) doc._send(_edit(doc, pv, at, at, text, s.by));
    _renew(doc, s.by.cid, now);
    // Editors change only when the region reaches a new line, or a newline
    // moves the lines of someone else's entry.
    final nl = text.indexOf('\n');
    if (s._endsLine || nl >= 0) {
      final grows = s._endsLine || nl < text.length - 1;
      if (grows || doc.streams.length > 1 || doc._claims.isNotEmpty || doc._recent.isNotEmpty) _editorsChanged(doc);
    }
    s._endsLine = text.codeUnitAt(text.length - 1) == 0x0A;
  }

  /// Commits the stream to disk. Other open regions stay off disk.
  Future<Doc> endStream(StreamSession s) async {
    if (!s._open) throw IdeError('no_stream', 'stream ${s.id} is closed');
    s._open = false;
    final doc = s.doc;
    doc.streams.remove(s);
    final created = !doc.exists;
    doc.exists = true;
    _record(doc, s.by, s.start, s.cursor);
    _renew(doc, s.by.cid, DateTime.now());
    _streamEvent(s, 'end');
    _editorsChanged(doc);
    await doc.flush();
    if (created) _treeChanged(doc.path);
    return doc;
  }

  /// Undoes the stream. An overwrite restores the text it started from; a
  /// region stream removes only the text it inserted. Nothing partial ever
  /// reached disk. A file that only this stream was creating is gone again.
  void abortStream(StreamSession s, String reason) {
    if (!s._open) return;
    s._open = false;
    final doc = s.doc;
    doc.streams.remove(s);
    if (s.exclusive) {
      doc.exists = s._originalExisted;
      final pv = _bump(doc);
      _replaceAll(doc, s._original!);
      _reset(doc, pv, s.by);
    } else if (s.cursor > s.start) {
      final (a, b) = (s.start, s.cursor);
      final pv = _bump(doc);
      doc.text = doc.text.replaceRange(a, b, '');
      _shift(doc, a, b, 0);
      doc._send(_edit(doc, pv, a, b, '', s.by));
    }
    _streamEvent(s, 'abort', reason: reason);
    if (doc.visible) {
      _editorsChanged(doc);
    } else {
      _drop(doc);
      _treeChanged(doc.path);
    }
  }

  void _streamEvent(StreamSession s, String state, {String? reason}) => _broadcast({
    'ev': 'stream',
    'state': state,
    'stream': s.id,
    'path': s.doc.path,
    'mode': s.mode,
    'cid': s.by.cid,
    'by': s.by.name,
    'reason': ?reason,
  });

  /// Claims lines [from]..[to] (1-based, inclusive; [to] past the end is
  /// clamped) of [input] for [by] for [ttl] seconds. Other clients' edits,
  /// writes and streams there fail `locked` until it expires or is released.
  Future<({String id, int from, int to, DateTime until})> claim(
    String input,
    int from,
    int to, {
    required Actor by,
    String? note,
    int? ttl,
  }) async {
    final doc = await this.doc(input);
    if (!doc.exists) throw IdeError('not_found', '"$input" does not exist');
    _checkExclusive(doc);
    if (from < 1 || from > to) throw IdeError('bad_range', 'lines $from-$to: need 1 <= from <= to');
    final text = doc.text;
    final last = max(_lineCount(text), 1);
    if (from > last) throw IdeError('bad_range', 'line $from is past the end of "${doc.path}" ($last lines)');
    to = min(to, last);
    final start = _lineStart(text, from)!;
    final end = _lineStart(text, to + 1) ?? text.length;
    final tail = end == text.length && (end == start || text.codeUnitAt(end - 1) != 0x0A);
    final other = _claimOf(doc, by, (c) => (start < c.end && c.start < end) || start == c.start);
    if (other != null) throw _locked(doc, other);
    for (final s in doc.streams) {
      if (s.by.cid != by.cid && s.start <= end && s.cursor >= start && (tail || s.start < end)) throw _locked(doc, s);
    }
    final life = Duration(seconds: (ttl ?? defaultClaimTtl.inSeconds).clamp(1, maxClaimTtl.inSeconds));
    final trimmed = note?.trim();
    final c = _Claim(
      'c${++_claimIds}',
      by,
      start,
      end,
      tail: tail,
      note: trimmed == null || trimmed.isEmpty
          ? null
          : trimmed.substring(0, min(trimmed.length, maxClaimNote)),
      ttl: life,
      until: DateTime.now().add(life),
    );
    doc._claims.add(c);
    _expireLater(doc, c.until);
    _editorsChanged(doc);
    return (id: c.id, from: from, to: to, until: c.until);
  }

  /// Releases [by]'s claim [claim] on [input], or all of them. Returns how
  /// many went.
  Future<int> release(String input, {required Actor by, String? claim}) async {
    final doc = await this.doc(input);
    final before = doc._claims.length;
    doc._claims.removeWhere((c) => c.by.cid == by.cid && (claim == null || c.id == claim));
    final released = before - doc._claims.length;
    if (released > 0) _editorsChanged(doc);
    return released;
  }

  /// Drops every claim client [cid] holds, as when it disconnects.
  void releaseAll(int cid) {
    for (final doc in _loaded.values) {
      final before = doc._claims.length;
      doc._claims.removeWhere((c) => c.by.cid == cid);
      if (doc._claims.length != before) _editorsChanged(doc);
    }
  }

  /// Who is streaming into, claiming or recently editing [doc]:
  /// `{cid, name, kind, from, to, note?, until?}` sorted by line.
  List<Map<String, Object?>> editorsOf(Doc doc) {
    final now = DateTime.now();
    doc._claims.removeWhere((c) => !c.live(now));
    doc._recent.removeWhere((_, r) => !r.until.isAfter(now));
    final spans = <(Actor, String, _Span, String?, DateTime?)>[
      for (final s in doc.streams) (s.by, 'stream', s._region, null, null),
      for (final c in doc._claims) (c.by, 'claim', c, c.note, c.until),
      for (final r in doc._recent.values) (r.by, 'edit', r, null, r.until),
    ];
    if (spans.isEmpty) return [];
    final lines = _linesAt(doc.text, [
      for (final (_, _, span, _, _) in spans) ...[span.start, _lastOf(span)],
    ]);
    final out = [
      for (final (by, kind, span, note, until) in spans)
        <String, Object?>{
          'cid': by.cid,
          'name': by.name,
          'kind': kind,
          'from': lines[span.start],
          'to': lines[_lastOf(span)],
          'note': ?note,
          'until': ?until?.toUtc().toIso8601String(),
        },
    ];
    int key(Map<String, Object?> e, String k) => e[k] as int;
    out.sort((a, b) {
      final byFrom = key(a, 'from').compareTo(key(b, 'from'));
      if (byFrom != 0) return byFrom;
      final byTo = key(a, 'to').compareTo(key(b, 'to'));
      return byTo != 0 ? byTo : key(a, 'cid').compareTo(key(b, 'cid'));
    });
    return out;
  }

  /// Schedules [doc]'s `editors` event: at most one per [editorsThrottle],
  /// always ending on the latest state, and only when it differs from the
  /// last one sent.
  void _editorsChanged(Doc doc) {
    if (_closed || doc._editorsTimer != null) return;
    final sent = doc._editorsSentAt;
    final wait = sent == null ? Duration.zero : editorsThrottle - DateTime.now().difference(sent);
    doc._editorsTimer = Timer(wait.isNegative ? Duration.zero : wait, () => _sendEditors(doc));
  }

  void _sendEditors(Doc doc) {
    doc._editorsTimer = null;
    if (!identical(_loaded[doc.key], doc)) return;
    final editors = editorsOf(doc);
    final json = jsonEncode(editors);
    if (json == doc._editorsSent) return;
    doc
      .._editorsSent = json
      .._editorsSentAt = DateTime.now();
    _editorsTo(doc, jsonEncode({'ev': 'editors', 'path': doc.path, 'v': doc.version, 'editors': editors}));
  }

  /// Wakes up at [until] to drop expired claims and edits from [doc].
  void _expireLater(Doc doc, DateTime until) {
    final at = doc._expiryAt;
    if (_closed || (at != null && !until.isBefore(at))) return;
    doc._expiryTimer?.cancel();
    doc._expiryAt = until;
    doc._expiryTimer = Timer(until.difference(DateTime.now()), () => _onExpiry(doc));
  }

  void _onExpiry(Doc doc) {
    doc
      .._expiryTimer = null
      .._expiryAt = null;
    if (!identical(_loaded[doc.key], doc)) return;
    final now = DateTime.now();
    DateTime? next;
    for (final until in [
      for (final c in doc._claims) c.until,
      for (final r in doc._recent.values) r.until,
    ]) {
      if (until.isAfter(now) && (next == null || until.isBefore(next))) next = until;
    }
    // Sending compares with the last event, so a renewed claim sends nothing.
    _editorsChanged(doc);
    if (next != null) _expireLater(doc, next);
  }

  Future<String> mkdir(String input) async {
    final r = await resolve(input);
    _checkMutable(r.rel);
    if (await FileSystemEntity.type(r.abs) == FileSystemEntityType.file) {
      throw IdeError('exists', '"${r.rel}" is a file');
    }
    await Directory(r.abs).create(recursive: true);
    _treeChanged(r.rel);
    return r.rel;
  }

  /// Deletes a file, symlink, or directory tree.
  Future<String> delete(String input, {required Actor by}) async {
    final r = await resolve(input, followLast: false);
    if (r.rel.isEmpty) throw IdeError('bad_path', 'refusing to delete the workspace root');
    _checkMutable(r.rel);
    final affected = _docsUnder(r.rel);
    _checkUnlocked(affected, by);
    switch (await FileSystemEntity.type(r.abs, followLinks: false)) {
      case FileSystemEntityType.notFound:
        throw IdeError('not_found', '"$input" does not exist');
      case FileSystemEntityType.directory:
        await Directory(r.abs).delete(recursive: true);
      case FileSystemEntityType.link:
        await Link(r.abs).delete();
      default:
        await File(r.abs).delete();
    }
    for (final d in affected) {
      _drop(d);
    }
    _treeChanged(r.rel);
    return r.rel;
  }

  /// Moves or renames; never overwrites an existing target.
  Future<String> move(String from, String to, {required Actor by}) async {
    final a = await resolve(from, followLast: false);
    final b = await resolve(to, followLast: false);
    if (a.rel.isEmpty || b.rel.isEmpty) throw IdeError('bad_path', 'cannot move the workspace root');
    _checkMutable(a.rel);
    _checkMutable(b.rel);
    if (p.isWithin(a.abs, b.abs)) throw IdeError('bad_path', 'cannot move "$from" into itself');
    final affected = _docsUnder(a.rel);
    _checkUnlocked([...affected, ..._docsUnder(b.rel)], by);
    final type = await FileSystemEntity.type(a.abs, followLinks: false);
    if (type == FileSystemEntityType.notFound) throw IdeError('not_found', '"$from" does not exist');
    if (await FileSystemEntity.type(b.abs, followLinks: false) != FileSystemEntityType.notFound) {
      throw IdeError('exists', '"$to" already exists');
    }
    await Directory(p.dirname(b.abs)).create(recursive: true);
    await switch (type) {
      FileSystemEntityType.directory => Directory(a.abs).rename(b.abs),
      FileSystemEntityType.link => Link(a.abs).rename(b.abs),
      _ => File(a.abs).rename(b.abs),
    };
    for (final d in affected) {
      _drop(d, movedTo: b.rel + d.path.substring(a.rel.length));
    }
    for (final d in _docsUnder(b.rel)) {
      _drop(d);
    }
    _treeChanged(a.rel);
    _treeChanged(b.rel);
    return b.rel;
  }

  List<Doc> _docsUnder(String rel) {
    final key = _keyOf(rel);
    return [
      for (final d in _loaded.values)
        if (d.key == key || d.key.startsWith('$key/')) d,
    ];
  }

  /// Refuses to delete or move docs with an open stream or another client's claim.
  void _checkUnlocked(Iterable<Doc> docs, Actor by) {
    for (final d in docs) {
      final open = d.streams.firstOrNull;
      if (open != null) throw _locked(d, open);
      final claim = _claimOf(d, by);
      if (claim != null) throw _locked(d, claim);
    }
  }

  /// Reports tree changes in batches so a burst (git checkout, a build) is
  /// one event, not thousands.
  void _treeChanged(String rel) {
    _fsPending.add(rel);
    _fsTimer ??= Timer(const Duration(milliseconds: 50), () {
      _fsTimer = null;
      final paths = _fsPending.toList();
      _fsPending.clear();
      _broadcast({'ev': 'fs', 'paths': paths});
    });
  }

  /// Picks up changes made outside the hub: tree updates for UIs, and fresh
  /// text for cached docs that were edited on disk by something else.
  void watchDisk() {
    try {
      _fsWatch = Directory(root).watch(recursive: true).listen(_onDiskEvent, onError: (Object e) {
        stderr.writeln('uide: file watching stopped: $e');
      });
    } on FileSystemException catch (e) {
      stderr.writeln('uide: file watching unavailable: ${e.message}');
    }
  }

  void _onDiskEvent(FileSystemEvent e) {
    final paths = [e.path, if (e is FileSystemMoveEvent && e.destination != null) e.destination!];
    for (final abs in paths) {
      if (!p.isWithin(root, abs)) continue;
      final rel = _relOf(abs);
      if (e.type != FileSystemEvent.modify && !rel.split('/').any(_noisyDirs.contains) && !_inHubDir(rel)) {
        _treeChanged(rel);
      }
      final doc = _loaded[_keyOf(rel)];
      if (doc != null) unawaited(_reload(doc));
    }
  }

  Future<void> _reload(Doc doc) async {
    // Our own write in flight, or an agent streaming: disk is ours.
    if (doc._flushing != null || doc.streams.isNotEmpty) return;
    final seen = doc.version;
    String? disk;
    try {
      disk = utf8.decode(await doc.file.readAsBytes());
    } on FileSystemException {
      disk = null;
    } on FormatException {
      return;
    }
    if (doc.version != seen || doc._flushing != null || doc.streams.isNotEmpty) return;
    if (!identical(_loaded[doc.key], doc) || disk == doc.persisted) return;
    if (disk == null) {
      _drop(doc);
      return;
    }
    final pv = _bump(doc);
    _replaceAll(doc, disk);
    doc
      ..persisted = disk
      ..exists = true;
    _reset(doc, pv, (cid: 0, name: 'disk'));
  }

  void _sweep() {
    final now = DateTime.now();
    for (final doc in _loaded.values.toList()) {
      for (final s in doc.streams.toList()) {
        if (now.difference(s.lastActivity) > streamIdleTimeout) abortStream(s, 'idle for ${streamIdleTimeout.inSeconds}s');
      }
      doc._claims.removeWhere((c) => !c.live(now));
      if (doc.streams.isEmpty &&
          doc._claims.isEmpty &&
          doc.watchers.isEmpty &&
          doc._flushing == null &&
          now.difference(doc.lastUsed) > docIdleTimeout) {
        doc._cancelTimers();
        _docs.remove(doc.key);
        _loaded.remove(doc.key);
      }
    }
  }
}
