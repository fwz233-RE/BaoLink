import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_link/bao_link.dart';
import 'package:bao_screen/bao_screen.dart';
import 'package:flutter/gestures.dart' as gestures;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';
import 'link_mic_streamer.dart';

/// Embedded desktop-to-desktop H.264 Remote Screen Viewer & HID Controller
/// speaking `bao_screen` over `LinkPeer.openChannel('screenStream')`.
/// Normalized window layer in top-to-bottom Win32 Z-order on a remote monitor.
class WeChatWindowLayer {
  const WeChatWindowLayer({required this.isWeChat, required this.rect});

  final bool isWeChat;
  final Rect rect;
}

/// Per-monitor Z-ordered window layers reported by `WeChatBoundsSync` on Windows.
class WeChatMonitorSnapshot {
  const WeChatMonitorSnapshot({
    required this.primary,
    required this.width,
    required this.height,
    required this.layers,
  });

  final bool primary;
  final int width;
  final int height;
  final List<WeChatWindowLayer> layers;
}

/// Live WeChat window geometry & foreground snapshot used to prevent remote
/// synthetic `SendInput` clicks/keys from hitting PC WeChat and triggering
/// anti-automation session kickouts.
class WeChatGuardSnapshot {
  const WeChatGuardSnapshot({
    required this.foregroundWeChat,
    required this.monitors,
    required this.receivedAt,
    this.remoteMicActive = false,
    this.remoteMicSwitched = false,
  });

  final bool foregroundWeChat;
  final List<WeChatMonitorSnapshot> monitors;
  final DateTime receivedAt;
  final bool remoteMicActive;
  final bool remoteMicSwitched;

  bool isFresh(DateTime now) =>
      now.difference(receivedAt) <= const Duration(seconds: 6);

  static WeChatGuardSnapshot? tryParseJsonLine(
    String line, {
    DateTime? receivedAt,
  }) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;
    try {
      final raw = jsonDecode(trimmed);
      if (raw is! Map) return null;
      final fg = raw['fg'] == true;
      final monsRaw = raw['mons'];
      final monitors = <WeChatMonitorSnapshot>[];
      if (monsRaw is List) {
        for (final m in monsRaw) {
          if (m is! Map) continue;
          final primary = m['p'] == true;
          final w = (m['w'] as num?)?.toInt() ?? 0;
          final h = (m['h'] as num?)?.toInt() ?? 0;
          final layers = <WeChatWindowLayer>[];
          if (m['layers'] case final List rawLayers) {
            for (final l in rawLayers) {
              if (l is! Map) continue;
              final wx = l['wx'] == true;
              final left = (l['l'] as num?)?.toDouble() ?? 0.0;
              final top = (l['t'] as num?)?.toDouble() ?? 0.0;
              final right = (l['r'] as num?)?.toDouble() ?? 0.0;
              final bottom = (l['b'] as num?)?.toDouble() ?? 0.0;
              if (right > left && bottom > top) {
                layers.add(
                  WeChatWindowLayer(
                    isWeChat: wx,
                    rect: Rect.fromLTRB(left, top, right, bottom),
                  ),
                );
              }
            }
          }
          monitors.add(
            WeChatMonitorSnapshot(
              primary: primary,
              width: w,
              height: h,
              layers: layers,
            ),
          );
        }
      }
      final micMap = raw['mic'];
      final remoteMicActive = micMap is Map && micMap['active'] == true;
      final remoteMicSwitched = micMap is Map && micMap['switched'] == true;
      return WeChatGuardSnapshot(
        foregroundWeChat: fg,
        monitors: monitors,
        receivedAt: receivedAt ?? DateTime.now(),
        remoteMicActive: remoteMicActive,
        remoteMicSwitched: remoteMicSwitched,
      );
    } on Object {
      return null;
    }
  }

  /// Returns the normalized [Rect] of the exposed WeChat window at `(nx, ny)`
  /// if and only if the topmost visible window in Z-order at `(nx, ny)` belongs
  /// to WeChat; returns `null` if `(nx, ny)` hits another app in front of
  /// WeChat or empty desktop.
  Rect? hitTestWeChat({
    required List<ScreenDisplay> displays,
    required int targetDisplayId,
    required double nx,
    required double ny,
  }) {
    if (monitors.isEmpty) return null;
    WeChatMonitorSnapshot? matched;
    ScreenDisplay? activeDisp;
    for (final d in displays) {
      if (d.id == targetDisplayId) {
        activeDisp = d;
        break;
      }
    }
    if (activeDisp != null) {
      for (final m in monitors) {
        if (m.primary == activeDisp.primary &&
            m.width == activeDisp.width &&
            m.height == activeDisp.height) {
          matched = m;
          break;
        }
      }
      if (matched == null) {
        for (final m in monitors) {
          if (m.primary == activeDisp.primary) {
            matched = m;
            break;
          }
        }
      }
    }
    matched ??= monitors.firstWhere(
      (m) => m.primary,
      orElse: () => monitors.first,
    );

    for (final layer in matched.layers) {
      if (nx >= layer.rect.left &&
          nx <= layer.rect.right &&
          ny >= layer.rect.top &&
          ny <= layer.rect.bottom) {
        return layer.isWeChat ? layer.rect : null;
      }
    }
    return null;
  }
}

class LinkScreenView extends StatefulWidget {
  const LinkScreenView({
    super.key,
    required this.controller,
    this.viewerFactory,
    this.micCapturerFactory,
    this.enableWeChatBoundsServer,
    this.wechatGuardPort = 19877,
    this.wechatGuardStream,
  });

  final LinkClientController controller;
  final BaoScreenViewer Function()? viewerFactory;
  final MicPcmCapturer Function()? micCapturerFactory;
  final bool? enableWeChatBoundsServer;
  final int wechatGuardPort;
  final Stream<WeChatGuardSnapshot>? wechatGuardStream;

  @override
  State<LinkScreenView> createState() => _LinkScreenViewState();
}

