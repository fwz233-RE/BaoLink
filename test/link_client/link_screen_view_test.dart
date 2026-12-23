import 'dart:async';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_screen/bao_screen.dart';
import 'package:baocode/link/mic_host_service.dart';
import 'package:baocode/link/screen_host_service.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/link_client/link_agent_kernel.dart';
import 'package:baocode/link_client/link_client_controller.dart';
import 'package:baocode/link_client/link_connection_bar.dart';
import 'package:baocode/link_client/link_mic_streamer.dart';
import 'package:baocode/link_client/link_screen_view.dart';
import 'package:flutter/gestures.dart' as gestures;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestLinkClientController extends LinkClientController {
  _TestLinkClientController(this._testPeer) : super(enableLanDiscovery: false);

  final LinkPeer _testPeer;

  @override
  LinkPeer? get peer => _testPeer;
}

class _FakeScreenHost extends BaoScreenHost {
  _FakeScreenHost() : super.base();

  final StreamController<EncodedVideoFrame> framesCtrl =
      StreamController<EncodedVideoFrame>.broadcast();
  final List<ScreenInputEvent> injected = [];
  int? lastCapturedDisplayId;
  int forceIdrUpdates = 0;

  @override
  Stream<EncodedVideoFrame> get frames => framesCtrl.stream;

  @override
  Future<ScreenPermissions> checkPermissions() async =>
      const ScreenPermissions(screen: true, input: true, platform: 'windows');

  @override
  Future<ScreenPermissions> requestPermissions({
    bool screen = true,
    bool input = false,
  }) => checkPermissions();

  @override
  Future<bool> openPermissionSettings(ScreenPermissionKind kind) async => true;

  @override
  Future<List<ScreenDisplay>> listDisplays() async => const [
    ScreenDisplay(
      id: 2,
      name: 'Main 4K',
      width: 1920,
      height: 1080,
      scale: 1.0,
      primary: true,
      active: true,
    ),
    ScreenDisplay(
      id: 5,
      name: 'Side Monitor',
      width: 1600,
      height: 900,
      scale: 1.0,
    ),
  ];

  @override
  Future<ScreenCaptureResult> startCapture({
    required int displayId,
    required int maxWidth,
    required int maxHeight,
    required int fps,
    required int bitrateKbps,
  }) async {
    lastCapturedDisplayId = displayId;
    return const ScreenCaptureResult(ok: true, width: 1920, height: 1080);
  }

  @override
  Future<bool> updateCapture({
    int? displayId,
    int? maxWidth,
    int? maxHeight,
    int? fps,
    int? bitrateKbps,
    bool? forceIdr,
  }) async {
    if (displayId != null) lastCapturedDisplayId = displayId;
    if (forceIdr ?? false) forceIdrUpdates++;
    return true;
  }

  @override
  Future<void> stopCapture() async {}

  @override
  Future<bool> injectInput(Uint8List payload) async {
    injected.add(ScreenInputEvent.fromNativePayload(payload));
    return true;
  }

  String clipboardText = 'remote-clip';
  final List<String> writtenClipboards = [];

  @override
  Future<String?> readClipboard() async => clipboardText;

  @override
  Future<bool> writeClipboard(String text) async {
    clipboardText = text;
    writtenClipboards.add(text);
    return true;
  }

  @override
  Future<void> dispose() async {
    await framesCtrl.close();
  }
}

class _FakeScreenViewer extends BaoScreenViewer {
  _FakeScreenViewer() : super.base();

  bool nextDecodeOk = true;
  int fedCount = 0;
  bool _disposed = false;

  @override
  int? get viewerId => 1;

  @override
  int? get textureId => 77;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<ScreenViewerHandle> initialize() async =>
      const ScreenViewerHandle(viewerId: 1, textureId: 77);

  @override
  Future<void> feedFrame(EncodedVideoFrame frame) async {
    await feedFrameDetailed(frame);
  }

