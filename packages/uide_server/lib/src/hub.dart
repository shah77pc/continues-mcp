import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'workspace.dart';

/// One WebSocket connection: an agent or an IDE window.
class Client implements Watcher {
  Client(this.cid, this._ws);

  final int cid;
  final WebSocket _ws;
  String name = '?';
  String role = 'agent';
  bool authed = false;

  /// Receives global events (presence, streams, tree changes). Always true
  /// for UIs; agents opt in with `"events": true` in hello so simple
  /// request/response agents never see unsolicited frames.
  bool events = false;
  final watching = <Doc>{};
  final streams = <String, StreamSession>{};

  bool get isUi => role == 'ui';
  bool get closed => _ws.closeCode != null;
  Actor get actor => (cid: cid, name: name);

  /// Whether a message addressed to [to] is for this client.
  bool addressedBy(String to) => to == 'cid:$cid' || to.toLowerCase() == name.toLowerCase();

  @override
  void send(String frame) {
    if (closed) return;
    try {
      _ws.add(frame);
    } on StateError {
      // Closing: the sink shuts before closeCode is set.
    }
  }

  @override
  void forget(Doc doc) => watching.remove(doc);

  void watch(Doc doc) {
    if (watching.add(doc)) doc.watchers.add(this);
  }

  void unwatch(Doc doc) {
    if (watching.remove(doc)) doc.watchers.remove(this);
  }

  void reply(Object? id, Map<String, Object?> result) {
    if (id != null) send(jsonEncode({'id': id, 'ok': true, 'result': result}));
  }

  void fail(Object? id, String code, String message) =>
      send(jsonEncode({'id': ?id, 'ok': false, 'code': code, 'error': message}));

  Map<String, Object?> get info => {'cid': cid, 'name': name, 'role': role};
}

/// Authenticates connections and routes their requests to the [Workspace].
///
/// Requests on the same path run in arrival order; different paths run
/// concurrently. `stream_chunk` bypasses the queue: it is synchronous and
/// only ever inserts at its own stream's cursor.
class Hub {
  Hub._();

  static Future<Hub> start(String root) async {
    final hub = Hub._();
    hub.workspace = await Workspace.open(root, hub._broadcast, editors: hub._editors)
      ..watchDisk();
    return hub;
  }

  late final Workspace workspace;
  final _clients = <Client>{};
  final _tails = <String, Future<void>>{};
  int _cids = 0;

  /// Recent agent-to-agent messages, oldest first, for `inbox`.
  final _messages = <Map<String, Object?>>[];
  final _messageWaiters = <Completer<void>>[];
  int _messageIds = 0;

  /// Messages to a name nobody had when they were sent, oldest first. The
  /// next agent to say hello with that name gets them, once.
  final _undelivered = <Map<String, Object?>>[];

  void close() {
    workspace.close();
    for (final c in _clients.toList()) {
      c._ws.close(WebSocketStatus.goingAway, 'server shutting down');
    }
  }

  void _broadcast(Map<String, Object?> event, {bool uiOnly = false}) {
    String? frame;
    for (final c in _clients) {
      if (c.authed && c.events && (c.isUi || !uiOnly)) c.send(frame ??= jsonEncode(event));
    }
  }

  /// A doc's `editors` event goes to its watchers and to every IDE window.
  void _editors(Doc doc, String frame) {
    for (final w in doc.watchers) {
      w.send(frame);
    }
    for (final c in _clients) {
      if (c.authed && c.isUi && !doc.watchers.contains(c)) c.send(frame);
    }
  }

  /// Every authenticated connection, as hello, `presence` and `clients` report it.
  List<Map<String, Object?>> get _roster => [for (final c in _clients) if (c.authed) c.info];

  void _presence() => _broadcast({'ev': 'presence', 'clients': _roster});

  /// Runs one connection until it closes.
  Future<void> serve(WebSocket ws) async {
    final c = Client(++_cids, ws);
    _clients.add(c);
    final helloTimeout = Timer(const Duration(seconds: 10), () {
      if (!c.authed) ws.close(4001, 'hello timeout');
    });
    try {
      await for (final data in ws) {
        _onFrame(c, data);
      }
    } catch (_) {
      // Socket errors end the connection like a close.
    } finally {
      helloTimeout.cancel();
      _clients.remove(c);
      for (final s in c.streams.values) {
        workspace.abortStream(s, '${c.name} disconnected');
      }
      workspace.releaseAll(c.cid);
      for (final d in c.watching) {
        d.watchers.remove(c);
      }
      if (c.authed) _presence();
    }
  }

