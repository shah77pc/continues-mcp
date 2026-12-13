/// Client for agents talking to a running uide hub over WebSocket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'discovery.dart';

class IdeException implements Exception {
  IdeException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

class IdeClient {
  IdeClient._(this._ws) {
    _ws.listen(_onFrame, onDone: _onDone, onError: (_) {}, cancelOnError: false);
  }

  /// Connects and says hello. Without [url], [discoverHub] finds the hub
  /// for the current directory (`UIDE_URL` first). [token] is ignored: hubs
  /// no longer use one.
  static Future<IdeClient> connect({Uri? url, String? token, String name = 'agent', bool events = false}) async {
    url ??= (await discoverHub()).ws;
    final ws = await WebSocket.connect(url.toString(), compression: CompressionOptions.compressionOff);
    final client = IdeClient._(ws);
    try {
      final hello = await client.call('hello', {'role': 'agent', 'name': name, 'events': events});
      client.cid = hello['cid'] as int;
      // A presence event handled meanwhile is newer than the hello list.
      if (!client._sawPresence) client._clients = _mapList(hello['clients']);
    } catch (_) {
      await client.close();
      rethrow;
    }
    return client;
  }

  final WebSocket _ws;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  late final _events = StreamController<Map<String, Object?>>.broadcast(onListen: _replay);
  int _ids = 0;
  late final int cid;
  List<Map<String, Object?>> _clients = const [];
  bool _sawPresence = false;

  /// Connected clients `{cid, name, role}`, this one included: the hello
  /// reply's list, replaced by every `presence` event. Stays current only
  /// when connected with `events: true`.
  List<Map<String, Object?>> get clients => _clients;

  /// `msg` events that arrived while nobody listened, such as the messages
  /// the hub pushes right after hello. The next listener gets them.
  final _unheard = <Map<String, Object?>>[];
  static const _maxUnheard = 1000;

  /// Streamed text not sent yet, in order, as (stream id, text) runs. It goes
  /// out at the end of the current microtask, or before this client's next
  /// frame, so a burst of small chunks costs one frame instead of thousands.
  final _unsent = <(String, StringBuffer)>[];
  int _unsentChars = 0;
  static const _maxUnsentChars = 64 * 1024;

  /// Server events (only sent if connected with `events: true` or watching).
  /// Messages that arrive before anyone listens are kept for the first listener.
  Stream<Map<String, Object?>> get events => _events.stream;

  void _replay() {
    final unheard = [..._unheard];
    _unheard.clear();
    unheard.forEach(_events.add);
  }

  void _onFrame(Object? data) {
    final m = jsonDecode(data as String) as Map<String, Object?>;
    final completer = _pending.remove(m['id']);
    if (completer == null) {
      if (m['ev'] == 'presence') {
        _clients = _mapList(m['clients']);
        _sawPresence = true;
      }
      if (_events.hasListener) {
        _events.add(m);
      } else if (m['ev'] == 'msg') {
        if (_unheard.length == _maxUnheard) _unheard.removeAt(0);
        _unheard.add(m);
      }
    } else if (m['ok'] == true) {
      completer.complete((m['result'] as Map).cast<String, Object?>());
    } else {
      completer.completeError(IdeException(m['code'] as String, m['error'] as String));
    }
  }

  void _onDone() {
    for (final c in _pending.values) {
      c.completeError(IdeException('closed', 'connection closed (${_ws.closeCode} ${_ws.closeReason ?? ''})'));
    }
    _pending.clear();
    _events.close();
  }

  /// Sends a request and waits for its reply. Requests are pipelined: many
  /// may be in flight at once.
  Future<Map<String, Object?>> call(String op, [Map<String, Object?> args = const {}]) {
    if (_ws.closeCode != null) return Future.error(IdeException('closed', 'connection closed'));
    _flushChunks();
    final id = ++_ids;
    final frame = jsonEncode({'id': id, 'op': op, ...args});
    final c = _pending[id] = Completer<Map<String, Object?>>();
    try {
      _ws.add(frame);
    } catch (_) {
      // Closing: the sink shuts before closeCode is set. Nobody would hear
      // the error _onDone gives a request left pending.
      _pending.remove(id);
      return Future.error(IdeException('closed', 'connection closed'));
    }
    return c.future;
  }

  Future<List<Map<String, Object?>>> list([String path = '']) async =>
      ((await call('list', {'path': path}))['entries'] as List).cast<Map<String, Object?>>();

  Future<({String text, int version})> read(String path) async {
    final r = await call('read', {'path': path});
    return (text: r['text'] as String, version: r['v'] as int);
  }

  /// Like [read], plus who is editing the file right now: entries
  /// `{cid, name, kind: "stream"|"claim"|"edit", from, to, note?, until?}`
  /// sorted by line, this client's own included.
  Future<({String text, int version, List<Map<String, Object?>> editors})> readWithEditors(String path) async {
    final r = await call('read', {'path': path});
    return (text: r['text'] as String, version: r['v'] as int, editors: _mapList(r['editors']));
  }

  /// Who is streaming into, claiming or recently editing [path], without the text.
  Future<({int version, List<Map<String, Object?>> editors})> editors(String path) async {
    final r = await call('editors', {'path': path});
    return (version: r['v'] as int, editors: _mapList(r['editors']));
  }

