import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_link/bao_link_io.dart';
import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';
import '../platform/event_log.dart';
import 'link_client_models.dart';

export 'link_client_models.dart';

class LinkClientController extends ChangeNotifier {
  LinkClientController({
    this.storePath,
    LinkNodeBinder? bindNode,
    this.enableLanDiscovery = true,
  }) : _bindNode = bindNode ?? _defaultBind;

  static LinkClientController? current;

  final String? storePath;
  final LinkNodeBinder _bindNode;
  final bool enableLanDiscovery;

  LinkIdentity? _identity;
  LinkNode? _node;
  final List<PairedDesktop> _desktops = [];
  String? _activeDesktopId;

  LinkClientPhase _phase = LinkClientPhase.initializing;
  String? _errorMessage;
  PendingPairing? _pendingPairing;
  bool _pairingModalOpen = false;
  BaoLinkMainMode _mainMode = BaoLinkMainMode.workbench;

  LinkPeer? _peer;
  StreamSubscription<LinkEvent>? _peerEventsSub;
  StreamSubscription<LinkPath>? _pathSub;
  LinkPath _currentPath = LinkPath.none;
  LinkState? _remoteState;
  List<LinkExtension> _remoteExtensions = const [];
  LinkPeer? _extensionsPeer;
  bool _loadingExtensions = false;
  final Map<String, LinkSessionMirror> _mirrors = {};

  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _discoverySub;
  final Map<String, LinkAdvert> _nearby = {};

  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  int _connectGeneration = 0;
  bool _disposed = false;

  String? _geminiQuotaLabel;
  String? _lastGeminiSessionId;
  final Set<String> _followedSessionIds = {};
  final Map<String, String> _sessionModelHints = {};
  bool _refreshingQuota = false;
  bool _syncingWorkspace = false;
  VoidCallback? onManualSyncFiles;

  final StreamController<LinkEvent> _events =
      StreamController<LinkEvent>.broadcast();

  LinkIdentity? get identity => _identity;
  List<PairedDesktop> get desktops => List.unmodifiable(_desktops);
  PairedDesktop? get activeDesktop =>
      _desktops.where((d) => d.id == _activeDesktopId).firstOrNull ??
      _desktops.firstOrNull;
  LinkClientPhase get phase => _phase;
  String? get errorMessage => _errorMessage;
  PendingPairing? get pendingPairing => _pendingPairing;
  bool get pairingModalOpen => _pairingModalOpen;
  BaoLinkMainMode get mainMode => _mainMode;
  LinkPeer? get peer => _peer;
  LinkPath get currentPath => _currentPath;
  LinkState? get remoteState => _remoteState;
  List<LinkExtension> get remoteExtensions => _remoteExtensions;
  String? get quotaSummaryText => _geminiQuotaLabel;
  bool get isRefreshingQuota => _refreshingQuota;
  bool get isSyncingWorkspace => _syncingWorkspace;

  void markSessionFollowed(String sessionId) {
    if (sessionId.isNotEmpty) {
      _followedSessionIds.remove(sessionId);
      _followedSessionIds.add(sessionId);
    }
  }

  void unmarkSessionFollowed(String sessionId) {
    _followedSessionIds.remove(sessionId);
  }

  /// Extracts and caches live Gemini / AI quota text from a `LinkMethods.open`
  /// response or `LinkEvents.session` payload.
  void ingestSessionPayload(Map<String, Object?> map) {
    final sessionId = map['session'] as String?;
    if (map['choices'] case final List<Object?> rawChoices) {
      final hint = _extractModelHint(rawChoices);
      if (sessionId != null && sessionId.isNotEmpty && hint.isNotEmpty) {
        _sessionModelHints[sessionId] = hint;
      }
    }
    if (map['quota'] case final Map<String, Object?> q) {
      final modelHint = sessionId == null ? null : _sessionModelHints[sessionId];
      final parsed = formatRemoteQuotaSummary(q, modelHint: modelHint);
      if (parsed != null && parsed.isGemini) {
        var changed = false;
        if (_geminiQuotaLabel != parsed.text) {
          _geminiQuotaLabel = parsed.text;
          changed = true;
        }
        if (sessionId != null && sessionId.isNotEmpty) {
          _lastGeminiSessionId = sessionId;
        }
        if (changed && !_disposed) {
          notifyListeners();
        }
      }
    }
  }