  @override
  Future<({bool decoded, int width, int height})> feedFrameDetailed(
    EncodedVideoFrame frame,
  ) async {
    fedCount++;
    return (
      decoded: nextDecodeOk,
      width: nextDecodeOk ? frame.width : 0,
      height: nextDecodeOk ? frame.height : 0,
    );
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

void main() {
  testWidgets('LinkScreenView E2E handshake, decode gate, mouse & keyboard', (
    tester,
  ) async {
    final net = MemoryLinkNetwork();
    final hostNode = net.node('host-id');
    final clientNode = net.node('client-id');

    final fakeHost = _FakeScreenHost();
    final screenHostService = ScreenHostService(
      host: fakeHost,
      virtualDisplayIdleDisableDelay: Duration.zero,
    )..configure(allowView: true, allowControl: true);

    LinkPeer? serverPeer;
    final serverSub = hostNode.incoming.listen((conn) async {
      serverPeer = await LinkPeer.accept(
        conn,
        onChannel: (method, params, channel) => screenHostService.handleChannel(
          serverPeer!,
          'BaoLink',
          params,
          channel,
        ),
      );
    });

    LinkPeer? connectedClient;
    unawaited(() async {
      final c = await clientNode.connect(const LinkAddress('host-id'));
      connectedClient = await LinkPeer.connect(c);
    }());
    await tester.pump(const Duration(milliseconds: 50));
    final clientPeer = connectedClient!;
    await tester.pump(const Duration(milliseconds: 20));

    final ctrl = _TestLinkClientController(clientPeer);
    final fakeViewer = _FakeScreenViewer()..nextDecodeOk = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 960,
            height: 640,
            child: LinkScreenView(
              controller: ctrl,
              viewerFactory: () => fakeViewer,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 80));

    expect(fakeHost.lastCapturedDisplayId, 2);
    expect(find.text('Main 4K'), findsOneWidget);
    expect(find.text('Side Monitor'), findsOneWidget);

    // 1. Undecodable frame does NOT mount Texture and triggers forceIdr.
    fakeHost.framesCtrl.add(
      EncodedVideoFrame(
        flags: EncodedVideoFrame.flagIdr,
        width: 1920,
        height: 1080,
        tsMs: 10,
        nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 1, 2]),
      ),
    );
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byType(Texture), findsNothing);
    expect(fakeHost.forceIdrUpdates, greaterThanOrEqualTo(1));