  static List<Map<String, Object?>> _mapList(Object? list) => [
    for (final e in (list as List?) ?? const []) (e as Map).cast<String, Object?>(),
  ];

  /// Claims lines [from]..[to] (1-based, inclusive) of [path] so other
  /// clients' edits there fail `locked`. Lasts [ttl] (default 60 s, max
  /// 600 s) and renews whenever this client changes the file. Returns the
  /// claim id.
  Future<String> claim(String path, int from, int to, {String? note, Duration? ttl}) async => (await call('claim', {
    'path': path,
    'from': from,
    'to': to,
    'note': ?note,
    if (ttl != null) 'ttl': ttl.inSeconds,
  }))['claim'] as String;

  /// Releases [claim], or every claim this client holds on [path]. Returns
  /// how many were released.
  Future<int> release(String path, {String? claim}) async =>
      (await call('release', {'path': path, 'claim': ?claim}))['released'] as int;

  /// Replaces the whole file. With [base], fails with `conflict` unless the
  /// file is still at that version.
  Future<int> write(String path, String text, {int? base}) async =>
      (await call('write', {'path': path, 'text': text, 'base': ?base}))['v'] as int;

  /// Replaces the single occurrence of [old] with [replacement] (or every
  /// occurrence with [all]).
  Future<int> replace(String path, String old, String replacement, {bool all = false, int? base}) => edit(path, [
    {'old': old, 'new': replacement, if (all) 'all': true},
  ], base: base);

  /// Applies edits atomically; see the protocol in README.md.
  Future<int> edit(String path, List<Map<String, Object?>> edits, {int? base}) async =>
      (await call('edit', {'path': path, 'edits': edits, 'base': ?base}))['v'] as int;

  /// Opens a live stream: every [FileStream.add] shows up in the IDE at once.
  /// `overwrite` locks the whole file; `append` and `insert` (at offset [at],
  /// or at the start of 1-based [line]) only own the text they add, so
  /// several can run in one file next to other agents' edits.
  Future<FileStream> stream(String path, {String mode = 'overwrite', int? at, int? line}) async {
    final r = await call('stream_begin', {'path': path, 'mode': mode, 'at': ?at, 'line': ?line});
    return FileStream._(this, r['stream'] as String);
  }

  /// Sends [text] to an agent by name (every client with that name),
  /// `cid:<n>`, or `*` for everyone. A message to a name nobody has yet is
  /// pushed to the first client that connects with it. Returns the message id.
  Future<int> send(String to, String text, {int? replyTo}) async =>
      (await call('send', {'to': to, 'text': text, 'replyTo': ?replyTo}))['mid'] as int;

  /// Messages addressed to this client with id above [since]. With [wait],
  /// blocks up to that long (max 30 s) until one arrives. Live messages also
  /// arrive on [events] as `{"ev": "msg", ...}`.
  Future<({List<Map<String, Object?>> messages, int last})> inbox({int since = 0, Duration wait = Duration.zero}) async {
    final r = await call('inbox', {'since': since, if (wait > Duration.zero) 'wait': wait.inMilliseconds});
    return (messages: (r['messages'] as List).cast<Map<String, Object?>>(), last: r['last'] as int);
  }

  Future<void> mkdir(String path) => call('mkdir', {'path': path});
  Future<void> delete(String path) => call('delete', {'path': path});
  Future<void> move(String from, String to) => call('move', {'from': from, 'to': to});

  Future<void> close() {
    _flushChunks();
    return _ws.close();
  }

  void _queueChunk(String stream, String text) {
    if (text.isEmpty) return;
    final last = _unsent.lastOrNull;
    if (last != null && last.$1 == stream) {
      last.$2.write(text);
    } else {
      if (_unsent.isEmpty) scheduleMicrotask(_flushChunks);
      _unsent.add((stream, StringBuffer(text)));
    }
    _unsentChars += text.length;
    if (_unsentChars >= _maxUnsentChars) _flushChunks();
  }

  void _flushChunks() {
    if (_unsent.isEmpty) return;
    final runs = [..._unsent];
    _unsent.clear();
    _unsentChars = 0;
    try {
      for (final (stream, text) in runs) {
        _ws.add(jsonEncode({'op': 'stream_chunk', 'stream': stream, 'text': text.toString()}));
      }
    } on StateError {
      // Closing: the hub aborts this connection's streams anyway.
    }
  }
}

/// An open stream. An `overwrite` stream locks the whole file until [close]
/// or [abort]; an `append` or `insert` stream owns only the text it adds.
class FileStream {
  FileStream._(this._client, this.id);

  final IdeClient _client;
  final String id;

  /// Fire-and-forget: no reply. Chunks added in one turn of the event loop
  /// go out as one frame, always before this client's next request. A
  /// failure arrives as an error event with this stream's id.
  void add(String text) => _client._queueChunk(id, text);

  /// Commits to disk; completes once written.
  Future<int> close() async => (await _client.call('stream_end', {'stream': id}))['v'] as int;

  /// Discards everything streamed: an overwrite restores the original text,
  /// an append or insert removes only what it added.
  Future<void> abort() => _client.call('stream_abort', {'stream': id});
}