  void _onFrame(Client c, Object? data) {
    final Object? decoded;
    try {
      decoded = data is String ? jsonDecode(data) : null;
    } on FormatException {
      c.fail(null, 'bad_request', 'frames must be JSON');
      return;
    }
    if (decoded is! Map<String, Object?>) {
      c.fail(null, 'bad_request', 'frames must be JSON objects');
      return;
    }
    final id = decoded['id'];
    final op = decoded['op'];
    if (!c.authed) {
      _hello(c, id, op, decoded);
      return;
    }
    if (op == 'stream_chunk') {
      _chunk(c, id, decoded);
      return;
    }
    final Map<String, Object?> m = decoded;
    final key = _queueKey(c, op, m);
    if (key == null) {
      _run(c, id, op, m);
      return;
    }
    final prev = _tails[key];
    final done = prev == null ? _run(c, id, op, m) : prev.then((_) => _run(c, id, op, m));
    _tails[key] = done;
    done.whenComplete(() {
      if (identical(_tails[key], done)) _tails.remove(key);
    });
  }

  static final _caseInsensitive = Platform.isWindows || Platform.isMacOS;

  String? _queueKey(Client c, Object? op, Map<String, Object?> m) {
    final path = switch (op) {
      'stream_end' || 'stream_abort' => c.streams[m['stream']]?.doc.path,
      'move' => m['from'],
      'list' || 'ping' => null,
      _ => m['path'],
    };
    if (path is! String) return null;
    final norm = p.posix.normalize(path.replaceAll('\\', '/'));
    return _caseInsensitive ? norm.toLowerCase() : norm;
  }

  /// The first frame must be hello. There is no token: the loopback bind
  /// and the Origin and Host checks keep web pages out. Older clients that
  /// still send one have it ignored.
  void _hello(Client c, Object? id, Object? op, Map<String, Object?> m) {
    if (op != 'hello') {
      c.fail(id, 'unauthorized', 'send hello first');
      c._ws.close(4003, 'unauthorized');
      return;
    }
    final name = m['name'];
    c
      ..authed = true
      ..role = m['role'] == 'ui' ? 'ui' : 'agent'
      ..name = name is String && name.trim().isNotEmpty
          ? name.trim().substring(0, name.trim().length.clamp(0, 64))
          : '${c.role}-${c.cid}'
      ..events = c.isUi || m['events'] == true;
    c.reply(id, {
      'cid': c.cid,
      'name': c.name,
      'root': p.basename(workspace.root),
      'clients': _roster,
    });
    _deliverWaiting(c);
    _presence();
  }

  /// Pushes the messages kept for [c]'s name as `msg` events, then drops
  /// them, so a later client with the same name does not get them again.
  void _deliverWaiting(Client c) {
    if (_undelivered.isEmpty || c.isUi) return;
    for (final m in [..._undelivered]) {
      if (!c.addressedBy(m['to'] as String)) continue;
      c.send(jsonEncode(m));
      _undelivered.remove(m);
    }
  }

  void _chunk(Client c, Object? id, Map<String, Object?> m) {
    try {
      final s = _stream(c, m);
      workspace.chunk(s, _arg<String>(m, 'text'));
      c.reply(id, {'cursor': s.cursor});
    } on IdeError catch (e) {
      c.fail(id ?? m['stream'], e.code, e.message);
    }
  }

  StreamSession _stream(Client c, Map<String, Object?> m) {
    final id = _arg<String>(m, 'stream');
    return c.streams[id] ?? (throw IdeError('no_stream', 'no open stream "$id" on this connection'));
  }

  Future<void> _run(Client c, Object? id, Object? op, Map<String, Object?> m) async {
    try {
      // Messages have their own `msg` event; think has its own; inbox, editors and clients polls are not activity.
      if (!c.isUi && op != 'ping' && op != 'send' && op != 'think' && op != 'inbox' && op != 'editors' && op != 'clients') {
        _broadcast({'ev': 'op', 'op': op, 'path': m['path'] ?? m['from'], 'cid': c.cid, 'by': c.name}, uiOnly: true);
      }
      await _handle(c, id, op, m);
    } on IdeError catch (e) {
      c.fail(id, e.code, e.message);
    } on FileSystemException catch (e) {
      c.fail(id, 'io', e.osError?.message ?? e.message);
    } catch (e, st) {
      stderr.writeln('uide: $op failed: $e\n$st');
      c.fail(id, 'internal', '$e');
    }
  }

