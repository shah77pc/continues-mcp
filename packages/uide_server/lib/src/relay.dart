/// `uide mcp --listen`: one local HTTP server per agent. It serves MCP over
/// Streamable HTTP at `/mcp` and relays every other request to the
/// Anthropic API unchanged. On the way back it reads the Messages stream, so
/// the text of a write_file or insert_text call is typed into the IDE while
/// the model is still writing it; the call itself then just commits it.
///
/// Headers and bodies are never logged, stored or echoed: errors log the
/// method, path and status only. With `verbose`, each request also logs its
/// response content-type and content-encoding and the preview events, still
/// without any other header value or any body content.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../client.dart' show IdeException;
import 'mcp.dart';

/// The tools whose text is previewed, as Claude Code names the bridge's
/// tools, mapped to the bridge's own names.
const previewTools = {'mcp__uide__write_file': 'write_file', 'mcp__uide__insert_text': 'insert_text'};

/// How long a finished preview waits for its tool call before the hub rolls
/// it back.
const previewTimeout = Duration(seconds: 120);

/// A fresh key for `x-uide-key`.
String newRelayKey() {
  final rnd = Random.secure();
  return [for (var i = 0; i < 24; i++) rnd.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
}

/// The listener: MCP at `/mcp`, the relay everywhere else.
final class RelayServer {
  RelayServer._(this._http, this.bridge, this._base, this.key, this.previews, this._log, this._trace)
    : _client = HttpClient()
        ..autoUncompress = false
        ..userAgent = null;

  /// Binds 127.0.0.1:[port] (0 picks a free one) and relays to [upstream],
  /// which is fixed for the server's life.
  static Future<RelayServer> start({
    required McpBridge bridge,
    required Uri upstream,
    int port = 0,
    String? key,
    Duration previewTimeout = previewTimeout,
    bool verbose = false,
    void Function(String line)? log,
  }) async {
    if ((upstream.scheme != 'https' && upstream.scheme != 'http') || upstream.host.isEmpty || upstream.hasQuery || upstream.hasFragment) {
      throw ArgumentError.value('$upstream', 'upstream', 'must be an http or https URL without a query');
    }
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    // Relayed responses carry the upstream's headers and none of our own.
    http.defaultResponseHeaders.clear();
    final void Function(String line) write = log ?? stderr.writeln;
    final trace = verbose ? (String line) => write('uide relay: $line') : null;
    final previews = Previews(bridge, timeout: previewTimeout, trace: trace);
    bridge.previews = previews;
    final base = '$upstream';
    final relay = RelayServer._(
      http,
      bridge,
      base.endsWith('/') ? base.substring(0, base.length - 1) : base,
      key ?? newRelayKey(),
      previews,
      write,
      trace,
    );
    http.listen(relay._onRequest);
    bridge.start();
    return relay;
  }

  final HttpServer _http;
  final McpBridge bridge;

  /// The upstream URL without a trailing slash; request paths are appended.
  final String _base;

  /// The `x-uide-key` value `/mcp` requires.
  final String key;
  final Previews previews;
  final void Function(String line) _log;

  /// Verbose request and preview events, or null.
  final void Function(String line)? _trace;
  final HttpClient _client;

  int get port => _http.port;
  Uri get url => Uri.parse('http://127.0.0.1:$port');

  /// Aborts every preview, shuts the bridge down and stops listening.
  Future<void> close() async {
    await bridge.shutdown();
    await _http.close(force: true);
    _client.close(force: true);
  }

  Future<void> _onRequest(HttpRequest req) async {
    try {
      // Only this machine, by the name it was given, and never a browser.
      final host = req.headers.value(HttpHeaders.hostHeader);
      if (host != '127.0.0.1:$port' && host != 'localhost:$port') return await _status(req.response, HttpStatus.forbidden);
      if (req.headers.value('origin') != null) return await _status(req.response, HttpStatus.forbidden);
      if (req.uri.path == '/mcp') return await _mcp(req);
      await _relay(req);
    } catch (_) {
      _log('uide relay: ${req.method} ${req.uri.path} -> 500');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {
        // The response had started, or the client is gone.
      }
    }
  }

  static Future<void> _status(HttpResponse res, int status) async {
    res
      ..statusCode = status
      ..contentLength = 0;
    await res.close();
  }

  static Future<void> _json(HttpResponse res, int status, Object body) async {
    final bytes = utf8.encode(jsonEncode(body));
    res
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..contentLength = bytes.length
      ..add(bytes);
    await res.close();
  }

  bool _keyMatches(String? given) {
    if (given == null || given.length != key.length) return false;
    var diff = 0;
    for (var i = 0; i < key.length; i++) {
      diff |= given.codeUnitAt(i) ^ key.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// MCP over Streamable HTTP: a JSON-RPC message (or batch) in, its reply
  /// as JSON out; 202 with no body when there is nothing to reply.
  Future<void> _mcp(HttpRequest req) async {
    final res = req.response;
    if (!_keyMatches(req.headers.value('x-uide-key'))) return _status(res, HttpStatus.unauthorized);
    if (req.method != 'POST') {
      // No server-to-client event stream is offered.
      res.headers.set(HttpHeaders.allowHeader, 'POST');
      return _status(res, HttpStatus.methodNotAllowed);
    }
    final Object? message;
    try {
      message = jsonDecode(await utf8.decodeStream(req));
    } on FormatException catch (e) {
      return _json(res, HttpStatus.badRequest, {
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32700, 'message': 'Parse error: ${e.message}'},
      });
    }
    if (message is List) {
      final replies = [
        for (final reply in await Future.wait(message.map(bridge.handle)))
          if (reply != null) reply,
      ];
      return replies.isEmpty ? _status(res, HttpStatus.accepted) : _json(res, HttpStatus.ok, replies);
    }
    final reply = await bridge.handle(message);
    return reply == null ? _status(res, HttpStatus.accepted) : _json(res, HttpStatus.ok, reply);
  }

  /// Forwards [req] to the upstream and its answer back, byte for byte,
  /// without hop-by-hop headers. Streams are passed on as they arrive.
  Future<void> _relay(HttpRequest req) async {
    final res = req.response;
    final clock = Stopwatch()..start();
    final newTurn = req.method == 'POST' && req.uri.path.endsWith('/v1/messages');
    if (newTurn) unawaited(previews.abortUnclaimed());
    final HttpClientRequest up;
    try {
      up = await _client.openUrl(req.method, Uri.parse('$_base${req.uri}'));
    } catch (_) {
      await req.drain<void>().catchError((_) {});
      return _upstreamFailed(req);
    }
    up
      ..followRedirects = false
      ..persistentConnection = true;
    final hop = _hopByHopNames(req.headers);
    // Dart's client offers gzip on its own; forward only what the client asked for.
    up.headers.removeAll(HttpHeaders.acceptEncodingHeader);
    req.headers.forEach((name, values) {
      // Host becomes the upstream's; the length is set below.
      if (hop.contains(name) || name == 'host' || name == 'content-length') return;
      if (newTurn && name == HttpHeaders.acceptEncodingHeader) return;
      for (final value in values) {
        up.headers.add(name, value, preserveHeaderCase: true);
      }
    });
    final accepted = req.headers[HttpHeaders.acceptEncodingHeader];
    if (newTurn && accepted != null) {
      // The tap reads plain and gzip streams; br or zstd would hide the tool
      // input from it. The client accepts what it is offered here.
      up.headers.set(HttpHeaders.acceptEncodingHeader, accepted.join(',').toLowerCase().contains('gzip') ? 'gzip, identity' : 'identity');
    }
    up.contentLength = req.contentLength;
    final HttpClientResponse answer;
    try {
      await up.addStream(req);
      answer = await up.close();
    } catch (_) {
      up.abort();
      return _upstreamFailed(req);
    }
    final headersAt = clock.elapsedMilliseconds;
    res
      ..statusCode = answer.statusCode
      ..reasonPhrase = answer.reasonPhrase;
    final hopBack = _hopByHopNames(answer.headers);
    answer.headers.forEach((name, values) {
      if (hopBack.contains(name) || name == 'content-length') return;
      for (final value in values) {
        res.headers.add(name, value, preserveHeaderCase: true);
      }
    });
    res
      ..contentLength = answer.contentLength
      ..bufferOutput = false;
    final type = answer.headers.value(HttpHeaders.contentTypeHeader) ?? 'none';
    final encoding = answer.headers.value(HttpHeaders.contentEncodingHeader) ?? 'none';
    SseTap? tap;
    if (newTurn && answer.statusCode == HttpStatus.ok) {
      tap = SseTap.forResponse(previews, answer.headers);
      if (tap == null && type.startsWith('text/event-stream')) _trace?.call('tap skipped: content-encoding $encoding');
    }
    var chunks = 0;
    var firstAt = -1;
    void done(String how) => _trace?.call(
      '${req.method} ${req.uri.path} -> ${answer.statusCode} $type enc=$encoding: headers ${headersAt}ms, '
      'first byte ${firstAt}ms, $how ${clock.elapsedMilliseconds}ms, $chunks chunks',
    );
    try {
      await res.addStream(answer.map((chunk) {
        if (chunks++ == 0) firstAt = clock.elapsedMilliseconds;
        tap?.add(chunk);
        return chunk;
      }));
      await res.close();
      tap?.close(failed: false);
      done('end');
    } catch (_) {
      // The client went away mid-stream, or the upstream broke off.
      tap?.close(failed: true);
      _log('uide relay: ${req.method} ${req.uri.path} -> ${answer.statusCode}, stream cut off');
      done('cut off');
      try {
        await res.close();
      } catch (_) {
        // Already gone.
      }
    }
  }

  Future<void> _upstreamFailed(HttpRequest req) {
    _log('uide relay: ${req.method} ${req.uri.path} -> 502');
    return _json(req.response, HttpStatus.badGateway, {
      'type': 'error',
      'error': {'type': 'api_error', 'message': 'uide relay: the upstream API did not answer'},
    });
  }

  /// Hop-by-hop headers (RFC 9110 7.6.1): the fixed ones, `proxy-*`, and any
  /// that `connection` names.
  static Set<String> _hopByHopNames(HttpHeaders headers) {
    final names = <String>{'connection', 'keep-alive', 'transfer-encoding', 'upgrade', 'te', 'trailer'};
    for (final value in headers['connection'] ?? const <String>[]) {
      names.addAll(value.split(',').map((s) => s.trim().toLowerCase()).where((s) => s.isNotEmpty));
    }
    headers.forEach((name, _) {
      if (name.startsWith('proxy-')) names.add(name);
    });
    return names;
  }
}

/// Reads a Messages SSE stream as it passes and drives [Previews]: a
/// write_file or insert_text tool_use block starts a preview, its
/// input_json_delta pieces fill it, and content_block_stop finishes it.
final class SseTap {
  SseTap._(this._previews, String? encoding) {
    final text = const Utf8Decoder(allowMalformed: true).startChunkedConversion(StringConversionSink.fromStringSink(_decoded));
    _bytes = switch (encoding) {
      'gzip' => gzip.decoder.startChunkedConversion(text),
      'deflate' => zlib.decoder.startChunkedConversion(text),
      _ => text,
    };
  }

  /// A tap for a response with [headers], or null when it is not an event
  /// stream this can read.
  static SseTap? forResponse(Previews previews, HttpHeaders headers) {
    if (headers.contentType?.mimeType != 'text/event-stream') return null;
    final encoding = headers.value(HttpHeaders.contentEncodingHeader)?.trim().toLowerCase();
    if (encoding != null && encoding != 'identity' && encoding != 'gzip' && encoding != 'deflate') return null;
    return SseTap._(previews, encoding);
  }

  final Previews _previews;
  late final ByteConversionSink _bytes;
  final _decoded = StringBuffer();
  String _partialLine = '';
  String? _event;
  final _data = <String>[];

  /// Previews still being written, by content block index.
  final _byIndex = <int, Preview>{};
  final _started = <Preview>[];
  bool _closed = false;

  void add(List<int> chunk) {
    if (_closed) return;
    try {
      _bytes.add(chunk);
      _drain();
    } catch (_) {
      // Not decodable after all: no previews from this stream.
      _closed = true;
      _abort(_started, 'the reply stream could not be decoded');
    }
  }

  /// The stream ended. Unfinished previews go; finished ones keep waiting
  /// for their call, unless the stream [failed].
  void close({required bool failed}) {
    if (_closed) return;
    _closed = true;
    var broken = failed;
    try {
      _bytes.close();
      _drain();
    } catch (_) {
      broken = true;
    }
    if (broken) {
      _abort(_started, 'the reply stream broke off');
      return;
    }
    _abort(_byIndex.values.toList(), 'the reply ended before the tool input did');
    for (final p in _started) {
      p._replyEnded = true;
    }
  }

  void _abort(Iterable<Preview> previews, String why) {
    for (final p in previews.toList()) {
      unawaited(p.abort(why));
    }
    _byIndex.clear();
  }

  void _drain() {
    if (_decoded.isEmpty) return;
    final text = _partialLine + _decoded.toString();
    _decoded.clear();
    var start = 0;
    for (var nl = text.indexOf('\n'); nl >= 0; nl = text.indexOf('\n', start)) {
      final end = nl > start && text.codeUnitAt(nl - 1) == 0x0D ? nl - 1 : nl;
      _onLine(text.substring(start, end));
      start = nl + 1;
    }
    _partialLine = text.substring(start);
  }

  void _onLine(String line) {
    if (line.isEmpty) return _dispatch();
    if (line.startsWith(':')) return; // A comment.
    final colon = line.indexOf(':');
    final field = colon < 0 ? line : line.substring(0, colon);
    var value = colon < 0 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    if (field == 'event') {
      _event = value;
    } else if (field == 'data') {
      _data.add(value);
    }
  }

  void _dispatch() {
    final event = _event;
    final data = _data.join('\n');
    _event = null;
    _data.clear();
    if (data.isEmpty) return;
    final Object? json;
    try {
      json = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (json is! Map) return;
    final index = json['index'];
    switch (json['type'] ?? event) {
      case 'content_block_start':
        final block = json['content_block'];
        if (index is! int || block is! Map || block['type'] != 'tool_use') return;
        final name = block['name'];
        final tool = previewTools[name];
        final id = block['id'];
        if (tool == null || id is! String) {
          _previews._trace?.call('tap: tool_use $name is not previewed');
          return;
        }
        final preview = _previews.start(id, tool);
        _byIndex[index] = preview;
        _started.add(preview);
      case 'content_block_delta':
        final delta = json['delta'];
        final preview = _byIndex[index];
        if (preview == null || delta is! Map || delta['type'] != 'input_json_delta') return;
        final partial = delta['partial_json'];
        if (partial is String) preview.feed(partial);
      case 'content_block_stop':
        _byIndex.remove(index)?.finish();
      case 'error':
        _abort(_started, 'an error event in the reply');
    }
  }
}

/// The previews this agent has open, waiting for their tool calls.
final class Previews implements PreviewLedger {
  Previews(this._bridge, {this.timeout = previewTimeout, void Function(String line)? trace}) : _trace = trace;

  final McpBridge _bridge;
  final Duration timeout;
  final void Function(String line)? _trace;
  final _live = <Preview>[];

  Preview start(String id, String tool) {
    final preview = Preview._(this, id, tool);
    _live.add(preview);
    _trace?.call('preview start $tool $id');
    return preview;
  }

  @override
  Future<int?> commit(String tool, String path, int? line, String text) async {
    for (final p in [..._live]) {
      if (p.tool != tool || p.path != path || !p.complete || p._dead) continue;
      if (tool == 'insert_text' && p.line != line) continue;
      await p._opening;
      final stream = p._stream;
      if (stream == null || p._dead || p._text.toString() != text) continue;
      p._end();
      try {
        final v = await stream.commit();
        _trace?.call('preview ${p.tool} ${p.id}: committed, ${text.length} chars');
        return v;
      } catch (e) {
        _trace?.call('preview ${p.tool} ${p.id}: commit refused (${e is IdeException ? e.code : 'error'}); the call runs as usual');
        return null;
      }
    }
    // Whatever was previewed for this file is not what the model asked for.
    await Future.wait([
      for (final p in [..._live])
        if (p.path == path) p.abort('the call differed from it'),
    ]);
    return null;
  }

  /// A new turn began. Claude Code runs every tool call of a turn before it
  /// sends the next request, so a finished preview still without its call
  /// was rejected or interrupted. Previews whose reply is still streaming
  /// stay: that request may come from a subagent working at the same time.
  Future<void> abortUnclaimed() async {
    await Future.wait([
      for (final p in [..._live])
        if (p.complete && p._replyEnded) p.abort('the next turn began without its call'),
    ]);
  }

  @override
  Future<void> abortAll() async {
    await Future.wait([for (final p in [..._live]) p.abort('shutting down')]);
  }
}

/// One write_file or insert_text call being typed into the hub as the model
/// writes it. Text that arrives before the path (and, for insert_text, the
/// line) waits; then it goes to a hub stream as it comes, unpaced.
final class Preview {
  Preview._(this._owner, this.id, this.tool) {
    _scanner = ToolInputScanner(onPath: _onPath, onLine: _onLine, onText: _onText);
  }

  final Previews _owner;

  /// The tool_use id.
  final String id;

  /// `write_file` or `insert_text`.
  final String tool;

  String? path;
  int? line;

  /// The tool input is complete (content_block_stop).
  bool complete = false;

  /// The whole reply this preview came in has arrived.
  bool _replyEnded = false;

  late final ToolInputScanner _scanner;
  bool _dead = false;
  final _text = StringBuffer();
  final _clock = Stopwatch()..start();
  int _pieces = 0;
  final _unsent = StringBuffer();
  Future<void>? _opening;
  PreviewStream? _stream;
  Timer? _expiry;

  void _trace(String event) => _owner._trace?.call('preview $tool $id: $event');

  void feed(String partialJson) {
    if (_dead) return;
    try {
      _scanner.feed(partialJson);
    } on FormatException {
      unawaited(abort('the tool input is not JSON'));
    }
  }

  void finish() {
    if (_dead) return;
    complete = true;
    _trace('input complete after ${_clock.elapsedMilliseconds} ms: ${_text.length} chars in $_pieces pieces');
    _expiry = Timer(_owner.timeout, () => unawaited(abort('no call within ${_owner.timeout.inSeconds} s')));
  }

  /// Discards the preview; the hub rolls its text back.
  Future<void> abort([String why = 'aborted']) async {
    final stream = _stream;
    final wasLive = !_dead;
    _end();
    await _opening;
    if (stream != null) await stream.abort();
    if (wasLive) _trace('aborted: $why');
  }

  /// Takes this preview out of the ledger, leaving its stream to the caller.
  void _end() {
    _dead = true;
    _expiry?.cancel();
    _owner._live.remove(this);
    _stream = null;
  }

  void _onPath(String value) {
    if (path != null) {
      if (path != value) unawaited(abort('its path changed'));
      return;
    }
    path = value;
    _maybeStart();
  }

  void _onLine(int value) {
    if (line != null) {
      if (line != value) unawaited(abort('its line changed'));
      return;
    }
    line = value;
    _maybeStart();
  }

  void _onText(String piece) {
    if (_dead) return;
    if (_text.isEmpty) _trace('first text after ${_clock.elapsedMilliseconds} ms');
    _pieces++;
    _text.write(piece);
    final stream = _stream;
    if (stream != null) {
      stream.add(piece);
    } else {
      _unsent.write(piece);
    }
  }

  void _maybeStart() {
    if (_dead || _opening != null || path == null) return;
    if (tool == 'insert_text' && line == null) return;
    _opening = _start();
  }

  Future<void> _start() async {
    try {
      final stream = await _owner._bridge.openPreview(tool, path!, line);
      if (stream == null) {
        _end();
        _trace('not shown: the path rules refuse it');
        return;
      }
      if (_dead) {
        await stream.abort();
        return;
      }
      _stream = stream;
      _trace('streaming into the hub');
      if (_unsent.isNotEmpty) {
        stream.add(_unsent.toString());
        _unsent.clear();
      }
    } on IdeException catch (e) {
      // The hub refused (a lock, a bad path): no preview, the call runs as usual.
      _end();
      _trace('not shown: the hub refused it (${e.code})');
    } catch (_) {
      _end();
      _trace('not shown: the hub could not be reached');
    }
  }
}

enum _Field { none, key, path, text, skip }

/// Reads a tool input object, `{"path": …, "line": …, "text": …}` in any
/// key order, from JSON that arrives in arbitrary pieces. Reports `path`
/// and `line` once complete, and the decoded characters of `text` as they
/// come. Escapes may be split anywhere, and a surrogate pair is never
/// reported in halves. Throws [FormatException] on input that cannot be JSON.
final class ToolInputScanner {
  ToolInputScanner({required this.onPath, required this.onLine, required this.onText});

  final void Function(String path) onPath;
  final void Function(int line) onLine;
  final void Function(String text) onText;

  static const _open = 1, _comma = 2, _colon = 3, _key = 4, _value = 5;

  int _depth = 0;
  int _last = 0;
  bool _inString = false;
  _Field _field = _Field.none;
  bool _escape = false;
  int _hexLeft = 0;
  int _hex = 0;
  int? _high;
  String? _currentKey;
  StringBuffer? _number;
  final _keyText = StringBuffer();
  final _pathText = StringBuffer();
  final _textOut = StringBuffer();

  void feed(String fragment) {
    for (final unit in fragment.codeUnits) {
      if (_inString) {
        _stringUnit(unit);
      } else {
        _structural(unit);
      }
    }
    if (_textOut.isNotEmpty) {
      onText(_textOut.toString());
      _textOut.clear();
    }
  }

  void _structural(int unit) {
    final number = _number;
    if (number != null) {
      if (_isNumberUnit(unit)) {
        number.writeCharCode(unit);
        return;
      }
      _number = null;
      final value = int.tryParse(number.toString());
      if (value != null) onLine(value);
    }
    switch (unit) {
      case 0x20 || 0x09 || 0x0A || 0x0D:
        return;
      case 0x7B || 0x5B: // { [
        _depth++;
        _last = _open;
      case 0x7D || 0x5D: // } ]
        _depth--;
        _last = _value;
      case 0x3A: // :
        _last = _colon;
      case 0x2C: // ,
        _last = _comma;
      case 0x22: // "
        _startString();
      default:
        if (_depth == 1 && _last == _colon && _currentKey == 'line' && (unit == 0x2D || (unit >= 0x30 && unit <= 0x39))) {
          _number = StringBuffer()..writeCharCode(unit);
        }
        _last = _value;
    }
  }

  static bool _isNumberUnit(int unit) =>
      (unit >= 0x30 && unit <= 0x39) || unit == 0x2D || unit == 0x2B || unit == 0x2E || unit == 0x65 || unit == 0x45;

  void _startString() {
    _inString = true;
    if (_depth != 1) {
      _field = _Field.skip;
    } else if (_last == _open || _last == _comma) {
      _field = _Field.key;
      _keyText.clear();
    } else if (_last == _colon && _currentKey == 'path') {
      _field = _Field.path;
      _pathText.clear();
    } else if (_last == _colon && _currentKey == 'text') {
      _field = _Field.text;
    } else {
      _field = _Field.skip;
    }
  }

  void _stringUnit(int unit) {
    if (_hexLeft > 0) {
      final digit = _hexDigit(unit);
      if (digit < 0) throw const FormatException('bad \\u escape in a string');
      _hex = _hex * 16 + digit;
      if (--_hexLeft == 0) _emit(_hex);
      return;
    }
    if (_escape) {
      _escape = false;
      if (unit == 0x75) {
        _hexLeft = 4;
        _hex = 0;
        return;
      }
      final decoded = switch (unit) {
        0x22 || 0x5C || 0x2F => unit,
        0x62 => 0x08,
        0x66 => 0x0C,
        0x6E => 0x0A,
        0x72 => 0x0D,
        0x74 => 0x09,
        _ => throw FormatException('bad escape "\\${String.fromCharCode(unit)}" in a string'),
      };
      _emit(decoded);
      return;
    }
    if (unit == 0x5C) {
      _escape = true;
    } else if (unit == 0x22) {
      _endString();
    } else {
      _emit(unit);
    }
  }

  static int _hexDigit(int unit) => switch (unit) {
    >= 0x30 && <= 0x39 => unit - 0x30,
    >= 0x41 && <= 0x46 => unit - 0x41 + 10,
    >= 0x61 && <= 0x66 => unit - 0x61 + 10,
    _ => -1,
  };

  /// Writes one UTF-16 code unit, holding a high surrogate until its low half
  /// is known. Lone surrogates pass through, as jsonDecode keeps them.
  void _emit(int unit) {
    final high = _high;
    if (high != null) {
      _high = null;
      if (unit >= 0xDC00 && unit <= 0xDFFF) {
        _write(String.fromCharCodes([high, unit]));
        return;
      }
      _write(String.fromCharCode(high));
    }
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      _high = unit;
      return;
    }
    _write(String.fromCharCode(unit));
  }

  void _write(String text) {
    switch (_field) {
      case _Field.key:
        _keyText.write(text);
      case _Field.path:
        _pathText.write(text);
      case _Field.text:
        _textOut.write(text);
      case _Field.skip || _Field.none:
        break;
    }
  }

  void _endString() {
    final high = _high;
    if (high != null) {
      _high = null;
      _write(String.fromCharCode(high));
    }
    _inString = false;
    switch (_field) {
      case _Field.key:
        _currentKey = _keyText.toString();
        _last = _key;
      case _Field.path:
        _last = _value;
        onPath(_pathText.toString());
      case _Field.text || _Field.skip || _Field.none:
        _last = _value;
    }
    _field = _Field.none;
  }
}