class _LinkScreenViewState extends State<LinkScreenView>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  final FocusNode _stageFocus = FocusNode(debugLabel: 'BaoLinkScreenStage');

  BaoScreenViewer? _viewer;
  int? _textureId;
  LinkChannel? _channel;
  StreamSubscription<Uint8List>? _channelSub;
  PointerMoveCoalescer? _coalescer;
  LinkPeer? _connectedPeer;
  Timer? _idrWatchdog;
  Future<void> _decodeChain = Future<void>.value();
  DateTime _lastIdrRequestAt = DateTime.fromMillisecondsSinceEpoch(0);

  ScreenHostStatus? _hostStatus;
  int? _selectedDisplayId;
  int _videoWidth = 1920;
  int _videoHeight = 1080;
  bool _controlEnabled = true;
  String _qualityPreset = 'hd60';
  bool _connectingStream = false;
  String? _streamError;
  String? _clipboardNotice;
  Timer? _noticeTimer;
  int _framesDecoded = 0;

  final Map<int, ScreenPointerButton> _pressedButtons = {};
  final Set<int> _swallowedWeChatPointers = {};
  final Set<int> _heldHidKeys = {};
  final Set<int> _swallowedKeyUps = {};

  static const double _kTrackpadPixelsPerNotch = 60.0;
  double _trackpadWheelCarryX = 0.0;
  double _trackpadWheelCarryY = 0.0;
  double _wheelSignalCarryX = 0.0;
  double _wheelSignalCarryY = 0.0;
  bool _swallowedWeChatPanZoom = false;
  gestures.VelocityTracker? _panVelocityTracker;
  Duration? _lastPanMoveTimestamp;
  int _flingDisplayId = 0;
  Ticker? _trackpadFlingTicker;
  FrictionSimulation? _flingSimX;
  FrictionSimulation? _flingSimY;
  double _flingLastX = 0.0;
  double _flingLastY = 0.0;

  bool _wechatGuardEnabled = true;
  WeChatGuardSnapshot? _wechatSnapshot;
  Rect? _blockedWeChatRect;
  Timer? _wechatHighlightTimer;
  ServerSocket? _wechatServer;
  StreamSubscription<Socket>? _wechatServerSub;
  final Set<Socket> _wechatClients = {};
  StreamSubscription<WeChatGuardSnapshot>? _wechatStreamSub;

  bool _micEnabled = false;
  bool _micStarting = false;
  bool _notifiedRemoteMicSwitched = false;
  double _micLevel = 0.0;
  DateTime _lastMicUiTick = DateTime.fromMillisecondsSinceEpoch(0);
  MicPcmCapturer? _micCapturer;
  StreamSubscription<Uint8List>? _micFrameSub;
  LinkChannel? _micChannel;

  Timer? _clipboardPollTimer;
  Timer? _clipboardFastPullTimer;
  Timer? _clipboardFollowUpPullTimer;
  String? _lastRemoteClipboard;
  String? _lastLocalClipboard;
  String? _lastPushedToRemote;
  String? _lastPulledToLocal;
  bool _clipboardBaselineReady = false;
  bool _clipboardUnsupported = false;
  bool _pendingInitialLocalPush = false;
  bool _pendingForceCopy = false;
  bool _clipboardOpBusy = false;
  bool _queuedRemotePull = false;
  bool _queuedLocalPush = false;
  Completer<void>? _clipboardDrainCompleter;

  bool get _canWriteRemoteClipboard =>
      _controlEnabled && (_hostStatus?.canControl ?? true);

  bool get _isRemoteRelayWithoutLanBridge =>
      widget.controller.currentPath.kind == LinkPathKind.relay &&
      _wechatClients.isEmpty &&
      _micChannel == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _coalescer = PointerMoveCoalescer(onEmit: _sendInputEvent);
    _stageFocus.addListener(_onStageFocusChanged);
    widget.controller.addListener(_onControllerChanged);
    _initWeChatGuardListener();
    unawaited(_initAndConnect());
  }

  void _initWeChatGuardListener() {
    if (widget.wechatGuardStream != null) {
      _wechatStreamSub = widget.wechatGuardStream!.listen((snap) {
        if (!mounted) return;
        _wechatSnapshot = snap;
      });
    }
    final shouldBind =
        widget.enableWeChatBoundsServer ??
        !Platform.environment.containsKey('FLUTTER_TEST');
    if (shouldBind) {
      unawaited(_startWeChatBoundsServer());
    }
  }

  Future<void> _startWeChatBoundsServer() async {
    try {
      final server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        widget.wechatGuardPort,
        shared: true,
      );
      if (!mounted) {
        await server.close();
        return;
      }
      _wechatServer = server;
      _wechatServerSub = server.listen(
        (client) {
          client.setOption(SocketOption.tcpNoDelay, true);
          _wechatClients.add(client);
          if (mounted) setState(() {});
          if (_micEnabled && _micChannel == null) {
            final capturer = _micCapturer;
            if (capturer != null) {
              _writeCompanionMicPacketTo(
                client,
                CompanionMicProtocol.encodeStart(
                  sampleRate: capturer.sampleRate,
                  channels: capturer.channels,
                ),
              );
            }
          }
          utf8.decoder
              .bind(client)
              .transform(const LineSplitter())
              .listen(
                (line) {
                  if (!mounted) return;
                  final snap = WeChatGuardSnapshot.tryParseJsonLine(line);
                  if (snap != null) {
                    _wechatSnapshot = snap;
                    if (_micEnabled &&
                        snap.remoteMicSwitched &&
                        !_notifiedRemoteMicSwitched) {
                      _notifiedRemoteMicSwitched = true;
                      _showNotice('远端已自动切换至 BaoLink Microphone');
                    }
                  }
                },
                onError: (Object _) {},
                onDone: () {
                  _wechatClients.remove(client);
                  client.destroy();
                  if (mounted) setState(() {});
                },
              );
        },
        onError: (Object _) {},
      );
    } on Object {
      // Best-effort LAN TCP listener; safe to ignore if port is unavailable.
    }
  }

  void _writeCompanionMicPacketTo(Socket socket, Uint8List packet) {
    try {
      socket.add(packet);
    } on Object {
      _wechatClients.remove(socket);
      socket.destroy();
    }
  }

  void _broadcastCompanionMicPacket(Uint8List packet) {
    for (final client in List<Socket>.of(_wechatClients)) {
      _writeCompanionMicPacketTo(client, packet);
    }
  }

  Future<void> _toggleMic() async {
    if (_micStarting) return;
    if (_micEnabled) {
      await _stopMicStream(notifyUi: true);
      if (_controlEnabled) _stageFocus.requestFocus();
      return;
    }

    setState(() => _micStarting = true);
    final capturer =
        (widget.micCapturerFactory ?? () => SystemMicPcmCapturer())();
    LinkChannel? openedChannel;
    try {
      final peer = widget.controller.peer;
      if (peer != null && !peer.isClosed) {
        try {
          openedChannel = await peer.openChannel(LinkMethods.micStream, {
            'rate': capturer.sampleRate,
            'channels': capturer.channels,
            'format': 's16le',
          });
        } on Object {
          openedChannel = null;
        }
      }

      if (openedChannel == null && _wechatClients.isEmpty) {
        if (widget.controller.currentPath.kind == LinkPathKind.relay) {
          _showNotice('远程麦克风仅支持同 Wi-Fi 局域网直连（微信防误触已在被控电脑本机生效）');
          return;
        }
        _showNotice('正在连接被控端虚拟麦克风桥…');
        for (var i = 0; i < 25 && _wechatClients.isEmpty && mounted; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      if (openedChannel == null && _wechatClients.isEmpty) {
        _showNotice('被控端未连接麦克风接收服务（请确认已启动 BaoLinkBridge）');
        return;
      }

      await capturer.start();
      if (!mounted) {
        await capturer.stop();
        await openedChannel?.close();
        return;
      }

      _micCapturer = capturer;
      _micChannel = openedChannel;
      _notifiedRemoteMicSwitched = false;
      if (openedChannel == null) {
        _broadcastCompanionMicPacket(
          CompanionMicProtocol.encodeStart(
            sampleRate: capturer.sampleRate,
            channels: capturer.channels,
          ),
        );
      }

      _micFrameSub = capturer.frames.listen((chunk) {
        if (!_micEnabled) return;
        final ch = _micChannel;
        if (ch != null && !ch.isClosed) {
          unawaited(ch.send(chunk).catchError((Object _) {}));
        } else if (_wechatClients.isNotEmpty) {
          _broadcastCompanionMicPacket(CompanionMicProtocol.encodePcm(chunk));
        }
        final now = DateTime.now();
        if (mounted &&
            now.difference(_lastMicUiTick) >=
                const Duration(milliseconds: 80)) {
          _lastMicUiTick = now;
          final level = MicPcmCapturer.computeLevel(chunk);
          if ((level - _micLevel).abs() >= 0.04 || (level == 0 && _micLevel > 0)) {
            setState(() => _micLevel = level);
          }
        }
      });

      setState(() {
        _micEnabled = true;
        _micLevel = 0.0;
      });
      _showNotice(
        openedChannel == null
            ? '正在自动切换远端默认麦克风…'
            : '麦克风已接入远端电脑',
      );
    } on Object catch (error) {
      await capturer.stop();
      await openedChannel?.close();
      _showNotice('开启麦克风失败: $error');
    } finally {
      if (mounted) {
        setState(() => _micStarting = false);
      } else {
        _micStarting = false;
      }
      if (_controlEnabled && mounted) _stageFocus.requestFocus();
    }
  }

  Future<void> _stopMicStream({required bool notifyUi}) async {
    final hadMic = _micEnabled || _micCapturer != null || _micChannel != null;
    _micEnabled = false;
    _notifiedRemoteMicSwitched = false;
    _micLevel = 0.0;
    if (notifyUi && mounted) {
      setState(() {});
    }

    final sub = _micFrameSub;
    _micFrameSub = null;
    final cap = _micCapturer;
    _micCapturer = null;
    final ch = _micChannel;
    _micChannel = null;

    if (sub != null) {
      unawaited(sub.cancel());
    }
    if (cap != null) {
      await cap.stop();
    }
    if (ch != null) {
      if (!ch.isClosed) {
        unawaited(ch.close());
      }
    } else if (hadMic && _wechatClients.isNotEmpty) {
      _broadcastCompanionMicPacket(CompanionMicProtocol.encodeStop());
    }
  }

  Future<void> _stopWeChatBoundsServer() async {
    _wechatHighlightTimer?.cancel();
    _wechatHighlightTimer = null;
    await _wechatStreamSub?.cancel();
    _wechatStreamSub = null;
    await _wechatServerSub?.cancel();
    _wechatServerSub = null;
    for (final c in List<Socket>.of(_wechatClients)) {
      c.destroy();
    }
    _wechatClients.clear();
    final srv = _wechatServer;
    _wechatServer = null;
    if (srv != null) {
      try {
        await srv.close();
      } on Object {
        // Ignore close errors.
      }
    }
  }

  bool get _isWeChatForegroundActive {
    if (!_wechatGuardEnabled) return false;
    final snap = _wechatSnapshot;
    if (snap == null || !snap.isFresh(DateTime.now())) return false;
    return snap.foregroundWeChat;
  }

  Rect? _hitTestWeChatGuard(int targetDisplayId, double nx, double ny) {
    if (!_wechatGuardEnabled) return null;
    final snap = _wechatSnapshot;
    if (snap == null || !snap.isFresh(DateTime.now())) return null;
    return snap.hitTestWeChat(
      displays: _hostStatus?.displays ?? const <ScreenDisplay>[],
      targetDisplayId: targetDisplayId,
      nx: nx,
      ny: ny,
    );
  }

  void _notifyWeChatBlocked(String reason, {Rect? rect}) {
    _wechatHighlightTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _blockedWeChatRect =
          rect ?? const Rect.fromLTRB(0.22, 0.40, 0.78, 0.60);
    });
    _wechatHighlightTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _blockedWeChatRect = null);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_syncLocalToRemoteClipboard());
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      unawaited(_syncRemoteToLocalClipboard());
    }
  }

  void _onStageFocusChanged() {
    if (!_stageFocus.hasFocus) {
      _stopTrackpadFling();
      _releaseAllHeldKeys();
      unawaited(_syncRemoteToLocalClipboard());
    } else {
      unawaited(_syncLocalToRemoteClipboard());
    }
  }

  void _releaseAllHeldKeys() {
    if (_heldHidKeys.isEmpty) return;
    final toRelease = List<int>.of(_heldHidKeys);
    _heldHidKeys.clear();
    for (final hid in toRelease) {
      _coalescer?.add(
        KeyCodeEvent(
          hidUsage: hid,
          down: false,
          modifiers: KeyModifiers.none,
        ),
      );
    }
  }

  void _onControllerChanged() {
    final peer = widget.controller.peer;
    if (!identical(peer, _connectedPeer)) {
      unawaited(_reconnectChannel());
    }
  }

  Future<void> _initAndConnect() async {
    try {
      final viewer = (widget.viewerFactory ?? BaoScreenViewer.new)();
      final handle = await viewer.initialize();
      if (!mounted) {
        await viewer.dispose();
        return;
      }
      setState(() {
        _viewer = viewer;
        _textureId = handle.textureId;
      });
      await _reconnectChannel();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _streamError = '初始化本地 H.264 解码渲染器失败: $error';
      });
    }
  }

  ScreenStreamProfile _profileForPreset(String preset) => switch (preset) {
    'hd60' => const ScreenStreamProfile(
      maxWidth: 1920,
      maxHeight: 1920,
      fps: 60,
      bitrateKbps: 6000,
    ),
    'hd30' => const ScreenStreamProfile(
      maxWidth: 1600,
      maxHeight: 1600,
      fps: 30,
      bitrateKbps: 3000,
    ),
    _ => const ScreenStreamProfile(
      maxWidth: 1280,
      maxHeight: 1280,
      fps: 20,
      bitrateKbps: 1500,
    ),
  };

  ScreenStreamConfig _currentConfig({bool forceIdr = false}) =>
      ScreenStreamConfig.fromProfile(
        mode: _controlEnabled ? ScreenMode.control : ScreenMode.preview,
        profile: _profileForPreset(_qualityPreset),
        displayId: _selectedDisplayId,
        forceIdr: forceIdr,
      );

  Future<void> _reconnectChannel() async {
    await _closeChannel();
    final peer = widget.controller.peer;
    _connectedPeer = peer;
    if (peer == null || peer.isClosed || !mounted) return;

    setState(() {
      _connectingStream = true;
      _streamError = null;
      _framesDecoded = 0;
    });

    try {
      final ch = await peer.openChannel(
        'screenStream',
        _currentConfig(forceIdr: true).toJson(),
      );
      if (!mounted || !identical(peer, widget.controller.peer)) {
        await ch.close();
        return;
      }
      _channel = ch;
      if (ch.handshake.isNotEmpty) {
        final st = ScreenHostStatus.fromJson(ch.handshake);
        _hostStatus = st;
        _selectedDisplayId = st.activeDisplay;
        final hw = (ch.handshake['width'] as num?)?.toInt() ?? 0;
        final hh = (ch.handshake['height'] as num?)?.toInt() ?? 0;
        if (hw > 0 && hh > 0) {
          _videoWidth = hw;
          _videoHeight = hh;
        }
      }
      _channelSub = ch.incoming.listen(
        _onPacketBytes,
        onError: (Object err) {
          if (mounted) setState(() => _streamError = '视频流中断: $err');
        },
        onDone: () {
          if (mounted && identical(_channel, ch)) {
            setState(() {});
          }
        },
      );
      _startIdrWatchdog(ch);
      _startClipboardSync(ch);
      if (mounted) {
        setState(() => _connectingStream = false);
      }
    } on LinkRemoteException catch (error) {
      if (!mounted) return;
      setState(() {
        _connectingStream = false;
        _streamError =
            '被控电脑未允许远程屏幕（请在被控端 BaoCode「设置 → 手机连接」开启远程屏幕预览与控制）: ${error.message}';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectingStream = false;
        _streamError = '连接远程屏幕通道失败: $error';
      });
    }
  }

  void _startIdrWatchdog(LinkChannel ch) {
    _idrWatchdog?.cancel();
    _idrWatchdog = Timer.periodic(const Duration(milliseconds: 900), (timer) {
      if (!mounted || !identical(_channel, ch) || ch.isClosed) {
        timer.cancel();
        return;
      }
      if (_framesDecoded > 0) {
        timer.cancel();
        return;
      }
      _pushStreamConfig(forceIdr: true);
    });
  }

  void _requestIdrThrottled() {
    final now = DateTime.now();
    if (now.difference(_lastIdrRequestAt) < const Duration(milliseconds: 450)) {
      return;
    }
    _lastIdrRequestAt = now;
    _pushStreamConfig(forceIdr: true);
  }

  void _onPacketBytes(Uint8List bytes) {
    final ScreenPacket packet;
    try {
      packet = ScreenProtocol.decode(bytes);
    } on Object {
      return;
    }
    switch (packet) {
      case final VideoFramePacket packet:
        final viewer = _viewer;
        final ch = _channel;
        if (viewer == null || ch == null) return;
        _decodeChain = _decodeChain.then((_) async {
          if (!mounted || !identical(_channel, ch) || ch.isClosed) return;
          ({bool decoded, int width, int height}) res;
          try {
            res = await viewer.feedFrameDetailed(packet.toEncodedFrame());
          } on Object {
            res = (decoded: false, width: 0, height: 0);
          }
          if (!ch.isClosed) {
            final nowMs = DateTime.now().millisecondsSinceEpoch & 0xFFFFFFFF;
            unawaited(
              ch
                  .send(
                    ScreenProtocol.encode(
                      FrameAckPacket(
                        lastDecodedSeq: packet.seq,
                        clientTsMs: nowMs,
                      ),
                    ),
                  )
                  .catchError((Object _) {}),
            );
          }
          if (!mounted || !identical(_channel, ch)) return;
          if (!res.decoded) {
            _requestIdrThrottled();
            return;
          }
          final nextW = res.width > 0
              ? res.width
              : (packet.width > 0 ? packet.width : _videoWidth);
          final nextH = res.height > 0
              ? res.height
              : (packet.height > 0 ? packet.height : _videoHeight);
          final firstFrame = _framesDecoded == 0;
          _framesDecoded++;
          if (firstFrame || nextW != _videoWidth || nextH != _videoHeight) {
            setState(() {
              _videoWidth = nextW;
              _videoHeight = nextH;
            });
            if (firstFrame) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  _stageFocus.requestFocus();
                }
              });
            }
          }
        });
      case StatusJsonPacket(:final status):
        if (mounted) {
          setState(() {
            _hostStatus = status;
            _selectedDisplayId = status.activeDisplay;
          });
        }
      default:
        break;
    }
  }

  void _pushStreamConfig({bool forceIdr = false}) {
    final ch = _channel;
    if (ch == null || ch.isClosed) return;
    final pkt = StreamConfigPacket(config: _currentConfig(forceIdr: forceIdr));
    unawaited(ch.send(ScreenProtocol.encode(pkt)).catchError((Object _) {}));
  }

  void _sendInputEvent(ScreenInputEvent event) {
    if (!_controlEnabled) return;
    final ch = _channel;
    if (ch == null || ch.isClosed) return;
    unawaited(ch.send(event.toWirePacket()).catchError((Object _) {}));
  }

  ScreenPointerButton _mapButtons(int buttons) {
    if ((buttons & gestures.kSecondaryMouseButton) != 0) {
      return ScreenPointerButton.right;
    }
    if ((buttons & gestures.kMiddleMouseButton) != 0) {
      return ScreenPointerButton.middle;
    }
    return ScreenPointerButton.left;
  }

  int _currentModifiers() {
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    var mods = KeyModifiers.none;
    if (pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight)) {
      mods |= KeyModifiers.ctrl;
    }
    if (pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight)) {
      mods |= KeyModifiers.shift;
    }
    if (pressed.contains(LogicalKeyboardKey.altLeft) ||
        pressed.contains(LogicalKeyboardKey.altRight)) {
      mods |= KeyModifiers.alt;
    }
    if (pressed.contains(LogicalKeyboardKey.metaLeft) ||
        pressed.contains(LogicalKeyboardKey.metaRight)) {
      mods |= KeyModifiers.meta;
    }
    return mods;
  }

  void _stopTrackpadFling() {
    _flingSimX = null;
    _flingSimY = null;
    _panVelocityTracker = null;
    final ticker = _trackpadFlingTicker;
    if (ticker != null && ticker.isActive) {
      ticker.stop();
    }
  }

  void _emitTrackpadPanDelta(int displayId, Offset panDelta) {
    if (!_controlEnabled || panDelta == Offset.zero) return;
    // In Flutter's PointerPanZoomUpdateEvent, panDelta reflects finger/content
    // translation (with natural scrolling already factored in by libinput/GTK).
    // Win32 MOUSEEVENTF_WHEEL expects negative dy to scroll down and
    // MOUSEEVENTF_HWHEEL expects positive dx to scroll right.
    final rawUnitsX =
        (-panDelta.dx / _kTrackpadPixelsPerNotch) * 120.0 +
        _trackpadWheelCarryX;
    final rawUnitsY =
        (panDelta.dy / _kTrackpadPixelsPerNotch) * 120.0 +
        _trackpadWheelCarryY;
    final wholeX = rawUnitsX.round();
    final wholeY = rawUnitsY.round();
    _trackpadWheelCarryX = rawUnitsX - wholeX;
    _trackpadWheelCarryY = rawUnitsY - wholeY;
    if (wholeX == 0 && wholeY == 0) return;
    _coalescer?.add(
      PointerScrollEvent(
        displayId: displayId,
        dx: wholeX / 120.0,
        dy: wholeY / 120.0,
      ),
    );
  }

  void _startTrackpadFlingIfNeeded(int displayId, Duration endTimestamp) {
    final tracker = _panVelocityTracker;
    _panVelocityTracker = null;
    if (tracker == null || !_controlEnabled || _swallowedWeChatPanZoom) return;
    final lastMove = _lastPanMoveTimestamp;
    if (lastMove != null &&
        (endTimestamp - lastMove) > const Duration(milliseconds: 90)) {
      return;
    }
    final estimate = tracker.getVelocityEstimate();
    if (estimate == null) return;
    final speed = estimate.pixelsPerSecond;
    final moved = estimate.offset;

    FrictionSimulation? buildAxis(double v, double dist) {
      if (v.abs() < 220.0 || dist.abs() < 18.0) return null;
      final clamped = v.clamp(-4200.0, 4200.0);
      return FrictionSimulation(0.025, 0.0, clamped);
    }

    final simX = buildAxis(speed.dx, moved.dx);
    final simY = buildAxis(speed.dy, moved.dy);
    if (simX == null && simY == null) return;

    _flingDisplayId = displayId;
    _flingSimX = simX;
    _flingSimY = simY;
    _flingLastX = 0.0;
    _flingLastY = 0.0;
    final ticker = _trackpadFlingTicker ??= createTicker(_onTrackpadFlingTick);
    if (ticker.isActive) ticker.stop();
    ticker.start();
  }

  void _onTrackpadFlingTick(Duration elapsed) {
    if (!_controlEnabled || !mounted) {
      _stopTrackpadFling();
      return;
    }
    final t = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    var dx = 0.0;
    var dy = 0.0;
    final sx = _flingSimX;
    if (sx != null) {
      final cur = sx.x(t);
      dx = cur - _flingLastX;
      _flingLastX = cur;
      if (sx.isDone(t) || sx.dx(t).abs() < 24.0) {
        _flingSimX = null;
      }
    }
    final sy = _flingSimY;
    if (sy != null) {
      final cur = sy.x(t);
      dy = cur - _flingLastY;
      _flingLastY = cur;
      if (sy.isDone(t) || sy.dx(t).abs() < 24.0) {
        _flingSimY = null;
      }
    }
    if (dx != 0.0 || dy != 0.0) {
      _emitTrackpadPanDelta(_flingDisplayId, Offset(dx, dy));
    }
    if (_flingSimX == null && _flingSimY == null) {
      _stopTrackpadFling();
    }
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // Cancel any inertial trackpad scroll immediately on key press so
    // pressing Ctrl/Alt after flicking never triggers accidental remote zoom.
    if (event is KeyDownEvent) {
      _stopTrackpadFling();
    }
    if (!_controlEnabled) {
      return KeyEventResult.ignored;
    }
    final isDown = event is KeyDownEvent || event is KeyRepeatEvent;
    final isUp = event is KeyUpEvent;
    if (!isDown && !isUp) {
      return KeyEventResult.ignored;
    }
    if (isDown && _isWeChatForegroundActive) {
      final hidCheck =
          HidKeys.fromPhysicalKey(event.physicalKey) ??
          HidKeys.fromLogicalKey(event.logicalKey);
      if (hidCheck != null) {
        _swallowedKeyUps.add(hidCheck);
      }
      _notifyWeChatBlocked('远端前台为微信，已拦截键盘输入防踢线');
      return KeyEventResult.handled;
    }
    final hid =
        HidKeys.fromPhysicalKey(event.physicalKey) ??
        HidKeys.fromLogicalKey(event.logicalKey);
    if (hid == null) {
      final ch = event.character;
      if (event is KeyDownEvent &&
          ch != null &&
          ch.isNotEmpty &&
          ch.runes.every((r) => r >= 0x20 && r != 0x7F)) {
        _coalescer?.add(UnicodeTextEvent(text: ch));
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (isUp && _swallowedKeyUps.remove(hid)) {
      _heldHidKeys.remove(hid);
      return KeyEventResult.handled;
    }
    final mods = isDown ? _currentModifiers() : KeyModifiers.none;
    if (isDown) {
      final isCtrlOnly =
          (mods & KeyModifiers.ctrl) != 0 &&
          (mods & (KeyModifiers.alt | KeyModifiers.meta | KeyModifiers.shift)) ==
              0;
      final isShiftOnly =
          (mods & KeyModifiers.shift) != 0 &&
          (mods & (KeyModifiers.ctrl | KeyModifiers.alt | KeyModifiers.meta)) ==
              0;
      if (hid == HidKeys.v && isCtrlOnly) {
        _swallowedKeyUps.add(hid);
        unawaited(_pasteWithSync(reassertModifiers: true));
        return KeyEventResult.handled;
      }
      if (hid == HidKeys.insert && isShiftOnly) {
        _swallowedKeyUps.add(hid);
        unawaited(_pasteShiftInsertWithSync());
        return KeyEventResult.handled;
      }
      _heldHidKeys.add(hid);
      if (event is KeyDownEvent) {
        final hasCopyMod =
            (mods & (KeyModifiers.ctrl | KeyModifiers.meta)) != 0;
        final isCopyKey =
            (hasCopyMod &&
                (hid == HidKeys.c ||
                    hid == HidKeys.x ||
                    hid == HidKeys.insert)) ||
            (isShiftOnly && hid == HidKeys.delete);
        if (isCopyKey) {
          _pendingInitialLocalPush = false;
          _scheduleRemoteClipboardPull(forceCopy: true);
        }
      }
    } else {
      _heldHidKeys.remove(hid);
    }
    _coalescer?.add(
      KeyCodeEvent(
        hidUsage: hid,
        down: isDown,
        modifiers: mods,
      ),
    );
    return KeyEventResult.handled;
  }

  void _tapHidKey(int hidUsage) {
    _coalescer?.add(
      KeyCodeEvent(
        hidUsage: hidUsage,
        down: true,
        modifiers: KeyModifiers.none,
      ),
    );
    _coalescer?.add(
      KeyCodeEvent(
        hidUsage: hidUsage,
        down: false,
        modifiers: KeyModifiers.none,
      ),
    );
  }

  void _showNotice(String text) {
    _noticeTimer?.cancel();
    if (!mounted) return;
    setState(() => _clipboardNotice = text);
    _noticeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _clipboardNotice = null);
    });
  }

  static String _normEol(String s) => s.replaceAll('\r\n', '\n');

  void _startClipboardSync(LinkChannel ch) {
    _cancelClipboardTimers();
    _clipboardBaselineReady = false;
    _clipboardUnsupported = false;
    _lastRemoteClipboard = null;
    _lastLocalClipboard = null;
    _lastPushedToRemote = null;
    _lastPulledToLocal = null;
    _pendingInitialLocalPush = false;
    _pendingForceCopy = false;
    unawaited(_syncRemoteToLocalClipboard());
    _clipboardPollTimer = Timer.periodic(const Duration(milliseconds: 1000), (
      timer,
    ) {
      if (!mounted ||
          !identical(_channel, ch) ||
          ch.isClosed ||
          _clipboardUnsupported) {
        timer.cancel();
        return;
      }
      unawaited(_syncRemoteToLocalClipboard());
    });
  }

  void _cancelClipboardTimers() {
    _clipboardPollTimer?.cancel();
    _clipboardPollTimer = null;
    _clipboardFastPullTimer?.cancel();
    _clipboardFastPullTimer = null;
    _clipboardFollowUpPullTimer?.cancel();
    _clipboardFollowUpPullTimer = null;
    _queuedRemotePull = false;
    _queuedLocalPush = false;
    _pendingForceCopy = false;
  }

  void _scheduleRemoteClipboardPull({bool forceCopy = false}) {
    if (_clipboardUnsupported) return;
    if (forceCopy) _pendingForceCopy = true;
    _clipboardFastPullTimer?.cancel();
    _clipboardFollowUpPullTimer?.cancel();
    _clipboardFastPullTimer = Timer(const Duration(milliseconds: 90), () {
      if (!mounted) return;
      unawaited(_syncRemoteToLocalClipboard(forceCopy: _pendingForceCopy));
    });
    _clipboardFollowUpPullTimer = Timer(const Duration(milliseconds: 320), () {
      if (!mounted) return;
      final force = _pendingForceCopy;
      _pendingForceCopy = false;
      unawaited(_syncRemoteToLocalClipboard(forceCopy: force));
    });
  }

  Future<String> _safeReadLocalClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text ?? '';
    } on Object {
      return '';
    }
  }

  Future<bool> _safeWriteLocalClipboard(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      return true;
    } on Object {
      return false;
    }
  }

  Future<String?> _readRemoteClipboardRaw(LinkPeer peer) async {
    if (peer.isClosed || _clipboardUnsupported) return null;
    try {
      final res = await peer.call(
        LinkMethods.screenClipboardRead,
        const {},
        const Duration(seconds: 4),
      );
      if (res case {'text': final String text}) {
        return text;
      }
      return '';
    } on LinkRemoteException catch (e) {
      if (e.code == 'unknown' || e.code == LinkErrors.unsupported) {
        _clipboardUnsupported = true;
        _clipboardPollTimer?.cancel();
        _clipboardPollTimer = null;
      }
      return null;
    } on Object {
      return null;
    }
  }

  Future<bool> _writeRemoteClipboardRaw(
    LinkPeer peer,
    String text, {
    bool paste = false,
  }) async {
    if (peer.isClosed || _clipboardUnsupported || !_canWriteRemoteClipboard) {
      return false;
    }
    try {
      final res = await peer.call(
        LinkMethods.screenClipboardWrite,
        {
          'text': text,
          if (paste) 'paste': true,
        },
        const Duration(seconds: 4),
      );
      return switch (res) {
        {'ok': final bool ok} => ok,
        _ => true,
      };
    } on LinkRemoteException catch (e) {
      if (e.code == 'unknown' || e.code == LinkErrors.unsupported) {
        _clipboardUnsupported = true;
      }
      return false;
    } on Object {
      return false;
    }
  }

  Future<bool> _ensureClipboardBaselineLocked(
    LinkPeer peer,
    LinkChannel ch,
  ) async {
    if (_clipboardBaselineReady) return true;
    final local = await _safeReadLocalClipboard();
    final remote = await _readRemoteClipboardRaw(peer);
    if (!mounted || !identical(_channel, ch) || ch.isClosed || remote == null) {
      return false;
    }
    _lastLocalClipboard = local;
    _lastRemoteClipboard = remote;
    if (local.isNotEmpty && _normEol(local) != _normEol(remote)) {
      if (_canWriteRemoteClipboard) {
        final ok = await _writeRemoteClipboardRaw(peer, local);
        if (!mounted || !identical(_channel, ch) || ch.isClosed) return false;
        if (ok) {
          _lastPushedToRemote = local;
          _lastRemoteClipboard = local;
          _pendingInitialLocalPush = false;
        } else {
          _pendingInitialLocalPush = true;
        }
      } else {
        _pendingInitialLocalPush = true;
      }
    } else if (local.isEmpty && remote.isNotEmpty) {
      if (await _safeWriteLocalClipboard(remote)) {
        _lastPulledToLocal = remote;
        _lastLocalClipboard = remote;
      }
    }
    _clipboardBaselineReady = true;
    return true;
  }

  Future<void> _syncRemoteToLocalClipboard({bool forceCopy = false}) async {
    if (_clipboardUnsupported) return;
    if (forceCopy) _pendingForceCopy = true;
    _queuedRemotePull = true;
    await _drainClipboardQueue();
  }

  Future<void> _syncLocalToRemoteClipboard() async {
    if (_clipboardUnsupported) return;
    _queuedLocalPush = true;
    await _drainClipboardQueue();
  }

  Future<void> _drainClipboardQueue() async {
    if (_clipboardOpBusy) {
      return _clipboardDrainCompleter?.future ?? Future<void>.value();
    }
    final ch = _channel;
    final peer = widget.controller.peer;
    if (!mounted ||
        ch == null ||
        ch.isClosed ||
        peer == null ||
        peer.isClosed ||
        _clipboardUnsupported) {
      _queuedRemotePull = false;
      _queuedLocalPush = false;
      return;
    }
    _clipboardOpBusy = true;
    final completer = Completer<void>();
    _clipboardDrainCompleter = completer;
    try {
      while ((_queuedRemotePull || _queuedLocalPush) &&
          mounted &&
          identical(_channel, ch) &&
          !ch.isClosed &&
          identical(widget.controller.peer, peer) &&
          !peer.isClosed &&
          !_clipboardUnsupported) {
        if (!_clipboardBaselineReady) {
          final ok = await _ensureClipboardBaselineLocked(peer, ch);
          if (!ok) {
            _queuedRemotePull = false;
            _queuedLocalPush = false;
            break;
          }
        }

        if (_queuedRemotePull) {
          _queuedRemotePull = false;
          final forceCopy = _pendingForceCopy;
          final remote = await _readRemoteClipboardRaw(peer);
          if (!mounted || !identical(_channel, ch) || ch.isClosed) break;
          if (remote != null) {
            final isEchoOfPush =
                _lastPushedToRemote != null &&
                _normEol(remote) == _normEol(_lastPushedToRemote!);
            if (isEchoOfPush && !forceCopy) {
              _lastRemoteClipboard = remote;
            } else {
              final changedOnRemote = remote != _lastRemoteClipboard;
              final differsFromLocal =
                  _normEol(remote) != _normEol(_lastLocalClipboard ?? '');
              if (changedOnRemote || (forceCopy && differsFromLocal)) {
                _lastRemoteClipboard = remote;
                _lastPushedToRemote = null;
                _pendingInitialLocalPush = false;
                if (remote.isNotEmpty) {
                  _pendingForceCopy = false;
                  if (await _safeWriteLocalClipboard(remote)) {
                    _lastPulledToLocal = remote;
                    _lastLocalClipboard = remote;
                    _showNotice('已同步远端剪贴板');
                  }
                }
              }
            }
          }
        }

        if (_queuedLocalPush) {
          _queuedLocalPush = false;
          final local = await _safeReadLocalClipboard();
          if (!mounted || !identical(_channel, ch) || ch.isClosed) break;
          final isEchoOfPull =
              _lastPulledToLocal != null &&
              _normEol(local) == _normEol(_lastPulledToLocal!);
          if (isEchoOfPull) {
            _lastLocalClipboard = local;
          } else {
            final changedLocally = local != _lastLocalClipboard;
            if (changedLocally || _pendingInitialLocalPush) {
              _lastLocalClipboard = local;
              _lastPulledToLocal = null;
              if (local.isNotEmpty) {
                if (_canWriteRemoteClipboard) {
                  final ok = await _writeRemoteClipboardRaw(peer, local);
                  if (!mounted || !identical(_channel, ch) || ch.isClosed) {
                    break;
                  }
                  if (ok) {
                    _lastPushedToRemote = local;
                    _lastRemoteClipboard = local;
                    _pendingInitialLocalPush = false;
                  } else {
                    _pendingInitialLocalPush = true;
                  }
                } else {
                  _pendingInitialLocalPush = true;
                }
              } else {
                _pendingInitialLocalPush = false;
              }
            }
          }
        }
      }
    } finally {
      _clipboardOpBusy = false;
      _clipboardDrainCompleter = null;
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
  }

  void _reassertHeldModifiers() {
    for (final modHid in const [
      HidKeys.controlLeft,
      HidKeys.controlRight,
      HidKeys.shiftLeft,
      HidKeys.shiftRight,
      HidKeys.altLeft,
      HidKeys.altRight,
      HidKeys.metaLeft,
      HidKeys.metaRight,
    ]) {
      if (_heldHidKeys.contains(modHid)) {
        _coalescer?.add(
          KeyCodeEvent(
            hidUsage: modHid,
            down: true,
            modifiers: KeyModifiers.none,
          ),
        );
      }
    }
  }

  Future<void> _pasteWithSync({bool reassertModifiers = false}) async {
    if (!_controlEnabled) return;
    await _syncLocalToRemoteClipboard();
    if (!mounted || !_controlEnabled) return;
    _coalescer?.add(const ShortcutEvent(shortcut: ScreenShortcut.paste));
    if (reassertModifiers) {
      _reassertHeldModifiers();
    }
  }

  Future<void> _pasteShiftInsertWithSync() async {
    if (!_controlEnabled) return;
    await _syncLocalToRemoteClipboard();
    if (!mounted || !_controlEnabled) return;
    _coalescer?.add(
      const KeyCodeEvent(
        hidUsage: HidKeys.insert,
        down: true,
        modifiers: KeyModifiers.shift,
      ),
    );
    _coalescer?.add(
      const KeyCodeEvent(
        hidUsage: HidKeys.insert,
        down: false,
        modifiers: KeyModifiers.shift,
      ),
    );
    _reassertHeldModifiers();
  }

  void _handleToolbarShortcut(ScreenShortcut sc) {
    if (_isWeChatForegroundActive) {
      _notifyWeChatBlocked('远端前台为微信，已拦截快捷键防踢线');
      return;
    }
    if (sc == ScreenShortcut.copy) {
      _pendingInitialLocalPush = false;
      _coalescer?.add(const ShortcutEvent(shortcut: ScreenShortcut.copy));
      _scheduleRemoteClipboardPull(forceCopy: true);
      _stageFocus.requestFocus();
      return;
    }
    if (sc == ScreenShortcut.paste) {
      _stageFocus.requestFocus();
      unawaited(_pasteWithSync());
      return;
    }
    _coalescer?.add(ShortcutEvent(shortcut: sc));
    _stageFocus.requestFocus();
  }

  Future<void> _pullRemoteClipboard() async {
    final peer = widget.controller.peer;
    if (peer == null || peer.isClosed) return;
    try {
      final res = await peer.call(
        LinkMethods.screenClipboardRead,
        const {},
        const Duration(seconds: 4),
      );
      if (res case {'text': final String text} when text.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: text));
        _lastRemoteClipboard = text;
        _lastLocalClipboard = text;
        _lastPulledToLocal = text;
        _lastPushedToRemote = null;
        _pendingInitialLocalPush = false;
        _showNotice('已拉取远端剪贴板');
      } else {
        _showNotice('远端剪贴板为空');
      }
    } on Object {
      _showNotice('拉取剪贴板失败');
    }
  }

  Future<void> _pushLocalClipboard({bool paste = false}) async {
    if (paste && _isWeChatForegroundActive) {
      _notifyWeChatBlocked('远端前台为微信，已拦截远程粘贴防踢线');
      return;
    }
    final peer = widget.controller.peer;
    if (peer == null || peer.isClosed) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty) {
      _showNotice('本地剪贴板为空');
      return;
    }
    try {
      await peer.call(
        LinkMethods.screenClipboardWrite,
        {
          'text': text,
          if (paste) 'paste': true,
        },
        const Duration(seconds: 4),
      );
      _lastLocalClipboard = text;
      _lastRemoteClipboard = text;
      _lastPushedToRemote = text;
      _lastPulledToLocal = null;
      _pendingInitialLocalPush = false;
      _showNotice(paste ? '已同步并粘贴到远端' : '已同步到远端剪贴板');
    } on Object {
      _showNotice('同步剪贴板失败');
    }
  }

  Future<void> _closeChannel() async {
    _idrWatchdog?.cancel();
    _idrWatchdog = null;
    _stopTrackpadFling();
    _cancelClipboardTimers();
    _releaseAllHeldKeys();
    _swallowedKeyUps.clear();
    _swallowedWeChatPointers.clear();
    _pressedButtons.clear();
    await _channelSub?.cancel();
    _channelSub = null;
    final ch = _channel;
    _channel = null;
    if (ch != null && !ch.isClosed) {
      await ch.close();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onControllerChanged);
    _stageFocus.removeListener(_onStageFocusChanged);
    _idrWatchdog?.cancel();
    _cancelClipboardTimers();
    _noticeTimer?.cancel();
    _wechatHighlightTimer?.cancel();
    unawaited(_stopMicStream(notifyUi: false));
    unawaited(_stopWeChatBoundsServer());
    _stopTrackpadFling();
    _trackpadFlingTicker?.dispose();
    _trackpadFlingTicker = null;
    _releaseAllHeldKeys();
    _swallowedKeyUps.clear();
    _swallowedWeChatPointers.clear();
    _coalescer?.dispose();
    _stageFocus.dispose();
    unawaited(_closeChannel());
    final v = _viewer;
    _viewer = null;
    if (v != null) unawaited(v.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final displays = _hostStatus?.displays ?? const <ScreenDisplay>[];
    final canHostControl = _hostStatus?.canControl ?? true;
    final localYielding = _hostStatus?.localInputActive ?? false;
    final activeDisplayId = _selectedDisplayId ?? _hostStatus?.activeDisplay ?? 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Remote Screen Control Toolbar
        Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: AppColors.sidebarSurface,
            border: Border(
              bottom: BorderSide(color: AppColors.border),
            ),
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                const Icon(
                  Codicons.deviceDesktop,
                  size: 14,
                  color: Color(0xFF38BDF8),
                ),
                const SizedBox(width: 8),
                Text(
                  '$_videoWidth×$_videoHeight',
                  style: TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11.5,
                    fontFamily: AppFonts.mono,
                  ),
                ),
                const SizedBox(width: 10),
                if (displays.length > 1) ...[
                  for (var i = 0; i < displays.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: _ScreenToolChip(
                        label: displays[i].name.isEmpty
                            ? '屏幕 ${i + 1}'
                            : displays[i].name,
                        active: displays[i].id == activeDisplayId,
                        onTap: () {
                          setState(() => _selectedDisplayId = displays[i].id);
                          _pushStreamConfig(forceIdr: true);
                        },
                      ),
                    ),
                ],
                _ScreenIconToggle(
                  key: const Key('baolink_toggle_control'),
                  icon: (_controlEnabled && canHostControl)
                      ? Icons.mouse_rounded
                      : Icons.visibility_outlined,
                  tooltip: !canHostControl
                      ? '被控端仅允许观看'
                      : (_controlEnabled ? '键鼠直控: 开' : '键鼠直控: 关 (仅观看)'),
                  active: _controlEnabled && canHostControl,
                  onTap: () {
                    setState(() => _controlEnabled = !_controlEnabled);
                    _pushStreamConfig();
                    if (_controlEnabled) {
                      _stageFocus.requestFocus();
                      unawaited(_syncLocalToRemoteClipboard());
                    }
                  },
                ),
                const SizedBox(width: 5),
                _ScreenIconToggle(
                  key: const Key('baolink_toggle_wechat_guard'),
                  icon: _wechatGuardEnabled
                      ? Icons.verified_user_rounded
                      : Icons.shield_outlined,
                  tooltip: !_wechatGuardEnabled
                      ? '微信防误触: 关（仅关闭客户端红框拦截）'
                      : (_wechatClients.isNotEmpty
                            ? '微信防误触: 开（本机 + 客户端双保险）'
                            : '微信防误触: 开（远程模式由被控端本机守护）'),
                  active: _wechatGuardEnabled,
                  onTap: () {
                    setState(() {
                      _wechatGuardEnabled = !_wechatGuardEnabled;
                      if (!_wechatGuardEnabled) {
                        _blockedWeChatRect = null;
                      }
                    });
                    if (_controlEnabled) _stageFocus.requestFocus();
                  },
                ),
                const SizedBox(width: 5),
                _ScreenIconToggle(
                  key: const Key('baolink_toggle_mic'),
                  icon: _micEnabled
                      ? Icons.mic_rounded
                      : Icons.mic_off_rounded,
                  tooltip: _micEnabled
                      ? '麦克风传入电脑: 开'
                      : (_isRemoteRelayWithoutLanBridge
                            ? '麦克风传入电脑（仅同 Wi-Fi 局域网可用）'
                            : '麦克风传入电脑: 关'),
                  active: _micEnabled,
                  busy: _micStarting,
                  dimmed: _isRemoteRelayWithoutLanBridge && !_micEnabled,
                  activeColor: const Color(0xFF10B981),
                  level: _micLevel,
                  onTap: _toggleMic,
                ),
                if (localYielding) ...[
                  const SizedBox(width: 6),
                  const Text(
                    '远端本机操作中',
                    style: TextStyle(
                      color: Color(0xFFF59E0B),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                for (final (id, label) in const [
                  ('hd60', '1080p 60fps'),
                  ('hd30', '高清 30fps'),
                  ('eco', '流畅省流'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: _ScreenToolChip(
                      label: label,
                      active: _qualityPreset == id,
                      onTap: () {
                        setState(() => _qualityPreset = id);
                        _pushStreamConfig(forceIdr: true);
                      },
                    ),
                  ),
                const SizedBox(width: 10),
                for (final (sc, label) in const [
                  (ScreenShortcut.escape, 'Esc'),
                  (ScreenShortcut.tab, 'Tab'),
                  (ScreenShortcut.copy, '复制'),
                  (ScreenShortcut.paste, '粘贴'),
                  (ScreenShortcut.undo, '撤销'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: _ScreenToolChip(
                      label: label,
                      onTap: () => _handleToolbarShortcut(sc),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: _ScreenToolChip(
                    label: 'Win',
                    onTap: () {
                      if (_isWeChatForegroundActive) {
                        _notifyWeChatBlocked('远端前台为微信，已拦截按键防踢线');
                        return;
                      }
                      _tapHidKey(HidKeys.metaLeft);
                      _stageFocus.requestFocus();
                    },
                  ),
                ),
                _ScreenToolChip(
                  label: '粘贴本地剪贴板',
                  onTap: () => _pushLocalClipboard(paste: true),
                ),
                const SizedBox(width: 4),
                _ScreenToolChip(
                  label: '拉取剪贴板',
                  onTap: _pullRemoteClipboard,
                ),
                const SizedBox(width: 4),
                _ScreenToolChip(
                  label: '刷新画面',
                  onTap: _reconnectChannel,
                ),
              ],
            ),
          ),
        ),

        // Main H.264 GPU Video Stage
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(
                color: const Color(0xFF05080F),
                alignment: Alignment.center,
                child: _buildStageBody(activeDisplayId),
              ),
              if (_clipboardNotice != null)
                Positioned(
                  top: 10,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xE8111827),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: const Color(0xFF38BDF8).withValues(alpha: 0.65),
                          ),
                        ),
                        child: Text(
                          _clipboardNotice!,
                          style: const TextStyle(
                            color: Color(0xFFE0F2FE),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStageBody(int targetDisplayId) {
    if (_streamError != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Codicons.warning, size: 28, color: Color(0xFFF59E0B)),
            const SizedBox(height: 12),
            Text(
              _streamError!,
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textPrimary, fontSize: 13),
            ),
            const SizedBox(height: 14),
            _ScreenToolChip(
              label: '重试连接远程屏幕',
              active: true,
              onTap: _reconnectChannel,
            ),
          ],
        ),
      );
    }

    if (_connectingStream || _textureId == null || _framesDecoded == 0) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 12),
          Text(
            _connectingStream ? '正在建立 H.264 远程桌面通道…' : '正在解码首帧远程画面…',
            style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
          ),
        ],
      );
    }

    final aspect = _videoHeight > 0 ? _videoWidth / _videoHeight : 16 / 9;
    return LayoutBuilder(
      builder: (context, constraints) {
        var w = constraints.maxWidth;
        var h = w / aspect;
        if (h > constraints.maxHeight) {
          h = constraints.maxHeight;
          w = h * aspect;
        }
        if (w <= 0 || h <= 0) return const SizedBox.shrink();

        (double, double) norm(Offset local) => (
          (local.dx / w).clamp(0.0, 1.0),
          (local.dy / h).clamp(0.0, 1.0),
        );

        return Focus(
          focusNode: _stageFocus,
          autofocus: true,
          onKeyEvent: _onKeyEvent,
          child: SizedBox(
            width: w,
            height: h,
            child: MouseRegion(
              onEnter: (_) => unawaited(_syncLocalToRemoteClipboard()),
              onExit: (_) => unawaited(_syncRemoteToLocalClipboard()),
              child: Listener(
                behavior: HitTestBehavior.opaque,
              onPointerHover: (e) {
                if (e.delta != Offset.zero) {
                  _stopTrackpadFling();
                }
                final (nx, ny) = norm(e.localPosition);
                _coalescer?.add(
                  PointerMoveAbsEvent(
                    displayId: targetDisplayId,
                    x: nx,
                    y: ny,
                  ),
                );
              },
              onPointerMove: (e) {
                _stopTrackpadFling();
                final (nx, ny) = norm(e.localPosition);
                _coalescer?.add(
                  PointerMoveAbsEvent(
                    displayId: targetDisplayId,
                    x: nx,
                    y: ny,
                  ),
                );
              },
              onPointerDown: (e) {
                _stopTrackpadFling();
                _stageFocus.requestFocus();
                final (nx, ny) = norm(e.localPosition);
                if (_controlEnabled) {
                  final wxRect = _hitTestWeChatGuard(targetDisplayId, nx, ny);
                  if (wxRect != null) {
                    _swallowedWeChatPointers.add(e.pointer);
                    _notifyWeChatBlocked(
                      '已拦截微信窗口点击（防踢线保护中，可点「微信防误触」临时关闭）',
                      rect: wxRect,
                    );
                    return;
                  }
                }
                final btn = _mapButtons(e.buttons);
                if (btn == ScreenPointerButton.right) {
                  unawaited(_syncLocalToRemoteClipboard());
                }
                _pressedButtons[e.pointer] = btn;
                _coalescer?.add(
                  PointerButtonEvent(
                    displayId: targetDisplayId,
                    button: btn,
                    down: true,
                    x: nx,
                    y: ny,
                  ),
                );
              },
              onPointerUp: (e) {
                if (_swallowedWeChatPointers.remove(e.pointer)) {
                  return;
                }
                final btn =
                    _pressedButtons.remove(e.pointer) ?? ScreenPointerButton.left;
                final (nx, ny) = norm(e.localPosition);
                _coalescer?.add(
                  PointerButtonEvent(
                    displayId: targetDisplayId,
                    button: btn,
                    down: false,
                    x: nx,
                    y: ny,
                  ),
                );
                if (_controlEnabled) {
                  _scheduleRemoteClipboardPull();
                }
              },
              onPointerCancel: (e) {
                if (_swallowedWeChatPointers.remove(e.pointer)) {
                  return;
                }
                final btn = _pressedButtons.remove(e.pointer);
                if (btn == null) return;
                final (nx, ny) = norm(e.localPosition);
                _coalescer?.add(
                  PointerButtonEvent(
                    displayId: targetDisplayId,
                    button: btn,
                    down: false,
                    x: nx,
                    y: ny,
                  ),
                );
              },
              onPointerPanZoomStart: (e) {
                _stopTrackpadFling();
                _trackpadWheelCarryX = 0.0;
                _trackpadWheelCarryY = 0.0;
                _swallowedWeChatPanZoom = false;
                final (nx, ny) = norm(e.localPosition);
                if (_controlEnabled) {
                  final wxRect = _hitTestWeChatGuard(targetDisplayId, nx, ny);
                  if (wxRect != null) {
                    _swallowedWeChatPanZoom = true;
                    _notifyWeChatBlocked(
                      '已拦截微信窗口双指滚动（防踢线保护中）',
                      rect: wxRect,
                    );
                    return;
                  }
                }
                _panVelocityTracker = gestures.VelocityTracker.withKind(e.kind)
                  ..addPosition(e.timeStamp, Offset.zero);
                _lastPanMoveTimestamp = e.timeStamp;
                _coalescer?.add(
                  PointerMoveAbsEvent(
                    displayId: targetDisplayId,
                    x: nx,
                    y: ny,
                  ),
                );
              },
              onPointerPanZoomUpdate: (e) {
                if (_swallowedWeChatPanZoom) return;
                final (nx, ny) = norm(e.localPosition);
                if (_controlEnabled) {
                  final wxRect = _hitTestWeChatGuard(targetDisplayId, nx, ny);
                  if (wxRect != null) {
                    _swallowedWeChatPanZoom = true;
                    _panVelocityTracker = null;
                    _notifyWeChatBlocked(
                      '已拦截微信窗口双指滚动（防踢线保护中）',
                      rect: wxRect,
                    );
                    return;
                  }
                }
                _panVelocityTracker?.addPosition(e.timeStamp, e.localPan);
                if (e.localPanDelta != Offset.zero) {
                  _lastPanMoveTimestamp = e.timeStamp;
                  _emitTrackpadPanDelta(targetDisplayId, e.localPanDelta);
                }
              },
              onPointerPanZoomEnd: (e) {
                _startTrackpadFlingIfNeeded(targetDisplayId, e.timeStamp);
                _swallowedWeChatPanZoom = false;
                _trackpadWheelCarryX = 0.0;
                _trackpadWheelCarryY = 0.0;
              },
              onPointerSignal: (signal) {
                if (signal is gestures.PointerScrollEvent) {
                  _stopTrackpadFling();
                  final (nx, ny) = norm(signal.localPosition);
                  if (_controlEnabled) {
                    final wxRect = _hitTestWeChatGuard(targetDisplayId, nx, ny);
                    if (wxRect != null) {
                      _notifyWeChatBlocked(
                        '已拦截微信窗口滚轮操作（防踢线保护中）',
                        rect: wxRect,
                      );
                      return;
                    }
                  }
                  final shiftHorizontal =
                      signal.scrollDelta.dx == 0.0 &&
                      HardwareKeyboard.instance.isShiftPressed;
                  final rawDx = shiftHorizontal
                      ? signal.scrollDelta.dy
                      : signal.scrollDelta.dx;
                  final rawDy = shiftHorizontal ? 0.0 : signal.scrollDelta.dy;
                  // Normalize Flutter desktop pixel scroll deltas to Win32
                  // WHEEL_DELTA (120) notches with sub-unit carry so high-res
                  // smooth scroll deltas never round down to 0 in native SendInput.
                  final unitsX = rawDx + _wheelSignalCarryX;
                  final unitsY = -rawDy + _wheelSignalCarryY;
                  final wholeX = unitsX.round();
                  final wholeY = unitsY.round();
                  _wheelSignalCarryX = unitsX - wholeX;
                  _wheelSignalCarryY = unitsY - wholeY;
                  if (wholeX == 0 && wholeY == 0) return;
                  _coalescer?.add(
                    PointerScrollEvent(
                      displayId: targetDisplayId,
                      dx: wholeX / 120.0,
                      dy: wholeY / 120.0,
                    ),
                  );
                }
              },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Texture(textureId: _textureId!),
                    if (_wechatGuardEnabled && _blockedWeChatRect != null)
                      Positioned(
                        left: _blockedWeChatRect!.left * w,
                        top: _blockedWeChatRect!.top * h,
                        width: (_blockedWeChatRect!.width * w).clamp(40.0, w),
                        height: (_blockedWeChatRect!.height * h).clamp(32.0, h),
                        child: IgnorePointer(
                          child: Container(
                            decoration: BoxDecoration(
                              color: const Color(0xFFF59E0B).withValues(
                                alpha: 0.14,
                              ),
                              border: Border.all(
                                color: const Color(0xFFF59E0B),
                                width: 2,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            alignment: Alignment.topCenter,
                            padding: const EdgeInsets.only(top: 10),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xEB111827),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: const Color(0xFFF59E0B),
                                ),
                              ),
                              child: const Text(
                                '已拦截微信窗口操作（防踢线保护中，可点顶部「微信防误触」临时关闭）',
                                style: TextStyle(
                                  color: Color(0xFFFDE68A),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ScreenIconToggle extends StatelessWidget {
  const _ScreenIconToggle({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
    this.busy = false,
    this.dimmed = false,
    this.activeColor = const Color(0xFF38BDF8),
    this.level = 0.0,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;
  final bool busy;
  final bool dimmed;
  final Color activeColor;
  final double level;

  @override
  Widget build(BuildContext context) {
    final boost = active ? (level * 0.22).clamp(0.0, 0.22) : 0.0;
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 250),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: busy ? null : onTap,
        child: MouseRegion(
          cursor: busy ? SystemMouseCursors.basic : SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: 28,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active
                  ? activeColor.withValues(alpha: 0.20 + boost)
                  : AppColors.windowCanvas.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: active
                    ? activeColor.withValues(alpha: 0.62 + boost)
                    : AppColors.border,
              ),
            ),
            child: busy
                ? SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: activeColor,
                    ),
                  )
                : Icon(
                    icon,
                    size: 14.5,
                    color: active
                        ? activeColor
                        : (dimmed
                              ? AppColors.textMuted.withValues(alpha: 0.42)
                              : AppColors.textMuted),
                  ),
          ),
        ),
      ),
    );
  }
}

class _ScreenToolChip extends StatelessWidget {
  const _ScreenToolChip({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF38BDF8).withValues(alpha: 0.18)
                : AppColors.windowCanvas.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.5)
                  : AppColors.border,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? AppColors.textPrimary : AppColors.textMuted,
              fontSize: 11,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}