  /// Runs a manual quota refresh for [sessionId] with visual loading state
  /// so both `ContextUsagePanel` and `LinkConnectionBar` animate smoothly.
  Future<void> runSessionQuotaRefresh(String sessionId) async {
    if (_refreshingQuota || _disposed || sessionId.isEmpty) return;
    final p = _peer;
    if (p == null || p.isClosed) return;
    _refreshingQuota = true;
    notifyListeners();
    try {
      await Future.wait<Object?>([
        p
            .call(
              LinkMethods.quota,
              {'session': sessionId},
              const Duration(seconds: 8),
            )
            .catchError((Object _) => null),
        Future<void>.delayed(const Duration(milliseconds: 550)),
      ]);
    } finally {
      _refreshingQuota = false;
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  /// Loads remote host skills/extensions once per connected peer so the
  /// chat composer's `/` slash menu can offer remote skills alongside
  /// built-in slash commands.
  Future<void> ensureRemoteExtensionsLoaded() async {
    final p = _peer;
    if (p == null || p.isClosed || _disposed) return;
    if (identical(_extensionsPeer, p) || _loadingExtensions) return;
    _loadingExtensions = true;
    try {
      final raw = await p.call(LinkMethods.extensions, const {}).timeout(
        const Duration(seconds: 8),
      );
      if (_disposed || !identical(_peer, p)) return;
      final list = <LinkExtension>[];
      if (raw case {'items': final List<Object?> items}) {
        for (final entry in items) {
          if (entry is Map<String, Object?>) {
            final ext = LinkExtension.fromJson(entry);
            if (ext.name.isNotEmpty) list.add(ext);
          }
        }
      }
      _extensionsPeer = p;
      _remoteExtensions = List.unmodifiable(list);
      notifyListeners();
    } on Object {
      // Optional on older hosts; built-in slash commands remain available.
    } finally {
      _loadingExtensions = false;
    }
  }

  /// Explicitly user-triggered manual quota refresh for the currently followed
  /// session (aligned with official manual refresh behavior; never polled).
  Future<void> refreshRemoteQuota() async {
    final p = _peer;
    if (p == null || p.isClosed || _disposed || _refreshingQuota) return;
    final targetId = (_lastGeminiSessionId != null &&
            _followedSessionIds.contains(_lastGeminiSessionId))
        ? _lastGeminiSessionId
        : (_followedSessionIds.lastOrNull ?? _lastGeminiSessionId);
    if (targetId == null || targetId.isEmpty) return;
    await runSessionQuotaRefresh(targetId);
  }

  /// Explicitly user-triggered workspace sync: refreshes remote `LinkState`,
  /// notifies open file explorer watchers, and triggers manual quota refresh.
  Future<void> syncWorkspaceNow({
    Future<void> Function()? onWorkspaceRefresh,
  }) async {
    if (_syncingWorkspace || _disposed) return;
    final p = _peer;
    if (p == null || p.isClosed) return;
    _syncingWorkspace = true;
    notifyListeners();
    try {
      await Future.wait<Object?>([
        () async {
          try {
            final raw = await p.call(
              LinkMethods.state,
              const {},
              const Duration(seconds: 8),
            );
            if (raw is Map<String, Object?> && !_disposed) {
              _remoteState = LinkState.fromJson(raw);
              _events.add(LinkEvent(LinkEvents.state, raw));
            }
          } on Object {
            // Keep existing state if call failed.
          }
          onManualSyncFiles?.call();
          if (onWorkspaceRefresh != null) {
            await onWorkspaceRefresh().catchError((Object _) {});
          }
        }(),
        refreshRemoteQuota(),
        Future<void>.delayed(const Duration(milliseconds: 550)),
      ]);
    } finally {
      _syncingWorkspace = false;
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  static String _extractModelHint(List<Object?> rawChoices) {
    for (final c in rawChoices) {
      if (c is! Map) continue;
      if (c['kind'] != 'model') continue;
      final selected = (c['selected'] as String? ?? '').trim();
      final opts = c['options'];
      if (opts is List) {
        for (final o in opts) {
          if (o is Map && o['id'] == selected) {
            final label = (o['label'] as String? ?? '').trim();
            final group = (o['group'] as String? ?? '').trim();
            return '$selected $label $group'.trim();
          }
        }
      }
      return selected;
    }
    return '';
  }

  /// Formats a `LinkSessionUpdate.quota` map into a compact single-line summary
  /// such as `Gemini 5h 86%` or `Gemini Pro 84% / Flash 98%`.
  static ({String text, bool isGemini})? formatRemoteQuotaSummary(
    Map<String, Object?> q, {
    String? modelHint,
  }) {
    final rawProvider = (q['provider'] as String? ?? '').trim();
    final providerLower = rawProvider.toLowerCase();
    final hintLower = (modelHint ?? '').toLowerCase();
    final isClaudeOrOtherProvider =
        providerLower.contains('claude') ||
        providerLower.contains('anthropic') ||
        providerLower.contains('codex') ||
        providerLower.contains('openai');
    final combined = '$providerLower $hintLower';
    final isGemini =
        !isClaudeOrOtherProvider &&
        (combined.contains('gemini') ||
            combined.contains('antigravity') ||
            combined.contains('google') ||
            combined.contains('cloud code'));
    if (!isGemini) return null;

    final rawAccounts = q['accounts'];
    Map<Object?, Object?>? activeAcc;
    if (rawAccounts is List) {
      for (final a in rawAccounts) {
        if (a is Map && a['current'] == true && a['off'] != true) {
          activeAcc = a;
          break;
        }
      }
      if (activeAcc == null) {
        for (final a in rawAccounts) {
          if (a is Map &&
              a['off'] != true &&
              (a['windows'] is List) &&
              (a['windows'] as List).isNotEmpty) {
            activeAcc = a;
            break;
          }
        }
      }
      if (activeAcc == null) {
        for (final a in rawAccounts) {
          if (a is Map && a['off'] != true) {
            activeAcc = a;
            break;
          }
        }
      }
    }

    final prefix = isGemini
        ? 'Gemini'
        : (rawProvider.isEmpty ? '额度' : rawProvider);

    final pieces = <String>[];
    final rawWindows = activeAcc?['windows'];
    if (rawWindows is List) {
      for (final w in rawWindows) {
        if (w is! Map) continue;
        final leftNum = w['left'] as num?;
        if (leftNum == null) continue;
        final left = leftNum.round().clamp(0, 100);
        var wName = (w['name'] as String? ?? '').trim();
        final lowerW = wName.toLowerCase();
        if (lowerW.contains('claude') ||
            lowerW.contains('anthropic') ||
            lowerW.contains('opus') ||
            lowerW.contains('sonnet') ||
            lowerW.contains('haiku') ||
            lowerW.contains('codex') ||
            lowerW.contains('openai') ||
            lowerW.contains('gpt')) {
          continue;
        }
        if (lowerW == 'gemini') {
          wName = '';
        } else if (lowerW.startsWith('gemini ')) {
          wName = wName.substring(7).trim();
        }
        final mins = (w['minutes'] as num?)?.toInt();
        final span = switch (mins) {
          null => '',
          300 => '5h',
          1440 => '1d',
          10080 => '7d',
          >= 1440 when mins % 1440 == 0 => '${mins ~/ 1440}d',
          >= 60 => '${(mins / 60).round()}h',
          _ => '${mins}m',
        };
        final parts = <String>[
          if (wName.isNotEmpty) wName,
          if (span.isNotEmpty && !wName.toLowerCase().contains(span)) span,
          '$left%',
        ];
        pieces.add(parts.join(' '));
      }
    }

    if (pieces.isNotEmpty) {
      return (text: '$prefix ${pieces.join(' / ')}', isGemini: isGemini);
    }

    final untilMs =
        (q['back'] as num?)?.toInt() ??
        (activeAcc?['until'] as num?)?.toInt();
    if (untilMs != null) {
      final dt = DateTime.fromMillisecondsSinceEpoch(untilMs).toLocal();
      if (dt.isAfter(DateTime.now())) {
        final hh = dt.hour.toString().padLeft(2, '0');
        final mm = dt.minute.toString().padLeft(2, '0');
        return (text: '$prefix 0% ($hh:$mm恢复)', isGemini: isGemini);
      }
    }
    return null;
  }
  List<LinkAdvert> get nearby => _nearby.values.toList()
    ..sort((a, b) {
      if (a.pairing != b.pairing) return a.pairing ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  Stream<LinkEvent> get events => _events.stream;

  bool get isConnected => phase == LinkClientPhase.connected && peer != null;
  bool get hasPairedDesktop => _desktops.isNotEmpty;

  /// Remote Screen Direct Control is strictly available only when connected on
  /// the same Wi-Fi / local network ([LinkPathKind.lan]).
  bool get canUseRemoteScreen =>
      isConnected && currentPath.kind == LinkPathKind.lan;

  LinkSessionMirror mirrorFor(String desktopId) =>
      _mirrors.putIfAbsent(desktopId, LinkSessionMirror.new);

  void setMainMode(BaoLinkMainMode mode) {
    if (mode == BaoLinkMainMode.remoteScreen && !canUseRemoteScreen) {
      return;
    }
    if (_mainMode == mode) return;
    _mainMode = mode;
    notifyListeners();
  }

  void _enforceSameWifiModeGuard() {
    if (_mainMode == BaoLinkMainMode.remoteScreen && !canUseRemoteScreen) {
      _mainMode = BaoLinkMainMode.workbench;
    }
  }

  void openPairingModal() {
    if (_pairingModalOpen) return;
    _pairingModalOpen = true;
    unawaited(refreshDiscovery());
    notifyListeners();
  }

  void closePairingModal() {
    if (!_pairingModalOpen) return;
    _pairingModalOpen = false;
    notifyListeners();
  }

  static Future<LinkNode> _defaultBind(
    LinkIdentity identity,
    List<String> relays,
  ) {
    IrohLinkNode.onLog ??= (line) => appEvent('iroh-client', line);
    return IrohLinkNode.bind(
      identity: identity,
      relays: relays,
      port: 0,
      accept: false,
      portmap: false,
    );
  }

  File get _storeFile => File(
    storePath ?? p.join(DataDirectory.current.stateDir, 'baolink_hosts.json'),
  );

  Future<void> start() async {
    await _loadStore();
    final id = _identity ??= LinkIdentity.generate();
    await _saveStore();

    try {
      _node = await _bindNode(id, linkRelays());
    } on Object catch (error) {
      _phase = LinkClientPhase.error;
      _errorMessage = '初始化 QUIC 网络节点失败: $error';
      notifyListeners();
      return;
    }

    if (enableLanDiscovery) {
      unawaited(_startDiscovery());
    }

    if (_desktops.isEmpty) {
      _phase = LinkClientPhase.unpaired;
      notifyListeners();
    } else {
      _activeDesktopId ??= _desktops.first.id;
      unawaited(_connectActive());
    }
  }

  Future<void> _loadStore() async {
    try {
      final file = _storeFile;
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, Object?>) return;
      if (decoded['identity'] case final Map<String, Object?> idMap) {
        _identity = LinkIdentity.fromJson(idMap);
      }
      _activeDesktopId = decoded['activeDesktopId'] as String?;
      _desktops.clear();
      for (final raw in (decoded['desktops'] as List?) ?? const []) {
        if (raw is Map<String, Object?>) {
          try {
            _desktops.add(PairedDesktop.fromJson(raw));
          } on Object {
            // Ignore malformed entry.
          }
        }
      }
    } on Object {
      // Ignore corrupt store.
    }
  }

  Future<void> _saveStore() async {
    try {
      final file = _storeFile;
      await file.parent.create(recursive: true);
      final payload = <String, Object?>{
        if (_identity case final id?) 'identity': id.toJson(),
        'activeDesktopId': ?_activeDesktopId,
        'desktops': [for (final d in _desktops) d.toJson()],
      };
      await writeFileAtomically(
        file,
        '${const JsonEncoder.withIndent('  ').convert(payload)}\n',
      );
      if (!Platform.isWindows) {
        await Process.run('chmod', ['600', file.path]).catchError(
          (Object _) => ProcessResult(0, 1, '', ''),
        );
      }
    } on Object catch (error) {
      debugPrint('Failed saving baolink_hosts.json: $error');
    }
  }

  Future<void> refreshDiscovery() async {
    if (!enableLanDiscovery || _disposed) return;
    await _stopDiscovery();
    await _startDiscovery();
  }

  Future<void> _startDiscovery() async {
    try {
      final discovery = BonsoirDiscovery(
        type: LinkDiscovery.type,
        printLogs: false,
      );
      await discovery.initialize();
      if (_disposed) {
        await discovery.stop();
        return;
      }
      _discovery = discovery;
      _discoverySub = discovery.eventStream?.listen((event) {
        switch (event) {
          case BonsoirDiscoveryServiceFoundEvent(:final service):
            service.resolve(discovery.serviceResolver);
          case BonsoirDiscoveryServiceResolvedEvent(:final service):
            unawaited(_handleResolvedService(service));
          case BonsoirDiscoveryServiceUpdatedEvent(:final service):
            unawaited(_handleResolvedService(service));
          case BonsoirDiscoveryServiceLostEvent(:final service):
            _nearby.removeWhere((_, adv) => adv.name == service.name);
            notifyListeners();
          default:
            break;
        }
      });
      await discovery.start();
    } on Object catch (error) {
      debugPrint('LAN mDNS discovery unavailable: $error');
    }
  }

  Future<void> _handleResolvedService(BonsoirService service) async {
    final addresses = <String>[];
    for (final rawAddr in service.hostAddresses) {
      final clean = rawAddr.split('%').first.trim();
      if (clean.isNotEmpty && InternetAddress.tryParse(clean) != null) {
        addresses.add(clean);
      }
    }
    final host = service.hostname;
    if (addresses.isEmpty && host != null && host.isNotEmpty) {
      final cleanHost = host.endsWith('.')
          ? host.substring(0, host.length - 1)
          : host;
      final parsedIp = InternetAddress.tryParse(cleanHost);
      if (parsedIp != null) {
        addresses.add(parsedIp.address);
      } else {
        try {
          final lookedUp = await InternetAddress.lookup(
            cleanHost,
          ).timeout(const Duration(seconds: 2));
          for (final ip in lookedUp) {
            addresses.add(ip.address);
          }
        } on Object {
          addresses.add(cleanHost);
        }
      }
    }
    final advert = LinkAdvert.parse(
      name: service.name,
      port: service.port,
      attributes: service.attributes,
      addresses: addresses,
    );
    if (advert == null || _disposed) return;

    final prev = _nearby[advert.id];
    _nearby[advert.id] = advert;

    final idx = _desktops.indexWhere((d) => d.id == advert.id);
    if (idx >= 0 && advert.addrs.isNotEmpty) {
      final existing = _desktops[idx];
      final mergedAddrs = <String>{...advert.addrs, ...existing.addrs}.toList();
      if (!listEquals(mergedAddrs, existing.addrs)) {
        _desktops[idx] = existing.copyWith(addrs: mergedAddrs);
        unawaited(_saveStore());
      }
      if (_activeDesktopId == advert.id &&
          (_phase == LinkClientPhase.reconnecting ||
              _phase == LinkClientPhase.error)) {
        reconnectNow();
      }
    }
    if (prev == null || !prev.sameAs(advert)) {
      notifyListeners();
    }
  }

  Future<void> _stopDiscovery() async {
    await _discoverySub?.cancel();
    _discoverySub = null;
    final disc = _discovery;
    _discovery = null;
    if (disc != null) {
      try {
        await disc.stop();
      } on Object {
        // Ignore.
      }
    }
  }

  static Future<(String name, String system)> _clientIdentityMeta() async {
    var host = Platform.localHostname;
    if (host.endsWith('.local')) {
      host = host.substring(0, host.length - '.local'.length);
    }
    final name = 'BaoLink ($host)';
    final os = Platform.isWindows
        ? 'Windows'
        : Platform.isMacOS
        ? 'macOS'
        : 'Linux';
    return (name, '$os Desktop');
  }

  Future<void> pairWithOffer(String rawText) async {
    final text = rawText.trim();
    final PairingOffer offer;
    try {
      offer = PairingOffer.parse(text);
    } on PairingVersionException catch (e) {
      _errorMessage = e.older
          ? '被控端 BaoCode 版本过旧 (v${e.version})，请先升级被控端'
          : '配对码协议版本较新 (v${e.version})';
      notifyListeners();
      return;
    } on FormatException {
      _errorMessage =
          '无效的配对链接，请在被控电脑「设置 → 手机连接 → 配对设备」复制 baocode://pair?d=...';
      notifyListeners();
      return;
    }

    if (offer.expiredAt(DateTime.now())) {
      _errorMessage = '该配对链接已过期，请在被控电脑重新生成并复制';
      notifyListeners();
      return;
    }

    await _beginPairing(
      desktopKey: offer.key,
      address: offer.address,
      fallbackName: offer.name,
      direct: offer.direct,
      token: encodeKey(offer.token),
      requestApproval: false,
    );
  }

  Future<void> pairWithNearby(LinkAdvert advert) async {
    final address = LinkAddress(
      advert.id,
      relays: defaultLinkRelays,
      addrs: advert.addrs,
    );
    await _beginPairing(
      desktopKey: advert.key,
      address: address,
      fallbackName: advert.name,
      direct: false,
      token: null,
      requestApproval: true,
    );
  }

  Future<void> pairWithDirectHost({
    required String hostPort,
    required String publicKeyText,
  }) async {
    final cleanAddr = hostPort.trim();
    final cleanKeyText = publicKeyText.trim();
    Uint8List? key = keyOfDeviceId(cleanKeyText.toLowerCase());
    if (key == null) {
      try {
        final decoded = decodeKey(cleanKeyText);
        if (decoded.length == 32) key = decoded;
      } on Object {
        key = null;
      }
    }
    if (cleanAddr.isEmpty || key == null) {
      _errorMessage = '请输入有效的 IP:端口（如 192.168.1.10:47100）和 64 位设备公钥 ID';
      notifyListeners();
      return;
    }
    final address = LinkAddress(
      deviceIdOf(key),
      relays: defaultLinkRelays,
      addrs: [cleanAddr],
    );
    await _beginPairing(
      desktopKey: key,
      address: address,
      fallbackName: cleanAddr,
      direct: false,
      token: null,
      requestApproval: true,
    );
  }

  Future<void> _beginPairing({
    required Uint8List desktopKey,
    required LinkAddress address,
    required String fallbackName,
    required bool direct,
    required String? token,
    required bool requestApproval,
  }) async {
    final node = _node;
    final id = _identity;
    if (node == null || id == null) return;

    await cancelPairing();
    _errorMessage = null;
    _phase = LinkClientPhase.pairing;
    notifyListeners();

    LinkConnection? conn;
    LinkPeer? peer;
    try {
      conn = await node.connect(address, timeout: const Duration(seconds: 15));
      final mirror = mirrorFor(address.id);
      peer = await LinkPeer.connect(conn, mirror: mirror);
      final (clientName, clientSystem) = await _clientIdentityMeta();
      final reply = await peer.call(LinkMethods.hello, {
        'name': clientName,
        'system': clientSystem,
        'token': ?token,
        if (requestApproval) 'request': true,
      });

      final replyMap = reply is Map<String, Object?>
          ? reply
          : const <String, Object?>{};
      final device = replyMap['device'] is Map<String, Object?>
          ? DeviceInfo.fromJson(replyMap['device']! as Map<String, Object?>)
          : DeviceInfo(name: fallbackName, kind: 'linux', system: '');

      if (replyMap['pairing'] != true) {
        await _finalizePairedDesktop(
          desktopKey: desktopKey,
          device: device,
          fallbackRelays: address.relays,
          fallbackAddrs: address.addrs,
          fallbackDirect: direct,
          connectedPeer: peer,
        );
        return;
      }

      final digits = safetyCode(desktopKey, id.publicKey);
      final needsApproval = replyMap['approval'] == true || requestApproval;
      final pending = PendingPairing(
        desktopKey: desktopKey,
        device: device,
        peer: peer,
        safetyDigits: digits,
        requiresHostApproval: needsApproval,
        fallbackRelays: address.relays,
        fallbackAddrs: address.addrs,
        fallbackDirect: direct,
      );
      _pendingPairing = pending;
      notifyListeners();

      if (needsApproval) {
        unawaited(confirmPairing());
      }
    } on LinkRemoteException catch (error) {
      await peer?.close();
      conn?.close();
      _phase = _desktops.isEmpty
          ? LinkClientPhase.unpaired
          : (_peer != null ? LinkClientPhase.connected : LinkClientPhase.error);
      _errorMessage = _friendlyLinkError(error);
      notifyListeners();
    } on Object catch (error) {
      await peer?.close();
      conn?.close();
      _phase = _desktops.isEmpty
          ? LinkClientPhase.unpaired
          : (_peer != null ? LinkClientPhase.connected : LinkClientPhase.error);
      _errorMessage = '连接被控电脑失败: $error';
      notifyListeners();
    }
  }

  Future<void> confirmPairing() async {
    final pending = _pendingPairing;
    if (pending == null || pending.confirming) return;
    pending.confirming = true;
    pending.error = null;
    notifyListeners();

    try {
      await pending.peer.call(
        LinkMethods.confirm,
        const {},
        pending.requiresHostApproval
            ? const Duration(seconds: 120)
            : const Duration(seconds: 20),
      );
      if (!identical(_pendingPairing, pending)) return;
      _pendingPairing = null;
      await _finalizePairedDesktop(
        desktopKey: pending.desktopKey,
        device: pending.device,
        fallbackRelays: pending.fallbackRelays,
        fallbackAddrs: pending.fallbackAddrs,
        fallbackDirect: pending.fallbackDirect,
        connectedPeer: pending.peer,
      );
    } on LinkRemoteException catch (error) {
      if (!identical(_pendingPairing, pending)) return;
      pending.confirming = false;
      pending.error = _friendlyLinkError(error);
      if (error.code == LinkErrors.rejected ||
          error.code == LinkErrors.badToken) {
        await cancelPairing(keepError: pending.error);
      } else {
        notifyListeners();
      }
    } on Object catch (error) {
      if (!identical(_pendingPairing, pending)) return;
      pending.confirming = false;
      pending.error = '确认配对失败: $error';
      notifyListeners();
    }
  }

  Future<void> cancelPairing({String? keepError}) async {
    final pending = _pendingPairing;
    _pendingPairing = null;
    if (pending != null) {
      await pending.peer.close();
    }
    _errorMessage = keepError;
    if (_peer != null && !_peer!.isClosed) {
      _phase = LinkClientPhase.connected;
    } else if (_desktops.isEmpty) {
      _phase = LinkClientPhase.unpaired;
    } else {
      _phase = LinkClientPhase.reconnecting;
      _scheduleReconnect();
    }
    notifyListeners();
  }

  Future<void> _finalizePairedDesktop({
    required Uint8List desktopKey,
    required DeviceInfo device,
    required List<String> fallbackRelays,
    required List<String> fallbackAddrs,
    required bool fallbackDirect,
    required LinkPeer connectedPeer,
  }) async {
    final now = DateTime.now();
    final id = deviceIdOf(desktopKey);
    final mergedAddrs = <String>{...device.addrs, ...fallbackAddrs}.toList();
    final mergedRelays = device.direct
        ? const <String>[]
        : (device.relays.isNotEmpty ? device.relays : fallbackRelays);
    final entry = PairedDesktop(
      key: desktopKey,
      name: device.name.isEmpty ? 'BaoCode Desktop' : device.name,
      kind: device.kind,
      system: device.system,
      laptop: device.laptop,
      relays: mergedRelays,
      addrs: mergedAddrs,
      direct: device.direct || fallbackDirect,
      pairedAt: _desktops.where((d) => d.id == id).firstOrNull?.pairedAt ?? now,
      lastSeen: now,
    );
    _desktops.removeWhere((d) => d.id == id);
    _desktops.insert(0, entry);
    _activeDesktopId = id;
    _pairingModalOpen = false;
    await _saveStore();

    _connectGeneration++;
    _reconnectTimer?.cancel();
    await _detachCurrentPeer();
    await _activatePeer(entry, connectedPeer, _connectGeneration);
  }

  Future<void> updateDesktopEndpoint(
    String id, {
    String? name,
    List<String>? addrs,
    bool? direct,
  }) async {
    final idx = _desktops.indexWhere((d) => d.id == id);
    if (idx < 0) return;
    final prev = _desktops[idx];
    final updated = prev.copyWith(
      name: name,
      addrs: addrs,
      direct: direct,
    );
    _desktops[idx] = updated;
    await _saveStore();
    notifyListeners();
  }

  Future<void> selectDesktop(String id) async {
    if (_activeDesktopId == id && isConnected) {
      _pairingModalOpen = false;
      notifyListeners();
      return;
    }
    final target = _desktops.where((d) => d.id == id).firstOrNull;
    if (target == null) return;
    _activeDesktopId = id;
    _pairingModalOpen = false;
    _remoteState = null;
    _remoteExtensions = const [];
    _extensionsPeer = null;
    _geminiQuotaLabel = null;
    _lastGeminiSessionId = null;
    _followedSessionIds.clear();
    await _saveStore();
    reconnectNow();
  }

  Future<void> unpairDesktop(String id) async {
    if (_activeDesktopId == id && _peer != null && !_peer!.isClosed) {
      try {
        await _peer!.call(
          LinkMethods.unpair,
          const {},
          const Duration(seconds: 3),
        );
      } on Object {
        // Ignore.
      }
      await _detachCurrentPeer();
    }
    _desktops.removeWhere((d) => d.id == id);
    _mirrors.remove(id);
    if (_activeDesktopId == id) {
      _activeDesktopId = _desktops.firstOrNull?.id;
      _remoteState = null;
    }
    await _saveStore();
    if (_desktops.isEmpty) {
      _reconnectTimer?.cancel();
      _phase = LinkClientPhase.unpaired;
      notifyListeners();
    } else {
      reconnectNow();
    }
  }

  void reconnectNow() {
    _reconnectTimer?.cancel();
    _reconnectAttempt = 0;
    unawaited(_connectActive());
  }

  Future<void> _connectActive() async {
    final target = activeDesktop;
    final node = _node;
    if (target == null || node == null || _disposed) {
      if (target == null) {
        _phase = LinkClientPhase.unpaired;
        notifyListeners();
      }
      return;
    }

    final gen = ++_connectGeneration;
    _reconnectTimer?.cancel();
    await _detachCurrentPeer();

    _phase = _reconnectAttempt == 0
        ? LinkClientPhase.connecting
        : LinkClientPhase.reconnecting;
    _errorMessage = null;
    notifyListeners();

    final advert = _nearby[target.id];
    final dialAddrs = <String>{...?advert?.addrs, ...target.addrs}.toList();
    final dialAddress = target.address.copyWith(addrs: dialAddrs);

    LinkConnection? conn;
    LinkPeer? peer;
    try {
      conn = await node.connect(
        dialAddress,
        timeout: const Duration(seconds: 12),
      );
      if (gen != _connectGeneration || _disposed) {
        conn.close();
        return;
      }
      peer = await LinkPeer.connect(conn, mirror: mirrorFor(target.id));
      final (clientName, clientSystem) = await _clientIdentityMeta();
      final reply = await peer.call(LinkMethods.hello, {
        'name': clientName,
        'system': clientSystem,
      });
      if (gen != _connectGeneration || _disposed) {
        await peer.close();
        return;
      }
      if (reply case {'pairing': true}) {
        throw const LinkRemoteException(LinkErrors.unpaired, '需要重新配对');
      }
      DeviceInfo? updatedDevice;
      if (reply case {'device': final Map<String, Object?> devMap}) {
        updatedDevice = DeviceInfo.fromJson(devMap);
      }
      var refreshed = target.copyWith(lastSeen: DateTime.now());
      if (updatedDevice != null) {
        refreshed = refreshed.copyWith(
          name: updatedDevice.name.isNotEmpty ? updatedDevice.name : null,
          kind: updatedDevice.kind,
          system: updatedDevice.system,
          laptop: updatedDevice.laptop,
          relays: updatedDevice.direct
              ? const []
              : (updatedDevice.relays.isNotEmpty ? updatedDevice.relays : null),
          addrs: <String>{...updatedDevice.addrs, ...dialAddrs}.toList(),
          direct: updatedDevice.direct,
        );
      }
      final idx = _desktops.indexWhere((d) => d.id == refreshed.id);
      if (idx >= 0) _desktops[idx] = refreshed;
      unawaited(_saveStore());

      await _activatePeer(refreshed, peer, gen);
    } on LinkRemoteException catch (error) {
      await peer?.close();
      conn?.close();
      if (gen != _connectGeneration || _disposed) return;
      if (error.code == LinkErrors.unpaired) {
        _phase = LinkClientPhase.error;
        _errorMessage = '被控电脑已取消与本机的配对，请重新配对';
        notifyListeners();
        return;
      }
      _errorMessage = _friendlyLinkError(error);
      _scheduleReconnect();
    } on Object catch (error) {
      await peer?.close();
      conn?.close();
      if (gen != _connectGeneration || _disposed) return;
      _errorMessage = '$error';
      _scheduleReconnect();
    }
  }

  Future<void> _activatePeer(
    PairedDesktop desktop,
    LinkPeer peer,
    int generation,
  ) async {
    _peer = peer;
    _reconnectAttempt = 0;
    _phase = LinkClientPhase.connected;
    _errorMessage = null;
    _currentPath = await peer.connection.path();
    _enforceSameWifiModeGuard();

    _pathSub = peer.connection.paths.listen((path) {
      if (generation != _connectGeneration || _disposed) return;
      _currentPath = path;
      _enforceSameWifiModeGuard();
      notifyListeners();
    });

    _peerEventsSub = peer.events.listen((event) {
      if (generation != _connectGeneration || _disposed) return;
      if (event.name == LinkEvents.unpaired) {
        unawaited(_handleRemoteUnpaired(desktop.id));
        return;
      }
      if (event.name == LinkEvents.state &&
          event.data is Map<String, Object?>) {
        _remoteState = LinkState.fromJson(event.data! as Map<String, Object?>);
        notifyListeners();
      } else if (event.name == LinkEvents.session &&
          event.data is Map<String, Object?>) {
        ingestSessionPayload(event.data! as Map<String, Object?>);
      }
      if (!_events.isClosed) _events.add(event);
    });

    unawaited(
      peer.done.then((_) {
        if (generation != _connectGeneration || _disposed) return;
        _currentPath = LinkPath.none;
        _peer = null;
        _enforceSameWifiModeGuard();
        _scheduleReconnect();
      }),
    );

    notifyListeners();

    try {
      final rawState = await peer.call(LinkMethods.state);
      if (generation != _connectGeneration || _disposed) return;
      if (rawState is Map<String, Object?>) {
        _remoteState = LinkState.fromJson(rawState);
        notifyListeners();
        if (!_events.isClosed) {
          _events.add(LinkEvent(LinkEvents.state, rawState));
        }
      }
    } on Object catch (error) {
      debugPrint('Initial LinkMethods.state failed: $error');
    }
  }

  Future<void> _handleRemoteUnpaired(String id) async {
    await _detachCurrentPeer();
    _desktops.removeWhere((d) => d.id == id);
    _mirrors.remove(id);
    _activeDesktopId = _desktops.firstOrNull?.id;
    _remoteState = null;
    await _saveStore();
    if (_desktops.isEmpty) {
      _phase = LinkClientPhase.unpaired;
      _errorMessage = '被控电脑已移除此设备配对';
      notifyListeners();
    } else {
      reconnectNow();
    }
  }

  void _scheduleReconnect() {
    if (_disposed || _desktops.isEmpty) return;
    _reconnectTimer?.cancel();
    _phase = LinkClientPhase.reconnecting;
    _enforceSameWifiModeGuard();
    final seconds = switch (_reconnectAttempt++) {
      0 => 1,
      1 => 2,
      2 => 4,
      _ => 8,
    };
    notifyListeners();
    _reconnectTimer = Timer(Duration(seconds: seconds), () {
      if (!_disposed) unawaited(_connectActive());
    });
  }

  Future<void> _detachCurrentPeer() async {
    _followedSessionIds.clear();
    await _pathSub?.cancel();
    _pathSub = null;
    await _peerEventsSub?.cancel();
    _peerEventsSub = null;
    final old = _peer;
    _peer = null;
    _currentPath = LinkPath.none;
    _enforceSameWifiModeGuard();
    if (old != null && !old.isClosed) {
      await old.close();
    }
  }

  static String _friendlyLinkError(LinkRemoteException error) =>
      switch (error.code) {
        LinkErrors.notPairing =>
          '被控电脑当前未处于配对模式：请先在被控电脑打开「设置 → 手机连接 → 配对设备」二维码弹窗',
        LinkErrors.badToken => '配对码无效或已过期，请在被控电脑重新复制配对链接',
        LinkErrors.rejected => '被控电脑拒绝了配对请求',
        LinkErrors.busy => '被控电脑正在与另一台设备配对，请稍后再试',
        LinkErrors.unpaired => '尚未与被控电脑配对或已被解除绑定',
        _ => '${error.code}: ${error.message}',
      };

  @override
  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    unawaited(_stopDiscovery());
    unawaited(_detachCurrentPeer());
    unawaited(_pendingPairing?.peer.close());
    unawaited(_node?.close());
    unawaited(_events.close());
    super.dispose();
  }
}
