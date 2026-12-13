/// Ultimate IDE hub: one loopback HTTP server that hosts the web UI and a
/// WebSocket endpoint at `/ws` where agents and IDE windows meet. Each
/// project gets its own hub on its own port.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'discovery.dart';
import 'src/hub.dart';

export 'discovery.dart' show HubInfo;
export 'src/workspace.dart' show IdeError;

/// [UideServer.start] found a live hub already serving the root.
final class HubAlreadyRunning implements Exception {
  HubAlreadyRunning(this.hub);

  final HubInfo hub;

  @override
  String toString() => 'already running: ${hub.ui}';
}

class UideServer {
  UideServer._(this._http, this.hub, this._uiDir, this._advertised)
    : _hosts = {
        for (final h in ['127.0.0.1', 'localhost', '[::1]']) ...['$h:${_http.port}', if (_http.port == 80) h],
      };

  /// Binds to loopback only; nothing outside this machine can connect.
  /// [port] 0 lets the OS pick a free one.
  ///
  /// With [advertise], the hub writes `<root>/.uide/hub.json` so
  /// [discoverHub] finds it, and removes the file on [close]. If that file
  /// already names a live hub for [root], start throws [HubAlreadyRunning]
  /// instead.
  static Future<UideServer> start({required String root, int port = 0, String? uiDir, bool advertise = false}) async {
    if (advertise) {
      final running = await liveHub(root);
      if (running != null) throw HubAlreadyRunning(running);
    }
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    final Hub hub;
    try {
      hub = await Hub.start(root);
    } catch (_) {
      await http.close(force: true);
      rethrow;
    }
    final server = UideServer._(http, hub, uiDir == null ? null : p.canonicalize(uiDir), advertise);
    http.listen(server._onRequest);
    if (advertise) {
      try {
        await server._advertise();
      } catch (_) {
        await server.close();
        rethrow;
      }
    }
    return server;
  }

  final HttpServer _http;
  final Hub hub;
  final String? _uiDir;
  final bool _advertised;

  /// Host headers this server answers. Anything else is DNS rebinding: a
  /// page on another site that resolves its own name to 127.0.0.1.
  final Set<String> _hosts;

  int get port => _http.port;
  String get root => hub.workspace.root;
  Uri get wsUri => Uri.parse('ws://127.0.0.1:$port/ws');
  Uri get uiUri => Uri.parse('http://127.0.0.1:$port/');

  /// What `GET /uide/hub` answers and `hub.json` holds.
  HubInfo get info => HubInfo(ws: wsUri, ui: uiUri, root: root, pid: pid);

  Future<void> close() async {
    if (_advertised) await _unadvertise();
    hub.close();
    await _http.close(force: true);
  }

  /// Writes `hub.json` through a temp file, so a reader never sees half of it.
  Future<void> _advertise() async {
    final file = hubFile(root);
    await file.parent.create(recursive: true);
    final ignore = File(p.join(file.parent.path, '.gitignore'));
    if (!await ignore.exists()) await ignore.writeAsString('*\n');
    final tmp = File('${file.path}.$pid-$port.tmp');
    await tmp.writeAsString(
      jsonEncode({...info.toJson(), 'started': DateTime.now().toUtc().toIso8601String()}),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  /// Deletes `hub.json` unless a newer hub has taken it over.
  Future<void> _unadvertise() async {
    final file = hubFile(root);
    try {
      final named = HubInfo.tryParse(jsonDecode(await file.readAsString()));
      if (named != null && named.pid == pid && named.ws == wsUri) await file.delete();
    } on FileSystemException {
      // Already gone.
    } on FormatException {
      // Not ours to delete.
    }
  }

  Future<void> _onRequest(HttpRequest req) async {
    try {
      if (!_hosts.contains(_single(req.headers, HttpHeaders.hostHeader)?.toLowerCase())) {
        await _refuse(req, HttpStatus.forbidden);
      } else if (req.uri.path == '/ws') {
        await _upgrade(req);
      } else if (req.uri.path == '/uide/hub') {
        await _serveInfo(req);
      } else {
        await _serveStatic(req);
      }
    } catch (e) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {}
    }
  }

  /// The header's value, or null if it is missing or repeated.
  static String? _single(HttpHeaders headers, String name) {
    final values = headers[name];
    return values != null && values.length == 1 ? values.single : null;
  }

  static Future<void> _refuse(HttpRequest req, int status) async {
    req.response.statusCode = status;
    await req.response.close();
  }

  Future<void> _upgrade(HttpRequest req) async {
    // Browsers let any page open a WebSocket to localhost. Only loopback
    // origins (or none, for native agents) may connect.
    final origins = req.headers['origin'];
    if (origins != null && (origins.length != 1 || !_loopbackOrigin(origins.single))) {
      await _refuse(req, HttpStatus.forbidden);
      return;
    }
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      await _refuse(req, HttpStatus.upgradeRequired);
      return;
    }
    // Loopback traffic is cheaper to send than to compress.
    final ws = await WebSocketTransformer.upgrade(req, compression: CompressionOptions.compressionOff);
    unawaited(hub.serve(ws));
  }

  static bool _loopbackOrigin(String origin) {
    final uri = Uri.tryParse(origin);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        (uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1');
  }

  Future<void> _serveInfo(HttpRequest req) async {
    req.response.headers
      ..contentType = ContentType.json
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('x-content-type-options', 'nosniff');
    if (req.method != 'HEAD') req.response.write(jsonEncode(info.toJson()));
    await req.response.close();
  }

  static const _types = {
    '.html': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json',
    '.wasm': 'application/wasm',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.svg': 'image/svg+xml',
    '.ico': 'image/x-icon',
    '.ttf': 'font/ttf',
    '.otf': 'font/otf',
    '.woff2': 'font/woff2',
    '.map': 'application/json',
  };

  Future<void> _serveStatic(HttpRequest req) async {
    final res = req.response;
    final ui = _uiDir;
    final segments = req.uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final unsafe = segments.any((s) => s == '..' || s.contains('\\') || s.contains(':'));
    final file = ui == null || unsafe
        ? null
        : File(p.joinAll([ui, ...(segments.isEmpty ? ['index.html'] : segments)]));
    if (file == null || !p.isWithin(ui!, file.path) || !await file.exists()) {
      res
        ..statusCode = HttpStatus.notFound
        ..write(ui == null ? 'uide: no web UI configured (start with --ui <dir>)' : 'not found');
      await res.close();
      return;
    }
    res.headers
      ..set(HttpHeaders.contentTypeHeader, _types[p.extension(file.path).toLowerCase()] ?? 'application/octet-stream')
      ..set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..set('x-content-type-options', 'nosniff');
    if (req.method != 'HEAD') await res.addStream(file.openRead());
    await res.close();
  }
}
