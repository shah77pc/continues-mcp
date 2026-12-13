/// Finds the hub that serves a project folder.
///
/// A hub started for `<root>` writes `<root>/.uide/hub.json`. Clients walk up
/// from their working directory to the nearest such file whose hub still
/// answers for that folder. `UIDE_URL` skips the walk.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'client.dart' show IdeException;

/// A running hub: where agents connect, where the IDE opens, and what it serves.
final class HubInfo {
  const HubInfo({required this.ws, required this.ui, required this.root, required this.pid});

  /// Agents connect here: `ws://127.0.0.1:<port>/ws`.
  final Uri ws;

  /// The IDE in a browser: `http://127.0.0.1:<port>/`.
  final Uri ui;

  /// Absolute workspace root. Empty when the hub came from `UIDE_URL`.
  final String root;

  /// The hub's process id. 0 when the hub came from `UIDE_URL`.
  final int pid;

  Map<String, Object?> toJson() => {'root': root, 'pid': pid, 'ws': '$ws', 'ui': '$ui'};

  /// Parses a `hub.json` file or a `GET /uide/hub` answer. Null unless every
  /// field is there and both URLs point at this machine: a project folder
  /// must not be able to send agents to another host.
  static HubInfo? tryParse(Object? json) {
    if (json is! Map) return null;
    final root = json['root'], pid = json['pid'], ws = json['ws'], ui = json['ui'];
    if (root is! String || root.isEmpty || pid is! int || ws is! String || ui is! String) return null;
    final wsUri = Uri.tryParse(ws);
    final uiUri = Uri.tryParse(ui);
    if (wsUri == null || wsUri.scheme != 'ws' || !_loopback.contains(wsUri.host)) return null;
    if (uiUri == null || uiUri.scheme != 'http' || !_loopback.contains(uiUri.host)) return null;
    return HubInfo(ws: wsUri, ui: uiUri, root: root, pid: pid);
  }

  @override
  String toString() => '$ui (root $root, pid $pid)';
}

const _loopback = {'127.0.0.1', 'localhost', '::1'};

/// How long a hub gets to answer `GET /uide/hub`.
const hubProbeTimeout = Duration(seconds: 1);

/// The file a hub serving [root] advertises itself in.
File hubFile(String root) => File(p.join(root, '.uide', 'hub.json'));

/// The hub for [from] (default: the current directory).
///
/// 1. `UIDE_URL` in [environment] (default: this process's), as is.
/// 2. Else the nearest `.uide/hub.json` in [from] or a parent whose hub
///    answers `GET /uide/hub` within [hubProbeTimeout] for that folder. Stale
///    files are skipped.
///
/// Throws [IdeException] `no_hub` if neither finds one, `bad_url` if
/// `UIDE_URL` is not a `ws://` or `wss://` URL.
Future<HubInfo> discoverHub({String? from, Map<String, String>? environment}) async {
  final url = (environment ?? Platform.environment)['UIDE_URL']?.trim() ?? '';
  if (url.isNotEmpty) return _fromUrl(url);
  final start = await _realPath(from ?? Directory.current.path);
  for (var dir = start;; dir = p.dirname(dir)) {
    final hub = await liveHub(dir);
    if (hub != null) return hub;
    if (p.dirname(dir) == dir) break;
  }
  throw IdeException('no_hub', 'no hub for $start; start one: run.cmd -Root $start');
}

/// The hub that `<root>/.uide/hub.json` names, if it is running and serves
/// exactly [root]. Null for a missing, unreadable or stale file, and for a
/// file copied in from another folder.
Future<HubInfo?> liveHub(String root) async {
  final HubInfo? advertised;
  try {
    advertised = HubInfo.tryParse(jsonDecode(await hubFile(root).readAsString()));
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
  if (advertised == null) return null;
  final real = await _realPath(root);
  if (!p.equals(advertised.root, real)) return null;
  final live = await probeHub(advertised.ui);
  return live != null && p.equals(live.root, real) ? live : null;
}

/// What the hub at [ui] says it serves, or null if nothing there answers as
/// a hub within [timeout].
Future<HubInfo?> probeHub(Uri ui, {Duration timeout = hubProbeTimeout}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    return await () async {
      final res = await (await client.getUrl(ui.resolve('/uide/hub'))).close();
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }
      return HubInfo.tryParse(jsonDecode(await utf8.decodeStream(res)));
    }().timeout(timeout);
  } catch (_) {
    // Refused, reset, timed out, or not JSON: no hub there.
    return null;
  } finally {
    client.close(force: true);
  }
}

HubInfo _fromUrl(String url) {
  final ws = Uri.tryParse(url);
  if (ws == null || (ws.scheme != 'ws' && ws.scheme != 'wss') || ws.host.isEmpty) {
    throw IdeException('bad_url', 'UIDE_URL must be a ws:// URL such as ws://127.0.0.1:7777/ws, not "$url"');
  }
  final ui = Uri(scheme: ws.scheme == 'wss' ? 'https' : 'http', host: ws.host, port: ws.hasPort ? ws.port : null, path: '/');
  return HubInfo(ws: ws, ui: ui, root: '', pid: 0);
}

/// [dir] made absolute, with symlinks resolved when it exists, the way the
/// hub records its root.
Future<String> _realPath(String dir) async {
  final abs = p.normalize(p.absolute(dir));
  try {
    return await Directory(abs).resolveSymbolicLinks();
  } on FileSystemException {
    return abs;
  }
}