    // 2. Decodable IDR mounts Texture.
    fakeViewer.nextDecodeOk = true;
    fakeHost.framesCtrl.add(
      EncodedVideoFrame(
        flags: EncodedVideoFrame.flagIdr,
        width: 1920,
        height: 1080,
        tsMs: 30,
        nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 3, 4]),
      ),
    );
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byType(Texture), findsOneWidget);

    // 3. Right mouse press -> frame update -> release preserves right button & displayId=2.
    final texCenter = tester.getCenter(find.byType(Texture));
    final gesture = await tester.createGesture(
      kind: gestures.PointerDeviceKind.mouse,
      buttons: gestures.kSecondaryMouseButton,
    );
    await gesture.down(texCenter);
    await tester.pump(const Duration(milliseconds: 20));
    fakeHost.framesCtrl.add(
      EncodedVideoFrame(
        flags: 0,
        width: 1920,
        height: 1080,
        tsMs: 50,
        nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x41, 5]),
      ),
    );
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 30));

    final btnEvents = fakeHost.injected.whereType<PointerButtonEvent>().toList();
    expect(btnEvents.length, 2);
    expect(btnEvents[0].displayId, 2);
    expect(btnEvents[0].button, ScreenPointerButton.right);
    expect(btnEvents[0].down, isTrue);
    expect(btnEvents[1].displayId, 2);
    expect(btnEvents[1].button, ScreenPointerButton.right);
    expect(btnEvents[1].down, isFalse);

    // 4. Scroll wheel 120px -> normalized to -1.0 notch.
    final pointer = TestPointer(9, gestures.PointerDeviceKind.mouse);
    pointer.hover(texCenter);
    await tester.sendEventToBinding(pointer.scroll(const Offset(60, 120)));
    await tester.pump(const Duration(milliseconds: 30));
    final scrollEv = fakeHost.injected.whereType<PointerScrollEvent>().single;
    expect(scrollEv.displayId, 2);
    expect(scrollEv.dx, closeTo(0.5, 0.01));
    expect(scrollEv.dy, closeTo(-1.0, 0.01));

    // 4b. Touchpad two-finger scroll (PointerPanZoomStart / Update / End).
    fakeHost.injected.clear();
    final trackpad = TestPointer(11, gestures.PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(trackpad.panZoomStart(texCenter));
    await tester.sendEventToBinding(
      trackpad.panZoomUpdate(texCenter, pan: const Offset(-30, -60)),
    );
    await tester.sendEventToBinding(
      trackpad.panZoomUpdate(texCenter, pan: const Offset(-30, -45)),
    );
    await tester.sendEventToBinding(
      trackpad.panZoomUpdate(texCenter, pan: const Offset(-30, -30)),
    );
    await tester.sendEventToBinding(trackpad.panZoomEnd());
    await tester.pump(const Duration(milliseconds: 30));
    final panScrolls = fakeHost.injected.whereType<PointerScrollEvent>().toList();
    expect(panScrolls.length, 3);
    expect(panScrolls[0].displayId, 2);
    expect(panScrolls[0].dx, closeTo(0.5, 0.01));
    expect(panScrolls[0].dy, closeTo(-1.0, 0.01));
    expect(panScrolls[1].dy, closeTo(0.25, 0.01));
    expect(panScrolls[2].dy, closeTo(0.25, 0.01));

    // 5. Bottom text input bar is removed and top toolbar renders 3 textless icon-only toggles.
    expect(find.byType(TextField), findsNothing);
    expect(find.text('键鼠直控: 开'), findsNothing);
    expect(find.text('微信防误触: 开'), findsNothing);
    expect(find.byKey(const Key('baolink_toggle_control')), findsOneWidget);
    expect(find.byKey(const Key('baolink_toggle_wechat_guard')), findsOneWidget);
    expect(find.byKey(const Key('baolink_toggle_mic')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    ctrl.dispose();
    unawaited(clientPeer.close());
    unawaited(serverPeer?.close() ?? Future.value());
    unawaited(serverSub.cancel());
    screenHostService.dispose();
    unawaited(clientNode.close());
    unawaited(hostNode.close());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets(
    'LinkScreenView bidirectional clipboard syncs remote mouse/key copy to Linux and Linux copy to remote paste',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1650, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var localClipboard = 'initial-linux-clip';
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        switch (call.method) {
          case 'Clipboard.getData':
            return <String, Object?>{'text': localClipboard};
          case 'Clipboard.setData':
            final args = call.arguments as Map<Object?, Object?>?;
            localClipboard = (args?['text'] as String?) ?? '';
            return null;
          default:
            return null;
        }
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final net = MemoryLinkNetwork();
      final hostNode = net.node('host-clip');
      final clientNode = net.node('client-clip');

      final fakeHost = _FakeScreenHost()..clipboardText = 'stale-win-clip';
      final screenHostService = ScreenHostService(
        host: fakeHost,
        virtualDisplayIdleDisableDelay: Duration.zero,
      )..configure(allowView: true, allowControl: true);

      LinkPeer? serverPeer;
      final serverSub = hostNode.incoming.listen((conn) async {
        serverPeer = await LinkPeer.accept(
          conn,
          onRequest: (method, params) async => switch (method) {
            LinkMethods.screenClipboardRead => <String, Object?>{
              'text': await screenHostService.readClipboard(),
            },
            LinkMethods.screenClipboardWrite => <String, Object?>{
              'ok': await screenHostService.writeClipboard(
                params['text'] as String? ?? '',
                paste: params['paste'] == true,
              ),
            },
            _ => throw LinkRemoteException('unknown', method),
          },
          onChannel: (method, params, channel) =>
              screenHostService.handleChannel(
                serverPeer!,
                'BaoLink',
                params,
                channel,
              ),
        );
      });

      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(const LinkAddress('host-clip'));
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 60));
      final clientPeer = connectedClient!;

      final ctrl = _TestLinkClientController(clientPeer);
      final fakeViewer = _FakeScreenViewer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1600,
              height: 800,
              child: LinkScreenView(
                controller: ctrl,
                viewerFactory: () => fakeViewer,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      fakeHost.framesCtrl.add(
        EncodedVideoFrame(
          flags: EncodedVideoFrame.flagIdr,
          width: 1920,
          height: 1080,
          tsMs: 10,
          nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 1, 2]),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(Texture), findsOneWidget);

      // 1. Initial local Linux clipboard is synced to remote without clobbering Linux.
      expect(localClipboard, 'initial-linux-clip');
      expect(fakeHost.clipboardText, 'initial-linux-clip');

      // 2. Clicking "复制" inside the remote Windows desktop (mouse pointer up)
      //    automatically pulls the updated remote clipboard to Linux!
      final texCenter = tester.getCenter(find.byType(Texture));
      fakeHost.clipboardText = '远程桌面右键复制的文字';
      await tester.tapAt(texCenter);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 20));
      expect(localClipboard, '远程桌面右键复制的文字');
      expect(find.text('已同步远端剪贴板'), findsOneWidget);

      // 3. Toolbar '复制' chip triggers ShortcutEvent(copy) and pulls remote clipboard.
      fakeHost.clipboardText = '工具栏复制的新内容';
      await tester.tap(find.text('复制'));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        fakeHost.injected.whereType<ShortcutEvent>().any(
          (e) => e.shortcut == ScreenShortcut.copy,
        ),
        isTrue,
      );
      expect(localClipboard, '工具栏复制的新内容');

      // 4. Delayed/background remote copy syncs automatically via periodic poll.
      fakeHost.clipboardText = '远端后台终端复制输出';
      await tester.pump(const Duration(milliseconds: 1100));
      expect(localClipboard, '远端后台终端复制输出');

      // 5. Copying new text on Linux and pressing Ctrl+V syncs to remote BEFORE paste.
      fakeHost.injected.clear();
      localClipboard = '从Linux外部复制的代码';
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 60));
      expect(fakeHost.clipboardText, '从Linux外部复制的代码');
      expect(fakeHost.writtenClipboards.last, '从Linux外部复制的代码');
      expect(
        fakeHost.injected.whereType<ShortcutEvent>().any(
          (e) => e.shortcut == ScreenShortcut.paste,
        ),
        isTrue,
      );

      // 6. Copying a non-text file/image inside Windows (empty CF_UNICODETEXT)
      //    does NOT wipe Linux clipboard and is NOT overwritten on next paste.
      final writesBeforeFileCopy = fakeHost.writtenClipboards.length;
      fakeHost.clipboardText = '';
      await tester.pump(const Duration(milliseconds: 1100));
      expect(localClipboard, '从Linux外部复制的代码');

      fakeHost.injected.clear();
      await tester.tap(find.text('粘贴'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(fakeHost.writtenClipboards.length, writesBeforeFileCopy);
      expect(
        fakeHost.injected.whereType<ShortcutEvent>().any(
          (e) => e.shortcut == ScreenShortcut.paste,
        ),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      ctrl.dispose();
      unawaited(clientPeer.close());
      unawaited(serverPeer?.close() ?? Future.value());
      unawaited(serverSub.cancel());
      screenHostService.dispose();
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'LinkScreenView WeChat guard blocks exposed WeChat clicks/keys, allows overlapping front windows, and toggles off/on',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1650, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final net = MemoryLinkNetwork();
      final hostNode = net.node('host-wx');
      final clientNode = net.node('client-wx');

      final fakeHost = _FakeScreenHost();
      final screenHostService = ScreenHostService(
        host: fakeHost,
        virtualDisplayIdleDisableDelay: Duration.zero,
      )..configure(allowView: true, allowControl: true);

      LinkPeer? serverPeer;
      final serverSub = hostNode.incoming.listen((conn) async {
        serverPeer = await LinkPeer.accept(
          conn,
          onChannel: (method, params, channel) =>
              screenHostService.handleChannel(
                serverPeer!,
                'BaoLink',
                params,
                channel,
              ),
        );
      });

      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(const LinkAddress('host-wx'));
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 60));
      final clientPeer = connectedClient!;

      final ctrl = _TestLinkClientController(clientPeer);
      final fakeViewer = _FakeScreenViewer();
      final guardCtrl = StreamController<WeChatGuardSnapshot>.broadcast();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1600,
              height: 800,
              child: LinkScreenView(
                controller: ctrl,
                viewerFactory: () => fakeViewer,
                enableWeChatBoundsServer: false,
                wechatGuardStream: guardCtrl.stream,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      fakeHost.framesCtrl.add(
        EncodedVideoFrame(
          flags: EncodedVideoFrame.flagIdr,
          width: 1920,
          height: 1080,
          tsMs: 10,
          nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 1, 2]),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(Texture), findsOneWidget);
      expect(find.byTooltip('微信防误触: 开（远程模式由被控端本机守护）'), findsOneWidget);

      // Feed a live Z-order snapshot:
      // - Top layer: Chrome/Editor standing in front on left side (0.05..0.40, 0.10..0.90)
      // - Behind it: WeChat window spanning (0.20..0.80, 0.15..0.85)
      final snap = WeChatGuardSnapshot.tryParseJsonLine(
        '{"v":1,"fg":true,"mons":[{"p":true,"w":1920,"h":1080,"layers":['
        '{"wx":false,"l":0.05,"t":0.10,"r":0.40,"b":0.90},'
        '{"wx":true,"l":0.20,"t":0.15,"r":0.80,"b":0.85}'
        ']}]}',
      )!;
      guardCtrl.add(snap);
      await tester.pump(const Duration(milliseconds: 20));

      final texRect = tester.getRect(find.byType(Texture));

      // 1. Clicking exposed WeChat region (nx=0.60, ny=0.50) is BLOCKED (0 events sent!).
      fakeHost.injected.clear();
      await tester.tapAt(
        Offset(
          texRect.left + texRect.width * 0.60,
          texRect.top + texRect.height * 0.50,
        ),
      );
      await tester.pump(const Duration(milliseconds: 30));
      expect(fakeHost.injected.whereType<PointerButtonEvent>(), isEmpty);
      // Center overlay reminder is shown; duplicate top-right toolbar notice is NOT shown!
      expect(
        find.text('已拦截微信窗口操作（防踢线保护中，可点顶部「微信防误触」临时关闭）'),
        findsOneWidget,
      );
      expect(
        find.text('已拦截微信窗口点击（防踢线保护中，可点「微信防误触」临时关闭）'),
        findsNothing,
      );

      // 2. Clicking non-WeChat window standing IN FRONT of WeChat (nx=0.25, ny=0.50) IS ALLOWED!
      fakeHost.injected.clear();
      await tester.tapAt(
        Offset(
          texRect.left + texRect.width * 0.25,
          texRect.top + texRect.height * 0.50,
        ),
      );
      await tester.pump(const Duration(milliseconds: 30));
      expect(fakeHost.injected.whereType<PointerButtonEvent>().length, 2);

      // 3. Because fg=true (WeChat is foreground), keyboard input is BLOCKED!
      fakeHost.injected.clear();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.pump(const Duration(milliseconds: 30));
      expect(fakeHost.injected.whereType<KeyCodeEvent>(), isEmpty);

      // 4. Toggling icon-only WeChat guard button temporarily allows clicking WeChat.
      await tester.tap(find.byKey(const Key('baolink_toggle_wechat_guard')));
      await tester.pump(const Duration(milliseconds: 30));
      expect(find.byTooltip('微信防误触: 关（仅关闭客户端红框拦截）'), findsOneWidget);

      fakeHost.injected.clear();
      await tester.tapAt(
        Offset(
          texRect.left + texRect.width * 0.60,
          texRect.top + texRect.height * 0.50,
        ),
      );
      await tester.pump(const Duration(milliseconds: 30));
      expect(fakeHost.injected.whereType<PointerButtonEvent>().length, 2);

      await guardCtrl.close();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      ctrl.dispose();
      unawaited(clientPeer.close());
      unawaited(serverPeer?.close() ?? Future.value());
      unawaited(serverSub.cancel());
      screenHostService.dispose();
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'LinkConnectionBar displays inline Gemini quota after path/RTT and renders top-right settings gear',
    (tester) async {
      final parsed = LinkClientController.formatRemoteQuotaSummary({
        'provider': 'Antigravity',
        'accounts': [
          {
            'name': 'ym***@gmail.com',
            'current': true,
            'windows': [
              {'name': 'Gemini', 'minutes': 300, 'left': 87},
            ],
          },
        ],
      });
      expect(parsed?.isGemini, isTrue);
      expect(parsed?.text, 'Gemini 5h 87%');

      // Claude / non-Gemini provider quotas must never show in the header bar.
      final claudeParsed = LinkClientController.formatRemoteQuotaSummary({
        'provider': 'Claude',
        'accounts': [
          {
            'current': true,
            'windows': [
              {'name': 'Claude', 'minutes': 300, 'left': 62},
            ],
          },
        ],
      });
      expect(claudeParsed, isNull);

      // Antigravity payloads containing both Gemini and Claude windows only keep Gemini.
      final mixedParsed = LinkClientController.formatRemoteQuotaSummary({
        'provider': 'Antigravity',
        'accounts': [
          {
            'current': true,
            'windows': [
              {'name': 'Gemini', 'minutes': 300, 'left': 80},
              {'name': 'Claude', 'minutes': 300, 'left': 40},
              {'name': 'Gemini', 'minutes': 10080, 'left': 25},
            ],
          },
        ],
      });
      expect(mixedParsed?.isGemini, isTrue);
      expect(mixedParsed?.text, 'Gemini 5h 80% / 7d 25%');

      final net = MemoryLinkNetwork();
      final clientNode = net.node('bar-client');
      final hostNode = net.node('bar-host');
      final serverSub = hostNode.incoming.listen((conn) async {
        await LinkPeer.accept(conn);
      });
      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(const LinkAddress('bar-host'));
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 50));

      final ctrl = _HeaderTestController(connectedClient!);
      ctrl.ingestSessionPayload({
        'session': 's-gemini',
        'choices': [
          {'kind': 'model', 'selected': 'gemini-4-carbon'},
        ],
        'quota': {
          'provider': 'Antigravity',
          'accounts': [
            {
              'current': true,
              'windows': [
                {'name': 'Gemini', 'minutes': 300, 'left': 87},
              ],
            },
          ],
        },
      });

      var openedSettings = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LinkConnectionBar(
              controller: ctrl,
              onOpenSettings: () => openedSettings++,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.textContaining(
          'DESKTOP-7B4CSO4 (Windows 11 Home)  ·  P2P 加密直连 · 13 ms  ·  Gemini 5h 87%',
        ),
        findsOneWidget,
      );

      expect(find.text('工作台'), findsOneWidget);
      expect(find.text('远程屏幕直控'), findsOneWidget);
      expect(find.text('同步'), findsNothing);

      final gearFinder = find.byTooltip('设置');
      expect(gearFinder, findsOneWidget);
      await tester.tap(gearFinder);
      await tester.pump();
      expect(openedSettings, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
      unawaited(connectedClient!.close());
      unawaited(serverSub.cancel());
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(milliseconds: 50));
    },
  );

  testWidgets(
    'LinkScreenView microphone icon toggle streams real-time 48kHz PCM over LinkMethods.micStream and stops cleanly',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1650, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final net = MemoryLinkNetwork();
      final hostNode = net.node('host-mic');
      final clientNode = net.node('client-mic');

      final fakeHost = _FakeScreenHost();
      final screenHostService = ScreenHostService(
        host: fakeHost,
        virtualDisplayIdleDisableDelay: Duration.zero,
      )..configure(allowView: true, allowControl: true);

      final receivedMicFrames = <Uint8List>[];
      int? receivedRate;
      int? receivedChannels;
      final micHostService = MicHostService(
        onFrameForTest: (frame, rate, channels) {
          receivedMicFrames.add(Uint8List.fromList(frame));
          receivedRate = rate;
          receivedChannels = channels;
        },
      );

      LinkPeer? serverPeer;
      final serverSub = hostNode.incoming.listen((conn) async {
        serverPeer = await LinkPeer.accept(
          conn,
          onChannel: (method, params, channel) {
            if (method == LinkMethods.micStream) {
              return micHostService.handleChannel(serverPeer!, params, channel);
            }
            return screenHostService.handleChannel(
              serverPeer!,
              'BaoLink',
              params,
              channel,
            );
          },
        );
      });

      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(const LinkAddress('host-mic'));
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 60));
      final clientPeer = connectedClient!;

      final ctrl = _TestLinkClientController(clientPeer);
      final fakeViewer = _FakeScreenViewer();
      final fakeMic = _FakeMicCapturer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1600,
              height: 800,
              child: LinkScreenView(
                controller: ctrl,
                viewerFactory: () => fakeViewer,
                micCapturerFactory: () => fakeMic,
                enableWeChatBoundsServer: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byTooltip('麦克风传入电脑: 关'), findsOneWidget);
      await tester.tap(find.byKey(const Key('baolink_toggle_mic')));
      await tester.pump(const Duration(milliseconds: 60));

      expect(fakeMic.started, isTrue);
      expect(find.byTooltip('麦克风传入电脑: 开'), findsOneWidget);

      final sampleFrame = Uint8List(1920);
      final bd = ByteData.sublistView(sampleFrame);
      for (var i = 0; i < 960; i++) {
        bd.setInt16(i * 2, (i.isEven ? 9000 : -9000), Endian.little);
      }
      fakeMic.emitFrame(sampleFrame);
      await tester.pump(const Duration(milliseconds: 60));

      expect(receivedRate, 48000);
      expect(receivedChannels, 1);
      expect(receivedMicFrames.length, 1);
      expect(receivedMicFrames.single.length, 1920);

      // Toggle mic off -> stops capturer and closes channel cleanly.
      await tester.tap(find.byKey(const Key('baolink_toggle_mic')));
      await tester.pump(const Duration(milliseconds: 60));
      expect(fakeMic.started, isFalse);
      expect(find.byTooltip('麦克风传入电脑: 关'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      ctrl.dispose();
      micHostService.dispose();
      unawaited(clientPeer.close());
      unawaited(serverPeer?.close() ?? Future.value());
      unawaited(serverSub.cancel());
      screenHostService.dispose();
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'Remote relay mode shows LAN-only mic tooltip and immediate notice without blocking',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1650, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final net = MemoryLinkNetwork();
      final hostNode = net.node('host-relay-mic');
      final clientNode = net.node('client-relay-mic');
      final fakeHost = _FakeScreenHost();
      final screenHostService = ScreenHostService(
        host: fakeHost,
        virtualDisplayIdleDisableDelay: Duration.zero,
      )..configure(allowView: true, allowControl: true);

      LinkPeer? serverPeer;
      final serverSub = hostNode.incoming.listen((conn) async {
        serverPeer = await LinkPeer.accept(
          conn,
          onChannel: (method, params, channel) {
            if (method == LinkMethods.screenStream) {
              return screenHostService.handleChannel(
                serverPeer!,
                'BaoLink',
                params,
                channel,
              );
            }
            throw const LinkRemoteException(
              LinkErrors.unsupported,
              'unsupported',
            );
          },
        );
      });

      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(
          const LinkAddress('host-relay-mic'),
        );
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 60));
      final clientPeer = connectedClient!;

      final controller = _HeaderTestController(
        clientPeer,
        testPath: const LinkPath(
          LinkPathKind.relay,
          rtt: Duration(milliseconds: 48),
          relay: 'https://relay.example',
        ),
      );
      final fakeViewer = _FakeScreenViewer();
      final fakeMic = _FakeMicCapturer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1600,
              height: 800,
              child: LinkScreenView(
                controller: controller,
                viewerFactory: () => fakeViewer,
                micCapturerFactory: () => fakeMic,
                enableWeChatBoundsServer: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byTooltip('麦克风传入电脑（仅同 Wi-Fi 局域网可用）'), findsOneWidget);

      await tester.tap(find.byKey(const Key('baolink_toggle_mic')));
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.text('远程麦克风仅支持同 Wi-Fi 局域网直连（微信防误触已在被控电脑本机生效）'),
        findsOneWidget,
      );
      expect(fakeMic.started, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      screenHostService.dispose();
      unawaited(clientPeer.close());
      unawaited(serverPeer?.close() ?? Future.value());
      unawaited(serverSub.cancel());
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'LinkConnectionBar restricts Remote Screen to same Wi-Fi and plays failed-jump bounce-back pill animation when remote',
    (tester) async {
      final net = MemoryLinkNetwork();
      final clientNode = net.node('bounce-client');
      final hostNode = net.node('bounce-host');
      final serverSub = hostNode.incoming.listen((conn) async {
        await LinkPeer.accept(conn);
      });
      LinkPeer? connectedClient;
      unawaited(() async {
        final c = await clientNode.connect(const LinkAddress('bounce-host'));
        connectedClient = await LinkPeer.connect(c);
      }());
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Remote relay connection: Remote Screen is blocked and pill jumps & bounces back.
      final relayCtrl = _HeaderTestController(
        connectedClient!,
        testPath: const LinkPath(
          LinkPathKind.relay,
          rtt: Duration(milliseconds: 42),
        ),
      );
      expect(relayCtrl.canUseRemoteScreen, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LinkConnectionBar(controller: relayCtrl),
          ),
        ),
      );
      await tester.pump();

      double currentPillProgress() => RenderSlidingPillTrackAccess.pillProgressOf(
        tester.renderObject(find.byKey(const Key('baolink_mode_pill_track'))),
      )!;

      expect(currentPillProgress(), closeTo(0.0, 0.001));
      expect(relayCtrl.mainMode, BaoLinkMainMode.workbench);

      // Tap "远程屏幕直控" while remote -> pill leaps halfway right, fails, recoils left, settles at 0.
      await tester.tap(find.byKey(const Key('baolink_tab_remote_screen')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 130));
      final peakJump = currentPillProgress();
      expect(peakJump, greaterThan(0.35));
      expect(peakJump, lessThan(0.65));
      expect(relayCtrl.mainMode, BaoLinkMainMode.workbench);

      // Mid-rebound cushion overshoot (< 0).
      await tester.pump(const Duration(milliseconds: 175));
      expect(currentPillProgress(), lessThan(-0.01));
      expect(relayCtrl.mainMode, BaoLinkMainMode.workbench);

      // Settles cleanly back at 0.0 ("工作台").
      await tester.pump(const Duration(milliseconds: 250));
      expect(currentPillProgress(), closeTo(0.0, 0.002));
      expect(relayCtrl.mainMode, BaoLinkMainMode.workbench);

      // 2. Same Wi-Fi (LinkPathKind.lan): Remote Screen switches smoothly to 1.0.
      final lanCtrl = _HeaderTestController(
        connectedClient!,
        testPath: const LinkPath(
          LinkPathKind.lan,
          rtt: Duration(milliseconds: 2),
        ),
      );
      expect(lanCtrl.canUseRemoteScreen, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LinkConnectionBar(controller: lanCtrl),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('baolink_tab_remote_screen')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(lanCtrl.mainMode, BaoLinkMainMode.remoteScreen);
      expect(currentPillProgress(), closeTo(1.0, 0.01));

      await tester.pumpWidget(const SizedBox.shrink());
      relayCtrl.dispose();
      lanCtrl.dispose();
      unawaited(connectedClient!.close());
      unawaited(serverSub.cancel());
      unawaited(clientNode.close());
      unawaited(hostNode.close());
      await tester.pump(const Duration(milliseconds: 50));
    },
  );

  test('validateClientUploadSizes blocks oversized files and batches before upload', () {
    // Normal files pass cleanly.
    expect(
      () => LinkAgentKernel.validateClientUploadSizes(const [
        (name: 'README.txt', size: 4096),
        (name: 'archive.zip', size: 40 * 1024 * 1024),
      ]),
      returnsNormally,
    );

    // Single file > 100 MB (e.g. 4.5 GB image) is blocked immediately.
    expect(
      () => LinkAgentKernel.validateClientUploadSizes(const [
        (name: 'FIRST-LOGIN.txt', size: 277),
        (name: 'userdata-linux.img', size: 4500 * 1024 * 1024),
      ]),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('userdata-linux.img'), contains('已阻止上传')),
        ),
      ),
    );

    // Multiple files each <= 100 MB but total > 200 MB are also blocked.
    expect(
      () => LinkAgentKernel.validateClientUploadSizes(const [
        (name: 'part1.bin', size: 80 * 1024 * 1024),
        (name: 'part2.bin', size: 80 * 1024 * 1024),
        (name: 'part3.bin', size: 80 * 1024 * 1024),
      ]),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('总大小过大'),
        ),
      ),
    );
  });

  test('reconcileRemoteGoal clears stale host goal and tracks newer /goal after model switch', () {
    final t0 = DateTime(2026, 12, 20, 19, 20, 13);
    final t1 = DateTime(2026, 12, 20, 19, 57, 10);
    final t2 = DateTime(2026, 12, 20, 19, 57, 57);
    final staleHostGoal = KernelGoal(
      '@"要塞围城_unpacked/" old goal',
      state: GoalState.active,
      setAt: t0,
    );

    final cleared = reconcileRemoteGoal(
      hostGoal: staleHostGoal,
      items: [
        UserMessageItem(text: '/goal clear', sentAt: t1),
        AssistantTextItem(
          '已清除长任务模式。\n<!-- GOAL_CANCELLED -->',
          at: t1,
        ),
      ],
    );
    expect(cleared, isNull);

    final replaced = reconcileRemoteGoal(
      hostGoal: staleHostGoal,
      items: [
        UserMessageItem(text: '/goal clear', sentAt: t1),
        AssistantTextItem(
          '已清除长任务模式。\n<!-- GOAL_CANCELLED -->',
          at: t1,
        ),
        UserMessageItem(
          text: '/goal 优化地图场景，火还有各种干员的攻击动作。',
          sentAt: t2,
        ),
      ],
    );
    expect(replaced, isNotNull);
    expect(replaced!.condition, '优化地图场景，火还有各种干员的攻击动作。');
    expect(replaced.state, GoalState.active);
    expect(replaced.setAt, t2);

    final freshHost = KernelGoal(
      '优化地图场景，火还有各种干员的攻击动作。',
      state: GoalState.active,
      checks: 3,
      lastReason: 'Still polishing fire effects',
      setAt: t2,
    );
    final kept = reconcileRemoteGoal(
      hostGoal: freshHost,
      items: [
        UserMessageItem(
          text: '/goal 优化地图场景，火还有各种干员的攻击动作。',
          sentAt: t2,
        ),
      ],
    );
    expect(kept, same(freshHost));
    expect(kept!.checks, 3);

    final optimisticClear = reconcileRemoteGoal(
      hostGoal: staleHostGoal,
      items: const [],
      localOverride: (cleared: true, condition: null, at: t1),
    );
    expect(optimisticClear, isNull);
  });
}