  /// Each handler replies synchronously after its last await, so a read's
  /// snapshot and its watch registration reach the client before any later
  /// edit event.
  Future<void> _handle(Client c, Object? id, Object? op, Map<String, Object?> m) async {
    final ws = workspace;
    switch (op) {
      case 'ping':
        c.reply(id, const {});
      case 'clients':
        c.reply(id, {'clients': _roster});
      case 'list':
        c.reply(id, {'entries': await ws.list(_arg<String>(m, 'path', ''))});
      case 'read':
        // A file a stream is creating reads (and watches) before it is on disk.
        final doc = await ws.doc(_arg<String>(m, 'path'));
        if (!doc.visible) throw IdeError('not_found', '"${doc.path}" does not exist');
        if (c.isUi || m['watch'] == true) c.watch(doc);
        c.reply(id, {
          'path': doc.path,
          'text': doc.text,
          'v': doc.version,
          'streaming': doc.streams.firstOrNull?.by.name,
          'exists': doc.exists,
          'editors': ws.editorsOf(doc),
        });
      case 'editors':
        final doc = await ws.doc(_arg<String>(m, 'path'));
        c.reply(id, {'path': doc.path, 'v': doc.version, 'editors': ws.editorsOf(doc)});
      case 'unwatch':
        final doc = await ws.doc(_arg<String>(m, 'path'));
        c.unwatch(doc);
        c.reply(id, const {});
      case 'write':
        final doc = await ws.write(_arg<String>(m, 'path'), _arg<String>(m, 'text'), base: _opt<int>(m, 'base'), by: c.actor);
        if (c.isUi) c.watch(doc);
        c.reply(id, {'path': doc.path, 'v': doc.version});
      case 'edit':
        final doc = await ws.edit(_arg<String>(m, 'path'), _arg<List<Object?>>(m, 'edits'), base: _opt<int>(m, 'base'), by: c.actor);
        c.reply(id, {'path': doc.path, 'v': doc.version});
      case 'stream_begin':
        final s = await ws.beginStream(
          _arg<String>(m, 'path'),
          mode: _arg<String>(m, 'mode', 'overwrite'),
          at: _opt<int>(m, 'at'),
          line: _opt<int>(m, 'line'),
          by: c.actor,
        );
        c.streams[s.id] = s;
        c.reply(id, {'stream': s.id, 'path': s.doc.path, 'cursor': s.cursor, 'v': s.doc.version});
      case 'stream_end':
        final s = _stream(c, m);
        c.streams.remove(s.id);
        final doc = await ws.endStream(s);
        c.reply(id, {'path': doc.path, 'v': doc.version, 'length': doc.length});
      case 'stream_abort':
        final s = _stream(c, m);
        c.streams.remove(s.id);
        ws.abortStream(s, 'aborted by ${c.name}');
        c.reply(id, const {});
      case 'claim':
        final r = await ws.claim(
          _arg<String>(m, 'path'),
          _arg<int>(m, 'from'),
          _arg<int>(m, 'to'),
          note: _opt<String>(m, 'note'),
          ttl: _opt<int>(m, 'ttl'),
          by: c.actor,
        );
        c.reply(id, {'claim': r.id, 'from': r.from, 'to': r.to, 'until': r.until.toUtc().toIso8601String()});
      case 'release':
        final n = await ws.release(_arg<String>(m, 'path'), claim: _opt<String>(m, 'claim'), by: c.actor);
        c.reply(id, {'released': n});
      case 'mkdir':
        c.reply(id, {'path': await ws.mkdir(_arg<String>(m, 'path'))});
      case 'delete':
        c.reply(id, {'path': await ws.delete(_arg<String>(m, 'path'), by: c.actor)});
      case 'move':
        c.reply(id, {'path': await ws.move(_arg<String>(m, 'from'), _arg<String>(m, 'to'), by: c.actor)});
      case 'send':
        c.reply(id, _send(c, _arg<String>(m, 'to').trim(), _arg<String>(m, 'text'), _opt<int>(m, 'replyTo')));
      case 'think':
        // An agent's live reasoning, for the IDE's agent cards only.
        _broadcast({
          'ev': 'think',
          'cid': c.cid,
          'by': c.name,
          'kind': _arg<String>(m, 'kind'),
          'text': _arg<String>(m, 'text'),
        }, uiOnly: true);
        c.reply(id, const {});
      case 'inbox':
        final waitMs = (_opt<int>(m, 'wait') ?? 0).clamp(0, maxInboxWait.inMilliseconds);
        final found = await _inbox(c, _opt<int>(m, 'since') ?? 0, Duration(milliseconds: waitMs));
        c.reply(id, {'messages': found, 'last': _messageIds});
      default:
        throw IdeError('bad_request', 'unknown op "$op"');
    }
  }

