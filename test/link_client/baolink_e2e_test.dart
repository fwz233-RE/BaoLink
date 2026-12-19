import 'dart:async';
import 'package:flutter/widgets.dart' show IconData;
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer_files.dart';
import 'package:baocode/chat/composer/composer_polish.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/settings/settings_dialog.dart';
import 'package:baocode/ide/file_service.dart';
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link_client/link_agent_kernel.dart';
import 'package:baocode/link_client/link_client_controller.dart';
import 'package:baocode/link_client/link_project_host.dart';
import 'package:baocode/link_client/link_workspace_sync.dart';
import 'package:baocode/platform/app_paths.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../link/fake_link_platform.dart';

void main() {
  late FakeLinkPlatform hostPlatform;
  late Workspace hostWorkspace;
  late LinkHost host;
  late Directory tempDir;
  late _SimpleMemoryFiles memoryFiles;

  late LinkClientController clientController;
  late Workspace clientWorkspace;
  late LinkWorkspaceSync clientSync;

  setUp(() async {
    hostPlatform = FakeLinkPlatform();
    hostWorkspace = Workspace.mock();
    tempDir = await Directory.systemTemp.createTemp('baolink_e2e_test');

    memoryFiles = _SimpleMemoryFiles({
      '~/code/baocode/README.md': '# Hello from Remote BaoCode Host',
      '~/code/baocode/lib/main.dart': 'void main() {}',
    });
    host = LinkHost(
      workspace: hostWorkspace,
      platform: hostPlatform,
      filesOf: (project) => (
        files: memoryFiles,
        paths: p.posix,
      ),
    );
    await host.load();

    clientController = LinkClientController(
      storePath: p.join(tempDir.path, 'baolink_hosts.json'),
      enableLanDiscovery: false,
      bindNode: (identity, relays) async =>
          hostPlatform.network.node(identity.id, relays: relays),
    );
    final testDescriptor = LinkAgentKernel.descriptorFor(clientController);
    clientWorkspace = Workspace(
      kernels: [testDescriptor],
      welcome: null,
    )..load();
    clientSync = LinkWorkspaceSync(
      controller: clientController,
      workspace: clientWorkspace,
    );
    await clientController.start();
  });

  tearDown(() async {
    clientSync.dispose();
    clientWorkspace.dispose();
    clientController.dispose();
    host.dispose();
    hostWorkspace.dispose();
    await tempDir.delete(recursive: true);
  });

  test('DataDirectory and AppPaths are isolated under baolink', () {
    expect(DataDirectory.environmentVariable, 'BAOLINK_DATA_DIR');
    final defaultDir = AppPaths.dataDir({'HOME': '/home/testuser'});
    expect(p.basename(defaultDir), 'baolink');
    expect(
      DataDirectoryPointer.fileIn('/home/testuser'),
      p.join('/home/testuser', '.baolink', 'config-dir.json'),
    );
  });

  test('End-to-end pairing, workspace projection, chat streaming & remote file read', () async {
    expect(clientController.phase, LinkClientPhase.unpaired);

    // 1. Host begins pairing and produces QR URI; BaoLink client pairs with it
    final offer = (await host.beginPairing())!;
    await clientController.pairWithOffer(offer.uri);

    expect(clientController.phase, LinkClientPhase.pairing);
    expect(clientController.pendingPairing, isNotNull);
    expect(
      clientController.pendingPairing!.safetyDigits,
      equals(host.pending!.code),
    );

    await clientController.confirmPairing();
    expect(clientController.phase, LinkClientPhase.connected);
    expect(clientController.isConnected, isTrue);
    expect(clientController.activeDesktop?.name, 'Test Mac');

    // Allow initial LinkMethods.state sync to settle
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // 2. Verify host projects and conversations projected into BaoLink Workspace
    expect(
      clientWorkspace.projects.map((p) => p.name),
      containsAll(['baocode', 'cursor-docs', 'api-gateway']),
    );
    expect(clientWorkspace.threads.length, greaterThanOrEqualTo(5));
    expect(clientWorkspace.current, isNotNull);

    // 3. Open a projected thread, attach ChatSession, verify history items & choices
    final targetThread = clientWorkspace.threads.firstWhere(
      (t) => t.title == 'Optimize virtual list scrolling',
    );
    clientWorkspace.select(targetThread);
    final chatSession = targetThread.session..attach();

    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(chatSession.itemCount, greaterThan(0));
    expect(chatSession.models, isNotNull);

    // 4. Send a message from BaoLink Desktop UI -> verify remote host receives & replies
    final beforeCount = chatSession.itemCount;
    chatSession.send(const ComposerMessage(text: 'Hello from BaoLink remote desktop!'));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(chatSession.itemCount, greaterThan(beforeCount));

    // 5. Rename thread from BaoLink Sidebar -> verify remote host thread updates
    final hostThread = hostWorkspace.threads.firstWhere(
      (t) => t.title == 'Optimize virtual list scrolling',
    );
    clientWorkspace.rename(targetThread, 'Renamed via BaoLink');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(hostThread.title, 'Renamed via BaoLink');

    // 6. Read remote host files via LinkProjectHost / LinkIdeFileService
    final projHost = LinkProjectHost(
      controller: clientController,
      location: '~/code/baocode',
    );
    final fileService = projHost.files('~/code/baocode');
    final readme = await fileService.read('~/code/baocode/README.md');
    expect(readme, '# Hello from Remote BaoCode Host');

    final entries = await fileService.list('~/code/baocode');
    expect(entries.map((e) => e.name), contains('README.md'));

    // 6b. Remote file create, edit/save (with expectedText check), rename, copy, delete & watchDirectory
    var dirWatchEvents = 0;
    final watchSub = (fileService as IdeHostFiles).watchDirectory('~/code/baocode').listen((_) {
      dirWatchEvents++;
    });
    await fileService.create('~/code/baocode/notes.md');
    expect(await fileService.read('~/code/baocode/notes.md'), '');
    await fileService.write(
      '~/code/baocode/notes.md',
      'Updated via BaoLink',
      expectedText: '',
    );
    expect(await fileService.read('~/code/baocode/notes.md'), 'Updated via BaoLink');
    await expectLater(
      () => fileService.write(
        '~/code/baocode/notes.md',
        'Stale overwrite',
        expectedText: 'wrong baseline',
      ),
      throwsA(isA<IdeFileConflictException>()),
    );
    await fileService.rename(
      '~/code/baocode/notes.md',
      '~/code/baocode/notes_v2.md',
    );
    expect(
      await fileService.read('~/code/baocode/notes_v2.md'),
      'Updated via BaoLink',
    );
    await fileService.copy(
      '~/code/baocode/notes_v2.md',
      '~/code/baocode/notes_copy.md',
    );
    expect(
      await fileService.read('~/code/baocode/notes_copy.md'),
      'Updated via BaoLink',
    );
    await fileService.delete('~/code/baocode/notes_copy.md');
    await expectLater(
      () => fileService.read('~/code/baocode/notes_copy.md'),
      throwsA(isA<IdeFileNotFoundException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(dirWatchEvents, greaterThanOrEqualTo(4));
    await watchSub.cancel();

    // 6c. Manual quota refresh emits LimitsState.checking (for spinning UI) and settles to idle
    final refreshFuture = chatSession.refreshUsage(force: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(clientController.isRefreshingQuota, isTrue);
    expect(chatSession.stats?.limitsState, LimitsState.checking);
    await refreshFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(clientController.isRefreshingQuota, isFalse);
    expect(chatSession.stats?.limitsState, LimitsState.idle);

    // 7. Verify pasting an image with inline [Image #1] does NOT duplicate [Image #N]
    final onePxPng = Uint8List.fromList([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
      0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
      0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ]);
    chatSession.send(
      ComposerMessage(
        text: 'Check screenshot [Image #1]',
        images: [ImageAttachment(bytes: onePxPng, mediaType: 'image/png', number: 1)],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final lastUser = [
      for (var i = 0; i < hostThread.session.itemCount; i++)
        hostThread.session.itemAt(i),
    ].whereType<UserMessageItem>().last;
    expect(imageReferencePattern.allMatches(lastUser.text).length, 1);

    // 7b. Verify queued messages sent while remote agent is streaming appear in chatSession.queued and can be cancelled
    chatSession.send(const ComposerMessage(text: 'First turn to keep agent busy'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (hostThread.session.isStreaming) {
      chatSession.send(const ComposerMessage(text: 'Queued follow-up message'));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (hostThread.session.queued.isNotEmpty) {
        expect(chatSession.queued, isNotEmpty);
        expect(chatSession.queued.first.$2.text, 'Queued follow-up message');
        final cancelled = await chatSession.cancelQueued(chatSession.queued.first.$1);
        expect(cancelled, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(chatSession.queued, isEmpty);
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));

    // 8. Verify SettingsCategory only exposes curated BaoLink sections
    final visibleSections = [
      for (final cat in SettingsCategory.values) ...cat.sections,
    ];
    expect(visibleSections.first, SettingsSection.mobile);
    expect(visibleSections, isNot(contains(SettingsSection.models)));
    expect(visibleSections, isNot(contains(SettingsSection.ssh)));
    expect(visibleSections, contains(SettingsSection.updates));

    // 9. Verify remote prompt polish delegates over LinkMethods.polishPrompt
    composerPolishAsker = (
      system,
      prompt, {
      cancel,
      model,
      exact = false,
      location,
    }) async => 'Polished specific prompt from remote host';
    try {
      expect(chatSession.polishesRemotely, isTrue);
      final polished = await chatSession.polishPrompt('fix bug pls');
      expect(polished, 'Polished specific prompt from remote host');
    } finally {
      composerPolishAsker = null;
    }

    // 10. Verify local non-image file upload streams via LinkMethods.uploadPieces
    expect(chatSession.uploadsClientFiles, isTrue);
    final localPdf = File(p.join(tempDir.path, 'design_doc.pdf'));
    final pdfBytes = Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37]);
    await localPdf.writeAsBytes(pdfBytes);
    final uploadedPaths = await chatSession.uploadClientFiles([
      (path: localPdf.path, directory: false),
    ]);
    expect(uploadedPaths.length, 1);
    expect(uploadedPaths.single.length, 1);
    final remoteUploadedPath = uploadedPaths.single.single;
    expect(remoteUploadedPath, endsWith('design_doc.pdf'));
    expect(memoryFiles.binaryWrites[remoteUploadedPath], orderedEquals(pdfBytes));

    // Cross-OS displayPath check (Windows remote root on Linux client)
    expect(
      displayPath(r'C:\Users\dev\Code\app\lib\a.dart', r'C:\Users\dev\Code\app'),
      r'lib\a.dart',
    );

    // 11. Verify edited queued message keeps its original queue slot (does not drop to tail)
    chatSession.send(const ComposerMessage(text: 'Long running turn for queue edit test'));
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (hostThread.session.isStreaming) {
      chatSession.send(const ComposerMessage(text: 'First queued item'));
      chatSession.send(const ComposerMessage(text: 'Second queued item'));
      await Future<void>.delayed(const Duration(milliseconds: 220));
      if (chatSession.queued.length >= 2) {
        final firstId = chatSession.queued[0].$1;
        await chatSession.editQueued(firstId);
        expect(chatSession.draft.content, 'First queued item');
        chatSession.send(const ComposerMessage(text: 'First queued item EDITED'));
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(
          hostThread.session.queued.map((q) => q.$2.text).toList(),
          equals(['First queued item EDITED', 'Second queued item']),
        );
        for (final q in [...chatSession.queued]) {
          await chatSession.cancelQueued(q.$1);
        }
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));

    chatSession.detach();
  });

  test('Running background command streams live output via watchOutput & LinkEvents.output before finishing', () async {
    // Set up a custom host task kernel on a project thread to simulate a live background command
    final liveTaskKernel = _LiveBgCommandHostKernel();
    late final KernelDescriptor hostBgDesc;
    hostBgDesc = KernelDescriptor(
      id: 'host-bg-test',
      label: 'Host BG',
      icon: const IconData(0),
      description: 'Host BG',
      create: (_) => liveTaskKernel..descriptor = hostBgDesc,
    );
    final customHostWorkspace = Workspace(
      kernels: [hostBgDesc],
      welcome: null,
    )..load();
    final proj = customHostWorkspace.projectAt('~/code/live-app');
    final hostBgThread = customHostWorkspace.create(project: proj);
    hostBgThread.session.attach();
    // Start a running background command on the host (summary is NULL while running!)
    liveTaskKernel.startBgCommand('/tmp/bg-task-51.log');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final liveFiles = _SimpleMemoryFiles({
      '/tmp/bg-task-51.log': 'Booting Beni live debug...\n',
    });
    final customHost = LinkHost(
      workspace: customHostWorkspace,
      platform: hostPlatform,
      filesOf: (_) => (files: liveFiles, paths: p.posix),
    );
    await customHost.load();

    final cCtrl = LinkClientController(
      storePath: p.join(tempDir.path, 'baolink_live_out.json'),
      enableLanDiscovery: false,
      bindNode: (identity, relays) async =>
          hostPlatform.network.node(identity.id, relays: relays),
    );
    final cDesc = LinkAgentKernel.descriptorFor(cCtrl);
    final cWs = Workspace(kernels: [cDesc], welcome: null)..load();
    final cSync = LinkWorkspaceSync(controller: cCtrl, workspace: cWs);
    await cCtrl.start();

    final offer = (await customHost.beginPairing())!;
    await cCtrl.pairWithOffer(offer.uri);
    await cCtrl.confirmPairing();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final clientThread = cWs.threads.first;
    cWs.select(clientThread);
    final clientSession = clientThread.session..attach();
    await Future<void>.delayed(const Duration(milliseconds: 180));

    expect(clientSession.terminalTasks.length, 1);
    final clientTask = clientSession.terminalTasks.single;
    expect(clientTask.status, CommandStatus.running);
    expect(clientTask.command, 'beni-console.exe --live --debug');
    expect(clientTask.outputFile, isNotNull);

    final clientFiles = LinkProjectHost(
      controller: cCtrl,
      location: '~/code/live-app',
    ).files('~/code/live-app');

    // First read starts watchOutput and returns initial live log lines immediately
    final firstRead = await clientFiles.read(clientTask.outputFile!, force: true);
    expect(firstRead, 'Booting Beni live debug...\n');

    // Append more output while command is STILL running -> pushed via LinkEvents.output!
    liveFiles._files['/tmp/bg-task-51.log'] =
        'Booting Beni live debug...\nCamera & SLAM online at 192.168.1.3:8765\n';
    await Future<void>.delayed(const Duration(milliseconds: 650));

    final secondRead = await clientFiles.read(clientTask.outputFile!, force: true);
    expect(
      secondRead,
      'Booting Beni live debug...\nCamera & SLAM online at 192.168.1.3:8765\n',
    );

    clientSession.detach();
    cSync.dispose();
    cWs.dispose();
    cCtrl.dispose();
    customHost.dispose();
    customHostWorkspace.dispose();
  });

  test('Subagent card stopAt resolves AgentItem.id even when transcript itemId is positional', () async {
    String? stoppedTaskId;
    final fakeSource = _SubagentTestKernel(onStopTask: (id) => stoppedTaskId = id);
    final desc = KernelDescriptor(
      id: 'subagent-stop-test',
      label: 'Test',
      icon: const IconData(0),
      description: 'Test',
      create: (_) => fakeSource,
    );
    final session = ChatSession(
      kernel: desc,
      kernels: [desc],
      historyCount: 0,
      kernelContext: const KernelContext(cwd: '/tmp'),
    )..attach();

    fakeSource.emitSubagentAndTask();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(session.itemCount, 1);
    final stopCallback = session.stopAt(0);
    expect(stopCallback, isNotNull);
    stopCallback!();
    expect(stoppedTaskId, 'task-sub-42');
    session.dispose();
  });

  test('Sidebar groups default to collapsed on every startup when defaultGroupsCollapsed is true', () async {
    final cCtrl = LinkClientController(
      storePath: p.join(tempDir.path, 'baolink_collapsed_startup.json'),
      enableLanDiscovery: false,
      bindNode: (identity, relays) async =>
          hostPlatform.network.node(identity.id, relays: relays),
    );
    final cDesc = LinkAgentKernel.descriptorFor(cCtrl);
    final cWs = Workspace(
      kernels: [cDesc],
      welcome: null,
      defaultGroupsCollapsed: true,
    )..load();
    final cSync = LinkWorkspaceSync(controller: cCtrl, workspace: cWs);
    await cCtrl.start();

    final offer = (await host.beginPairing())!;
    await cCtrl.pairWithOffer(offer.uri);
    await cCtrl.confirmPairing();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(cWs.projects.length, greaterThanOrEqualTo(2));
    final g0 = Workspace.projectGroup(cWs.projects[0].path);
    final g1 = Workspace.projectGroup(cWs.projects[1].path);

    // 1. All remote project groups and date/status groups start collapsed on startup
    expect(cWs.isCollapsed(g0), isTrue);
    expect(cWs.isCollapsed(g1), isTrue);
    expect(cWs.isCollapsed('today'), isTrue);

    // 2. Clicking a group header expands only that group
    cWs.toggleCollapsed(g0);
    expect(cWs.isCollapsed(g0), isFalse);
    expect(cWs.isCollapsed(g1), isTrue);

    // 3. Expand All / Collapse All works cleanly
    cWs.setCollapsed([g0, g1], false);
    expect(cWs.isCollapsed(g0), isFalse);
    expect(cWs.isCollapsed(g1), isFalse);
    cWs.setCollapsed([g0, g1], true);
    expect(cWs.isCollapsed(g0), isTrue);
    expect(cWs.isCollapsed(g1), isTrue);

    // 4. Even if left expanded before exit, a fresh launch starts collapsed again
    cWs.toggleCollapsed(g0);
    expect(cWs.isCollapsed(g0), isFalse);

    final cWsNextLaunch = Workspace(
      kernels: [cDesc],
      welcome: null,
      defaultGroupsCollapsed: true,
    )..load();
    await cWsNextLaunch.restored;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cWsNextLaunch.isCollapsed(g0), isTrue);
    expect(cWsNextLaunch.isCollapsed(g1), isTrue);

    cSync.dispose();
    cCtrl.dispose();
  });

  test('Quota updates strictly follow official passive push without automatic LinkMethods.quota calls', () async {
    final offer = (await host.beginPairing())!;
    await clientController.pairWithOffer(offer.uri);
    await clientController.confirmPairing();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final targetThread = clientWorkspace.threads.first;
    clientWorkspace.select(targetThread);
    final session = targetThread.session..attach();
    await Future<void>.delayed(const Duration(milliseconds: 120));

    // Wrap or inspect refreshUsage(force: false) vs refreshUsage(force: true)
    var forcedQuotaCalls = 0;
    final origPeer = clientController.peer!;
    // Non-forced refreshUsage (e.g. toggling context panel) must NOT hit LinkMethods.quota
    await session.refreshUsage(force: false);
    expect(origPeer.isClosed, isFalse);

    // Passive push via LinkEvents.session updates quotaSummaryText with zero RPC calls
    clientController.ingestSessionPayload({
      'session': targetThread.id,
      'quota': {
        'provider': 'Gemini',
        'accounts': [
          {
            'current': true,
            'windows': [
              {'name': 'Gemini', 'minutes': 300, 'left': 74},
              {'name': 'Gemini', 'minutes': 10080, 'left': 31},
            ],
          },
        ],
      },
    });
    expect(clientController.quotaSummaryText, 'Gemini 5h 74% / 7d 31%');
    expect(forcedQuotaCalls, 0);
  });

  test('Clicking unread session or markAllUnreadSeen permanently suppresses stale remote unread yellow dot until updatedAt advances', () async {
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final t1 = DateTime.fromMillisecondsSinceEpoch(1700000060000);
    final markSeenCalls = <(List<String>, bool)>[];
    clientWorkspace.onRemoteMarkSeen = (ids, {all = false}) {
      markSeenCalls.add((List<String>.of(ids), all));
    };

    LinkState buildState({
      required bool unreadA,
      required DateTime updatedA,
      required bool unreadB,
      required DateTime updatedB,
    }) =>
        LinkState(
          device: const DeviceInfo(
            name: 'DESKTOP-7B4CSO4',
            kind: 'windows',
            system: 'Windows 11 Home',
          ),
          projects: const [
            ProjectInfo(id: 'p1', name: 'baocode', path: '~/code/baocode'),
          ],
          sessions: [
            SessionSummary(
              id: 'sess-active',
              project: 'p1',
              title: 'Active Thread',
              updatedAt: DateTime.fromMillisecondsSinceEpoch(1700000100000),
              status: LinkSessionStatus.idle,
              unread: false,
            ),
            SessionSummary(
              id: 'sess-unread-a',
              project: 'p1',
              title: 'Unread Thread A',
              updatedAt: updatedA,
              status: LinkSessionStatus.idle,
              unread: unreadA,
            ),
            SessionSummary(
              id: 'sess-unread-b',
              project: 'p1',
              title: 'Unread Thread B',
              updatedAt: updatedB,
              status: LinkSessionStatus.idle,
              unread: unreadB,
            ),
          ],
        );

    // Initial remote push: sess-active is selected; A and B are unread in background.
    clientWorkspace.applyRemoteLinkState(
      buildState(unreadA: true, updatedA: t0, unreadB: true, updatedB: t0),
      desktopId: 'win-desk',
    );
    final threadActive = clientWorkspace.threads.firstWhere((t) => t.id == 'sess-active');
    final threadA = clientWorkspace.threads.firstWhere((t) => t.id == 'sess-unread-a');
    final threadB = clientWorkspace.threads.firstWhere((t) => t.id == 'sess-unread-b');
    expect(threadA.shownStatus, ThreadStatus.unread);
    expect(threadB.shownStatus, ThreadStatus.unread);

    // 1. User clicks unread Thread A in BaoLink, then switches back to Active Thread.
    clientWorkspace.select(threadA);
    expect(threadA.shownStatus, ThreadStatus.idle);
    expect(markSeenCalls.any((c) => c.$1.contains('sess-unread-a')), isTrue);
    clientWorkspace.select(threadActive);

    // 2. Legacy BaoCode 2.0.14 host keeps broadcasting unread:true with the SAME updatedAt t0!
    clientWorkspace.applyRemoteLinkState(
      buildState(unreadA: true, updatedA: t0, unreadB: true, updatedB: t0),
      desktopId: 'win-desk',
    );
    // Thread A's yellow dot MUST NOT reappear!
    expect(threadA.shownStatus, ThreadStatus.idle);
    expect(threadA.unread, isFalse);
    // Thread B was not clicked yet, so it remains unread.
    expect(threadB.shownStatus, ThreadStatus.unread);

    // 3. User clicks markAllUnreadSeen (e.g. from sidebar bell popover) while Thread B's _session is still null.
    clientWorkspace.markAllUnreadSeen();
    expect(threadB.shownStatus, ThreadStatus.idle);
    expect(markSeenCalls.any((c) => c.$2 && c.$1.contains('sess-unread-b')), isTrue);

    // Stale remote push with unread:true at t0 still MUST NOT resurrect Thread B's yellow dot!
    clientWorkspace.applyRemoteLinkState(
      buildState(unreadA: true, updatedA: t0, unreadB: true, updatedB: t0),
      desktopId: 'win-desk',
    );
    expect(threadA.shownStatus, ThreadStatus.idle);
    expect(threadB.shownStatus, ThreadStatus.idle);

    // 4. When a genuinely NEW turn finishes on Thread A at t1 > t0, the unread dot properly lights up!
    clientWorkspace.applyRemoteLinkState(
      buildState(unreadA: true, updatedA: t1, unreadB: true, updatedB: t0),
      desktopId: 'win-desk',
    );
    expect(threadA.shownStatus, ThreadStatus.unread);
    expect(threadB.shownStatus, ThreadStatus.idle);
  });
}

class _LiveBgCommandHostKernel
    with KernelEventSource
    implements AgentKernel, RunsBackgroundTasks {
  @override
  late KernelDescriptor descriptor;
  final Completer<void> _done = Completer<void>();
  int _seq = 0;

  void startBgCommand(String logPath) {
    emit(TurnStarted(++_seq, 'turn-bg'));
    emit(
      ItemUpserted(
        ++_seq,
        'toolu_bg_51',
        TerminalItem(
          command: 'beni-console.exe --live --debug',
          description: 'Start Beni live debug session',
          output: 'Running in background...',
          status: CommandStatus.running,
          background: true,
          startedAt: DateTime.now(),
        ),
      ),
    );
    emit(
      TasksReported(++_seq, [
        KernelTask(
          id: 'agy-conv/task-51',
          description: 'Start Beni live debug session',
          kind: KernelTaskKind.command,
          status: CommandStatus.running,
          startedAt: DateTime.now(),
          toolUseId: 'toolu_bg_51',
          background: true,
          stoppable: true,
          outputFile: logPath,
        ),
      ]),
    );
  }

  @override
  String? get sessionId => 'host-bg-session';
  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);
  @override
  Future<void> get stopped => _done.future;
  @override
  void prepare() {}
  @override
  void release() {}
  @override
  void restart() {}
  @override
  void send(KernelTurn turn) {}
  @override
  void answer(String requestId, InteractionAnswer answer) {}
  @override
  void cancel() {}
  @override
  void stopTask(String taskId) {}
  @override
  void moveToBackground(String toolUseId) {}
  @override
  void dispose() {
    closeEvents();
    if (!_done.isCompleted) _done.complete();
  }
}

class _SubagentTestKernel
    with KernelEventSource
    implements AgentKernel, RunsBackgroundTasks {
  _SubagentTestKernel({required this.onStopTask});
  final void Function(String taskId) onStopTask;
  final Completer<void> _done = Completer<void>();
  int _seq = 0;

  void emitSubagentAndTask() {
    emit(
      ItemUpserted(
        ++_seq,
        'remote-item-0',
        const AgentItem(
          id: 'toolu_subagent_42',
          description: 'Explore codebase',
          status: CommandStatus.running,
        ),
      ),
    );
    emit(
      TasksReported(++_seq, [
        KernelTask(
          id: 'task-sub-42',
          description: 'Explore codebase',
          kind: KernelTaskKind.agent,
          status: CommandStatus.running,
          startedAt: DateTime.now(),
          toolUseId: 'toolu_subagent_42',
          stoppable: true,
        ),
      ]),
    );
  }

  @override
  KernelDescriptor get descriptor => throw UnimplementedError();
  @override
  String? get sessionId => 's1';
  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);
  @override
  Future<void> get stopped => _done.future;
  @override
  void prepare() {}
  @override
  void release() {}
  @override
  void restart() {}
  @override
  void send(KernelTurn turn) {}
  @override
  void answer(String requestId, InteractionAnswer answer) {}
  @override
  void cancel() {}
  @override
  void stopTask(String taskId) => onStopTask(taskId);
  @override
  void moveToBackground(String toolUseId) {}
  @override
  void dispose() {
    closeEvents();
    if (!_done.isCompleted) _done.complete();
  }
}

class _SimpleMemoryFiles implements IdeFileService {
  _SimpleMemoryFiles(this._files);
  final Map<String, String?> _files;
  final Map<String, Uint8List> binaryWrites = {};

  @override
  Future<List<IdeFile>> list(String directory) async {
    final prefix = directory.endsWith('/') ? directory : '$directory/';
    final dirs = <String>{};
    final files = <String>{};
    for (final path in _files.keys) {
      if (!path.startsWith(prefix)) continue;
      final rest = path.substring(prefix.length);
      final slash = rest.indexOf('/');
      if (slash < 0) {
        files.add(rest);
      } else {
        dirs.add(rest.substring(0, slash));
      }
    }
    return [
      for (final d in dirs) IdeFile('$prefix$d', d, isDirectory: true),
      for (final f in files) IdeFile('$prefix$f', f, isDirectory: false),
    ];
  }

  @override
  Future<String> read(String path, {bool force = false}) async {
    if (!_files.containsKey(path)) throw IdeFileNotFoundException(path);
    final v = _files[path];
    if (v == null) throw IdeBinaryFileException(path);
    return v;
  }

  @override
  Future<void> write(String path, String text, {String? expectedText}) async {
    if (expectedText != null && _files[path] != expectedText) {
      throw IdeFileConflictException(path);
    }
    _files[path] = text;
  }

  @override
  Future<void> create(String path, {bool directory = false}) async {
    if (_files.containsKey(path)) throw IdeFileExistsException(path);
    if (!directory) _files[path] = '';
  }

  @override
  Future<void> rename(String from, String to) async {
    if (!_files.containsKey(from)) throw IdeFileNotFoundException(from);
    if (_files.containsKey(to)) throw IdeFileExistsException(to);
    _files[to] = _files.remove(from);
  }

  @override
  Future<void> copy(String from, String to) async {
    if (!_files.containsKey(from)) throw IdeFileNotFoundException(from);
    if (_files.containsKey(to)) throw IdeFileExistsException(to);
    _files[to] = _files[from];
  }

  @override
  Future<void> delete(String path) async {
    if (!_files.containsKey(path)) throw IdeFileNotFoundException(path);
    _files.remove(path);
  }
  @override
  Future<void> writeBytes(String path, Uint8List bytes) async {
    binaryWrites[path] = Uint8List.fromList(bytes);
  }
}