class _FakeMicCapturer extends MicPcmCapturer {
  final StreamController<Uint8List> _ctrl =
      StreamController<Uint8List>.broadcast();
  bool started = false;

  @override
  int get sampleRate => 48000;

  @override
  int get channels => 1;

  @override
  Stream<Uint8List> get frames => _ctrl.stream;

  void emitFrame(Uint8List frame) => _ctrl.add(frame);

  @override
  Future<void> start() async {
    started = true;
  }

  @override
  Future<void> stop() async {
    started = false;
  }
}

class _HeaderTestController extends LinkClientController {
  _HeaderTestController(
    this._testPeer, {
    this.testPath = const LinkPath(
      LinkPathKind.direct,
      rtt: Duration(milliseconds: 13),
    ),
  }) : super(enableLanDiscovery: false);

  final LinkPeer _testPeer;
  final LinkPath testPath;
  final PairedDesktop _desktop = PairedDesktop(
    key: Uint8List(32),
    name: 'DESKTOP-7B4CSO4',
    kind: 'windows',
    system: 'Windows 11 Home',
    laptop: false,
    relays: const [],
    addrs: const [],
    direct: true,
    pairedAt: DateTime.fromMillisecondsSinceEpoch(0),
    lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
  );

  @override
  LinkPeer? get peer => _testPeer;

  @override
  PairedDesktop? get activeDesktop => _desktop;

  @override
  LinkClientPhase get phase => LinkClientPhase.connected;

  @override
  LinkPath get currentPath => testPath;
}