  /// Delivers a message from [from] to every client [to] names: an agent
  /// name (all clients with it), `cid:<n>`, or `*` for everyone else. UIs
  /// see all traffic. A message to a name nobody has is kept and pushed to
  /// the next client that says hello with it. The sender is the connection,
  /// never a field the client supplies.
  Map<String, Object?> _send(Client from, String to, String text, int? replyTo) {
    if (to.isEmpty) throw IdeError('bad_request', '"to" must be an agent name, "cid:<n>" or "*"');
    if (text.isEmpty) throw IdeError('bad_request', '"text" is empty');
    if (text.length > maxMessageChars) throw IdeError('too_large', 'messages are limited to $maxMessageChars characters');
    final recipients = [
      for (final c in _clients)
        if (c.authed && !identical(c, from) && (to == '*' || c.addressedBy(to))) c,
    ];
    if (recipients.isEmpty && to.startsWith('cid:')) throw IdeError('no_recipient', 'no connection is "$to"');
    // "mid", not "id": a top-level "id" marks a reply to a request.
    final msg = <String, Object?>{
      'ev': 'msg',
      'mid': ++_messageIds,
      'from': from.name,
      'fromCid': from.cid,
      'to': to,
      'text': text,
      'replyTo': ?replyTo,
      'at': DateTime.now().toUtc().toIso8601String(),
    };
    _messages.add(msg);
    if (recipients.isEmpty && to != '*') _undelivered.add(msg);
    if (_messages.length > messageHistory) {
      _messages.removeRange(0, _messages.length - messageHistory);
      final oldest = _messages.first['mid'] as int;
      _undelivered.removeWhere((m) => (m['mid'] as int) < oldest);
    }
    final frame = jsonEncode(msg);
    for (final c in _clients) {
      if (recipients.contains(c) || (c.authed && c.isUi && !identical(c, from))) c.send(frame);
    }
    for (final w in _messageWaiters) {
      if (!w.isCompleted) w.complete();
    }
    _messageWaiters.clear();
    return {'mid': msg['mid'], 'delivered': recipients.length};
  }

  /// Messages after [since] addressed to [c], waiting up to [wait] for one.
  Future<List<Map<String, Object?>>> _inbox(Client c, int since, Duration wait) async {
    final deadline = DateTime.now().add(wait);
    while (true) {
      final found = [
        for (final m in _messages)
          if ((m['mid'] as int) > since && m['fromCid'] != c.cid && (m['to'] == '*' || c.addressedBy(m['to'] as String))) m,
      ];
      final left = deadline.difference(DateTime.now());
      if (found.isNotEmpty || left <= Duration.zero || c.closed) return found;
      final woken = Completer<void>();
      _messageWaiters.add(woken);
      await woken.future.timeout(left, onTimeout: () {});
      _messageWaiters.remove(woken);
    }
  }
}

/// Longest message text, in UTF-16 code units.
const maxMessageChars = 64 * 1024;

/// Messages kept for `inbox`.
const messageHistory = 1000;

/// Longest an `inbox` call may wait for a message.
const maxInboxWait = Duration(seconds: 30);

T _arg<T extends Object>(Map<String, Object?> m, String name, [T? fallback]) {
  final v = m[name] ?? fallback;
  if (v is T) return v;
  throw IdeError('bad_request', '"$name" is required and must be ${_typeName<T>()}');
}

T? _opt<T extends Object>(Map<String, Object?> m, String name) {
  final v = m[name];
  if (v == null || v is T) return v as T?;
  throw IdeError('bad_request', '"$name" must be ${_typeName<T>()}');
}

String _typeName<T>() => switch (T) {
  const (int) => 'an integer',
  const (String) => 'a string',
  const (List<Object?>) => 'a list',
  _ => '$T',
};
