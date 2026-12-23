import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../chat/chat_models.dart';
import '../chat/composer/composer_polish.dart'
    show ComposerPolishException;
import '../chat/rewind_files_setting.dart';
import '../ide/file_service.dart' show TransferCancelledException;
import '../kernel/agent_kernel.dart';
import '../kernel/claude_code/claude_haiku.dart'
    show ClaudeHaikuCancelled;
import '../kernel/kernel_event.dart';
import '../kernel/kernel_types.dart';
import '../link/chat_codec.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';
import 'link_interaction_decoder.dart';
import 'link_project_registry.dart';
import 'link_task_output_manager.dart';

/// Capability interface allowing `ChatSession` to delegate file-change review
/// (list, Keep, Undo, and Original snapshot for Diff) directly to the remote
/// BaoCode desktop over `baocode/link/2`.
abstract interface class ManagesRemoteChanges {
  List<FileChange> get remoteFileChanges;
  Future<void> keepRemoteChanges([List<String>? paths]);
  Future<void> undoRemoteChanges([List<String>? paths]);
  Future<String?> readRemoteOriginal(String path);
}

/// `SessionCatalog` backed by the connected remote desktop's `LinkState`.
class LinkRemoteCatalog implements SessionCatalog {
  const LinkRemoteCatalog(this.controller);

  final LinkClientController controller;

  @override
  Future<List<ProjectRecord>> projects() async {
    final state = controller.remoteState;
    if (state == null) return const [];
    LinkProjectRegistry.instance.update(state.projects);
    final byProj = <String, List<SessionRecord>>{
      for (final p in state.projects) p.id: <SessionRecord>[],
    };
    final pathById = {for (final p in state.projects) p.id: p.path};
    for (final s in state.sessions) {
      final cwd = pathById[s.project];
      if (cwd == null) continue;
      byProj[s.project]?.add(
        SessionRecord(
          id: s.id,
          title: s.title,
          updatedAt: s.updatedAt,
          cwd: cwd,
        ),
      );
    }
    return [
      for (final p in state.projects)
        ProjectRecord(path: p.path, sessions: byProj[p.id] ?? const []),
    ];
  }

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    final all = await projects();
    return all.where((p) => p.path == cwd).firstOrNull?.sessions ?? const [];
  }

  @override
  Future<void> delete(String id) async {
    final peer = controller.peer;
    if (peer == null || peer.isClosed) return;
    try {
      await peer.call(LinkMethods.delete, {'session': id});
    } on Object {
      // Ignore if already deleted on remote host.
    }
  }
}

/// `AgentKernel` implementation that projects a remote BaoCode session over
/// `baocode/link/2` (`LinkPeer` + `LinkSessionMirror` + `ChatCodec`).
class LinkAgentKernel
    with KernelEventSource
    implements
        AgentKernel,
        SelectsModel,
        SelectsMode,
        SelectsPermission,
        SelectsEffort,
        SelectsContextSize,
        SelectsFast,
        StartsPlans,
        ProvidesCommands,
        SuggestsFiles,
        ReportsContext,
        ReportsUsage,
        RunsBackgroundTasks,
        QueuesMessages,
        RewindsConversation,
        RenamesSession,
        AcceptsImages,
        LoadsHistory,
        PolishesPrompts,
        UploadsClientFiles,
        ManagesRemoteChanges {
  LinkAgentKernel({
    required this.descriptor,
    required this.context,
    required this.controller,
  }) : _sessionId = context.resume?.id {
    _eventSub = controller.events.listen(_onLinkEvent);
    controller.addListener(_onControllerChanged);
    _lastPeer = controller.peer;
  }

  static KernelDescriptor buildDescriptor(LinkClientController controller) {
    late final KernelDescriptor desc;
    return desc = KernelDescriptor(
      id: 'baolink-remote',
      label: 'BaoLink Remote',
      icon: Codicons.remote,
      description: 'Remote BaoCode desktop session over baocode/link/2',
      supportsRemote: true,
      isBuiltin: true,
      catalog: LinkRemoteCatalog(controller),
      create: (ctx) => LinkAgentKernel(
        descriptor: desc,
        context: ctx,
        controller: controller,
      ),
    );
  }

  static KernelDescriptor? _cachedDescriptor;
  static LinkClientController? _cachedController;
  static KernelDescriptor descriptorFor(LinkClientController controller) {
    if (!identical(_cachedController, controller)) {
      _cachedController = controller;
      _cachedDescriptor = buildDescriptor(controller);
    }
    return _cachedDescriptor!;
  }

  @override
  final KernelDescriptor descriptor;
  final KernelContext context;
  final LinkClientController controller;

  String? _sessionId;
  LinkPeer? _lastPeer;
  List<LinkExtension> _lastRemoteExtensions = const [];
  List<KernelCommand>? _commandsCache;
  StreamSubscription<LinkEvent>? _eventSub;
  final Completer<void> _stopped = Completer<void>();

  bool _attached = false;
  bool _opening = false;
  bool _openedOnce = false;
  bool _loadingHistory = false;
  bool _hasEarlier = false;
  bool _loadingEarlier = false;
  bool _disposed = false;

  bool _live = false;
  int _turnCounter = 0;
  int _earlierCounter = 0;
  final List<String> _itemIds = [];
  final List<ChatItem?> _syncedItems = [];
  ({bool cleared, String? condition, DateTime at})? _localGoalOverride;
  final Set<String> _queuedIds = {};
  String? _lastQueuedSig;
  String? _activeInteractionId;
  bool _pendingStartPlan = false;
  ({int index, bool? revertFiles})? _pendingRewindEdit;

  int _contextWindow = 200000;
  List<RateLimitWindow> _accountLimits = const [];
  String? _usageAccount;
  bool _refreshingQuota = false;
  bool _lastCtrlRefreshingQuota = false;
  List<FileChange> _remoteChanges = const [];
  List<String>? _cachedProjectFiles;
  DateTime? _cachedFilesAt;

  late final _RemoteChoiceSource _modelChoice = _RemoteChoiceSource(
    kind: 'model',
    onPick: (id) => _choose('model', id),
  );
  late final _RemoteChoiceSource _modeChoice = _RemoteChoiceSource(
    kind: 'mode',
    onPick: (id) => _choose('mode', id),
  );
  late final _RemoteChoiceSource _permissionChoice = _RemoteChoiceSource(
    kind: 'permission',
    onPick: (id) => _choose('permission', id),
  );
  late final _RemoteModelSetting _effortSetting = _RemoteModelSetting(
    kind: 'effort',
    onPick: (_, id) => _choose('effort', id),
  );
  late final _RemoteModelSetting _contextSetting = _RemoteModelSetting(
    kind: 'context',
    onPick: (_, id) => _choose('context', id),
  );
  late final _RemoteModelSetting _fastSetting = _RemoteModelSetting(
    kind: 'fast',
    toggle: true,
    onPick: (_, id) => _choose('fast', id),
  );

  @override
  String? get sessionId => _sessionId;

  String? get _projectId =>
      LinkProjectRegistry.instance.projectIdForPath(context.cwd) ??
      controller.remoteState?.projects.firstOrNull?.id;

  @override
  KernelHealth get health {
    if (controller.isConnected) {
      return const KernelHealth(KernelHealthStatus.ready);
    }
    if (controller.phase == LinkClientPhase.connecting ||
        controller.phase == LinkClientPhase.reconnecting ||
        controller.phase == LinkClientPhase.initializing) {
      return const KernelHealth(KernelHealthStatus.starting);
    }
    return KernelHealth(
      KernelHealthStatus.failed,
      message: controller.errorMessage ?? '未连接到被控电脑',
    );
  }

  @override
  KernelChoiceSource get model => _modelChoice;
  @override
  KernelChoiceSource get mode => _modeChoice;
  @override
  KernelChoiceSource get permission => _permissionChoice;
  @override
  ModelSetting get effort => _effortSetting;
  @override
  ModelSetting get contextSize => _contextSetting;
  @override
  ModelSetting get fast => _fastSetting;
  static const List<KernelCommand> _builtinSlashCommands = [
    KernelCommand('compact', '压缩并总结当前对话上下文以释放空间', Codicons.fold),
    KernelCommand('clear', '清空当前对话上下文', Codicons.clearAll),
    KernelCommand('plan', '制定分步执行计划', Codicons.checklist),
    KernelCommand('goal', '设定目标并持续执行直到完成', Codicons.target),
    KernelCommand('schedule', '创建定时任务或一次性提醒', Codicons.clock),
    KernelCommand('browser', '调用浏览器浏览或操作网页', Codicons.globe),
    KernelCommand('grill-me', '通过交互问答对齐方案与设计细节', Codicons.commentDiscussion),
    KernelCommand('teamwork', '多智能体协作处理复杂任务', Codicons.organization),
    KernelCommand('learn', '总结并持久化本次经验或配置', Codicons.book),
    KernelCommand('boost', '深度思考、多角度规划与严格验证', Codicons.sparkle),
  ];

  @override
  List<KernelCommand> get commands => _commandsCache ??= _buildCommands();

  List<KernelCommand> _buildCommands() {
    final result = <KernelCommand>[..._builtinSlashCommands];
    final seen = <String>{for (final c in result) c.name};
    final cwd = context.cwd;
    for (final ext in controller.remoteExtensions) {
      if (ext.kind != 'skill' || ext.enabled == false) continue;
      if (ext.project != null && cwd != null && ext.project != cwd) continue;
      if (!seen.add(ext.name)) continue;
      result.add(
        KernelCommand(
          ext.name,
          ext.description,
          Codicons.wand,
        ),
      );
    }
    return List.unmodifiable(result);
  }

  @override
  int get contextWindow => _contextWindow;
  @override
  List<RateLimitWindow> get accountLimits => _accountLimits;
  @override
  String? get usageAccount => _usageAccount;
  @override
  bool get loadingHistory => _loadingHistory;
  @override
  bool get hasEarlierHistory => _hasEarlier;
  @override
  bool get loadingEarlier => _loadingEarlier;
  @override
  List<FileChange> get remoteFileChanges => _remoteChanges;
  @override
  Future<void> get stopped => _stopped.future;

  void _onControllerChanged() {
    if (_disposed) return;
    final currentPeer = controller.peer;
    if (!identical(currentPeer, _lastPeer)) {
      _lastPeer = currentPeer;
      _opening = false;
      if (currentPeer != null && (_attached || _openedOnce)) {
        unawaited(_ensureFollowed());
      }
    }
    final remoteExts = controller.remoteExtensions;
    if (!identical(remoteExts, _lastRemoteExtensions)) {
      _lastRemoteExtensions = remoteExts;
      _commandsCache = null;
      emitInfoChanged();
    }
    final ctrlRefreshing = controller.isRefreshingQuota;
    if (ctrlRefreshing != _lastCtrlRefreshingQuota) {
      _lastCtrlRefreshingQuota = ctrlRefreshing;
      if (!_refreshingQuota && _sessionId != null) {
        emit(
          StatsReported(
            nextSeq,
            UsageStats(
              limits: _accountLimits,
              account: _usageAccount,
              limitsState: ctrlRefreshing
                  ? LimitsState.checking
                  : LimitsState.idle,
            ),
          ),
        );
      }
    }
    emitInfoChanged();
  }

  @override
  void prepare() {
    if (_disposed) return;
    _attached = true;
    unawaited(_ensureFollowed());
  }

  @override
  void release() {
    _attached = false;
  }

  @override
  void restart() {
    controller.reconnectNow();
  }

  Future<void> _ensureFollowed() async {
    if (_disposed || _opening) return;
    final peer = controller.peer;
    if (peer == null || peer.isClosed) return;

    _opening = true;
    if (!_openedOnce && _sessionId != null) {
      _loadingHistory = true;
      emitInfoChanged();
    }
    try {
      if (_sessionId == null) {
        final projId = _projectId;
        if (projId == null) return;
        final draftRes = await peer.call(LinkMethods.draft, {
          'project': projId,
        });
        if (_disposed) return;
        if (draftRes case {'session': final String draftedId}
            when draftedId.isNotEmpty) {
          _sessionId = draftedId;
        }
      }
      final id = _sessionId;
      if (id == null) return;
      _openedOnce = true;
      controller.markSessionFollowed(id);
      unawaited(controller.ensureRemoteExtensionsLoaded());
      final opened = await peer.call(LinkMethods.open, {
        'session': id,
        'window': 120,
      });
      if (!_disposed && opened is Map<String, Object?>) {
        controller.ingestSessionPayload(opened);
      }
    } on Object catch (error) {
      debugPrint('LinkAgentKernel open failed ($_sessionId): $error');
    } finally {
      _opening = false;
      if (_loadingHistory) {
        _loadingHistory = false;
        if (!_disposed) emitInfoChanged();
      }
    }
  }

  void _onLinkEvent(LinkEvent event) {
    if (_disposed) return;
    final id = _sessionId;
    if (id == null) return;

    switch (event.name) {
      case LinkEvents.session:
        if (event.data case final Map<String, Object?> map
            when map['session'] == id) {
          _applySessionUpdate(LinkSessionUpdate.fromJson(map));
        }
      case LinkEvents.earlier:
        if (event.data case final Map<String, Object?> map
            when map['session'] == id) {
          _applyEarlier(map);
        }
      case LinkEvents.resync:
        if (event.data case final Map<String, Object?> map
            when map['session'] == id) {
          _opening = false;
          unawaited(_ensureFollowed());
        }
    }
  }

  void _applyEarlier(Map<String, Object?> map) {
    final rawItems = (map['items'] as List?) ?? const [];
    _hasEarlier = map['earlier'] == true;
    final prepended = <(String, ChatItem)>[];
    final newIds = <String>[];
    final newItems = <ChatItem?>[];
    for (final raw in rawItems) {
      final itemId = 'earlier-${++_earlierCounter}';
      newIds.add(itemId);
      final decoded = ChatCodec.decode(raw);
      if (decoded == null || decoded is LiveStatusItem) {
        newItems.add(null);
        continue;
      }
      newItems.add(decoded);
      prepended.add((itemId, decoded));
    }
    if (newIds.isNotEmpty) {
      _itemIds.insertAll(0, newIds);
      _syncedItems.insertAll(0, newItems);
    }
    if (prepended.isNotEmpty) {
      emit(HistoryPrepended(nextSeq, prepended));
    } else {
      emitInfoChanged();
    }
  }

  void _applySessionUpdate(LinkSessionUpdate update) {
    if (_loadingHistory) _loadingHistory = false;
    if (update.earlier != null) _hasEarlier = update.earlier!;

    // 1. Update choices (model, mode, permission, effort, context, fast)
    for (final choice in update.choices) {
      final opts = _mapOptions(choice.kind, choice.options);
      switch (choice.kind) {
        case 'model':
          _modelChoice.updateFromRemote(opts, choice.selected);
        case 'mode':
          _modeChoice.updateFromRemote(opts, choice.selected);
        case 'permission':
          _permissionChoice.updateFromRemote(opts, choice.selected);
        case 'effort':
          _effortSetting.updateFromRemote(opts, choice.selected);
        case 'context':
          _contextSetting.updateFromRemote(opts, choice.selected);
        case 'fast':
          _fastSetting.updateFromRemote(opts, choice.selected);
      }
    }

    // 2. Start turn before item upserts if remote session became live
    if (update.live && !_live) {
      _live = true;
      _turnCounter++;
      emit(TurnStarted(nextSeq, 'remote-turn-$_turnCounter'));
    }

    // 3. Reconcile items from `update.start` .. `update.count`
    final start = update.start.clamp(0, _itemIds.length);
    while (_itemIds.length < update.count) {
      _itemIds.add('remote-item-${_itemIds.length}');
      _syncedItems.add(null);
    }

    TurnOutput? trailingLiveOutput;
    var effectiveCount = update.count;

    for (var offset = 0; offset < update.items.length; offset++) {
      final idx = start + offset;
      if (idx >= update.count) break;
      final decoded = ChatCodec.decode(update.items[offset]);
      if (decoded is LiveStatusItem && idx == update.count - 1) {
        trailingLiveOutput = decoded.output;
        effectiveCount = update.count - 1;
        break;
      }
      if (decoded == null) continue;
      if (idx < _syncedItems.length) _syncedItems[idx] = decoded;
      final isLast = update.live && idx == update.count - 1;
      emit(ItemUpserted(nextSeq, _itemIds[idx], decoded, streaming: isLast));
    }

    // Remove surplus items (e.g. after a rewind/edit or stripped LiveStatusItem)
    while (_itemIds.length > effectiveCount) {
      final removedId = _itemIds.removeLast();
      if (_syncedItems.isNotEmpty) _syncedItems.removeLast();
      emit(ItemRemoved(nextSeq, removedId));
    }

    if (trailingLiveOutput != null) {
      emit(OutputReported(nextSeq, trailingLiveOutput));
    }

    // 4. Pending approvals / ask_question cards
    final decodedReq = LinkInteractionDecoder.decodeRequest(update.interaction);
    if (decodedReq != null) {
      if (_activeInteractionId != null &&
          _activeInteractionId != decodedReq.id) {
        emit(InteractionResolved(nextSeq, _activeInteractionId!));
      }
      _activeInteractionId = decodedReq.id;
      emit(InteractionRequested(nextSeq, decodedReq));
    } else if (_activeInteractionId != null) {
      final prevId = _activeInteractionId!;
      _activeInteractionId = null;
      emit(InteractionResolved(nextSeq, prevId));
    }

    // 5. File changes for Keep / Undo / Diff review bar
    final rootPath = context.cwd;
    final pathCtx = rootPath == null
        ? null
        : LinkProjectRegistry.pathsFor(rootPath);
    _remoteChanges = [
      for (final ch in update.changes)
        if (ch['path'] case final String relPath when relPath.isNotEmpty)
          FileChange(
            path: (rootPath != null &&
                    pathCtx != null &&
                    !pathCtx.isAbsolute(relPath))
                ? pathCtx.normalize(pathCtx.join(rootPath, relPath))
                : relPath,
            added: (ch['added'] as num?)?.toInt() ?? 0,
            removed: (ch['removed'] as num?)?.toInt() ?? 0,
          ),
    ];

    // 6. Background tasks
    final outputMgr = LinkTaskOutputManager.forController(controller);
    outputMgr.syncTasks(_sessionId, update.tasks);
    final mappedTasks = [
      for (final t in update.tasks)
        KernelTask(
          id: t.id,
          description: t.description,
          kind: switch (t.kind) {
            'command' => KernelTaskKind.command,
            'agent' => KernelTaskKind.agent,
            _ => KernelTaskKind.other,
          },
          status: switch (t.status) {
            'running' => CommandStatus.running,
            'failed' => CommandStatus.failed,
            'stopped' => CommandStatus.failed,
            _ => CommandStatus.succeeded,
          },
          startedAt: t.startedAt,
          toolUseId: t.toolUseId,
          command: t.command,
          stoppable: t.stoppable,
          summary: t.summary,
          outputFile: (t.output && _sessionId != null)
              ? LinkTaskOutputManager.uriFor(_sessionId!, t.id)
              : null,
        ),
    ];
    emit(TasksReported(nextSeq, mappedTasks));

    // 7. Goal (`/goal`): reconcile host-reported Claude goal_status with
    // newer `/goal` commands & assistant markers in the transcript (needed
    // when a session switches to a plugin/Gemini model that handles `/goal`
    // without rewriting Claude Code's `goal_status` attachment).
    final hostGoal = switch (update.goal) {
      final Map<String, Object?> g => KernelGoal(
        g['condition'] as String? ?? '',
        state: GoalState.values.asNameMap()[g['state']] ?? GoalState.active,
        checks: (g['checks'] as num?)?.toInt() ?? 0,
        lastReason: g['reason'] as String?,
        setAt: switch (g['setAt']) {
          final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
          _ => null,
        },
        duration: switch (g['duration']) {
          final int ms => Duration(milliseconds: ms),
          _ => null,
        },
        tokens: (g['tokens'] as num?)?.toInt(),
      ),
      _ => null,
    };
    if (_localGoalOverride case final ov?) {
      final hostFresh = hostGoal?.setAt != null &&
          hostGoal!.setAt!.isAfter(ov.at.add(const Duration(seconds: 1)));
      final hostCleared = ov.cleared && hostGoal == null;
      final hostMatched = !ov.cleared &&
          hostGoal != null &&
          hostGoal.condition.trim() == ov.condition?.trim();
      if (hostFresh || hostCleared || hostMatched) {
        _localGoalOverride = null;
      }
    }
    final reconciledGoal = reconcileRemoteGoal(
      hostGoal: hostGoal,
      items: _syncedItems,
      localOverride: _localGoalOverride,
    );
    emit(GoalReported(nextSeq, reconciledGoal));

    // 8. Context window usage
    if (update.context case final Map<String, Object?> ctx) {
      final win = (ctx['window'] as num?)?.toInt() ?? _contextWindow;
      final used = (ctx['used'] as num?)?.toInt() ?? 0;
      if (win > 0) _contextWindow = win;
      final segments = <ContextSegment>[
        for (final part in (ctx['parts'] as List?) ?? const [])
          if (part
              case {
                'part': final String label,
                'tokens': final num tok,
              } when tok > 0)
            ContextSegment(label, tok.toInt()),
      ];
      emit(
        UsageReported(
          nextSeq,
          ContextUsage(window: _contextWindow, used: used, segments: segments),
        ),
      );
    }

    // 9. Quota / rate-limit windows
    if (update.quota case final Map<String, Object?> q) {
      final windows = <RateLimitWindow>[];
      String? accountName;
      for (final acc in (q['accounts'] as List?) ?? const []) {
        if (acc is! Map) continue;
        final isCurrent = acc['current'] == true || accountName == null;
        if (isCurrent) accountName = acc['name'] as String?;
        if (acc['current'] == true || windows.isEmpty) {
          for (final w in (acc['windows'] as List?) ?? const []) {
            if (w is! Map) continue;
            final leftPct = (w['left'] as num?)?.toDouble();
            if (leftPct == null) continue;
            final mins = (w['minutes'] as num?)?.toInt();
            final label = mins == null
                ? 'Quota'
                : (mins >= 1440 ? '${mins ~/ 1440}d' : '${mins ~/ 60}h');
            final resets = switch (w['resets']) {
              final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
              _ => null,
            };
            windows.add(
              RateLimitWindow(
                label,
                ((100.0 - leftPct) / 100.0).clamp(0.0, 1.0),
                resetsAt: resets,
              ),
            );
          }
        }
      }
      _accountLimits = windows;
      _usageAccount = accountName;
      emit(
        StatsReported(
          nextSeq,
          UsageStats(
            limits: windows,
            account: accountName,
            limitsState: (_refreshingQuota || controller.isRefreshingQuota)
                ? LimitsState.checking
                : LimitsState.idle,
          ),
        ),
      );
    }

    // 9b. Queued messages waiting above the composer
    if (update.queued case final List<Map<String, Object?>> rawQueued) {
      final hasOptimistic = _queuedIds.any((k) => k.startsWith('optimistic-'));
      final sig = jsonEncode(rawQueued);
      if (hasOptimistic || sig != _lastQueuedSig) {
        _lastQueuedSig = sig;
        final incomingIds = <String>[];
        for (final entry in rawQueued) {
          final qId = entry['id'] as String?;
          if (qId == null || qId.isEmpty) continue;
          final decoded = ChatCodec.decode(entry['item']);
          if (decoded is! UserMessageItem) continue;
          final queuedItem = decoded.queued
              ? decoded
              : UserMessageItem(
                  text: decoded.text,
                  queued: true,
                  images: decoded.images,
                  sentAt: decoded.sentAt,
                  fromAgent: decoded.fromAgent,
                  fromSession: decoded.fromSession,
                );
          incomingIds.add(qId);
          _queuedIds.add(qId);
          emit(ItemUpserted(nextSeq, qId, queuedItem));
        }
        final incomingSet = incomingIds.toSet();
        final gone = [
          for (final oldId in _queuedIds)
            if (!incomingSet.contains(oldId)) oldId,
        ];
        for (final oldId in gone) {
          _queuedIds.remove(oldId);
          emit(ItemRemoved(nextSeq, oldId));
        }
        if (incomingIds.length > 1) {
          emit(QueueReordered(nextSeq, incomingIds));
        }
      }
    } else if (_queuedIds.isNotEmpty) {
      _lastQueuedSig = null;
      final gone = _queuedIds.toList();
      _queuedIds.clear();
      for (final oldId in gone) {
        emit(ItemRemoved(nextSeq, oldId));
      }
    }

    // 10. End turn if remote session finished streaming
    if (!update.live && _live) {
      _live = false;
      emit(TurnEnded(nextSeq, 'remote-turn-$_turnCounter'));
    }

    emitInfoChanged();
  }

  List<KernelOption> _mapOptions(String kind, List<LinkOption> raw) {
    final groups = <String, KernelOptionGroup>{};
    IconData iconFor(String k) => switch (k) {
      'model' => Codicons.sparkle,
      'mode' => Codicons.layers,
      'permission' => Codicons.shield,
      'effort' => Codicons.pulse,
      'context' => Codicons.database,
      'fast' => Codicons.zap,
      _ => Codicons.circleFilled,
    };
    return [
      for (final opt in raw)
        KernelOption(
          opt.id,
          opt.label,
          iconFor(kind),
          opt.description,
          caution: opt.caution,
          group: opt.group == null
              ? null
              : groups.putIfAbsent(
                  opt.group!,
                  () => KernelOptionGroup(
                    opt.group!,
                    opt.groupLabel ?? opt.group!,
                  ),
                ),
        ),
    ];
  }

  Future<void> _choose(String kind, String optionId) async {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    try {
      await peer.call(LinkMethods.choose, {
        'session': id,
        'kind': kind,
        'option': optionId,
      });
    } on Object catch (error) {
      debugPrint('Remote choose($kind=$optionId) failed: $error');
    }
  }

  final Map<String, Completer<String?>> _inFlightTurnIds = {};
  final Map<String, String> _remoteTurnIds = {};
  int _polishReqCounter = 0;

  Future<String?> _resolveRemoteQueueId(String turnId) async {
    final raw = turnId.startsWith('optimistic-')
        ? turnId.substring('optimistic-'.length)
        : turnId;
    if (_remoteTurnIds[raw] case final mapped?) return mapped;
    if (_inFlightTurnIds[raw] case final pending?) {
      return await pending.future;
    }
    return raw;
  }

  @override
  void send(KernelTurn turn) {
    final completer = _inFlightTurnIds[turn.id] = Completer<String?>();
    unawaited(_sendAsync(turn, completer));
  }

  Future<void> _sendAsync(
    KernelTurn turn,
    Completer<String?> turnIdCompleter,
  ) async {
    String? resolvedRemoteTurnId;
    try {
      final peer = controller.peer;
      if (peer == null || peer.isClosed) return;

      final imagesJson = <Map<String, Object?>>[
      for (final img in turn.images)
        {
          'data': base64.encode(img.bytes),
          'type': img.mediaType,
          'name': ?img.name,
        },
    ];
    // Desktop Composer embeds `[Image #N]` inline in `turn.text`, whereas the
    // remote `WorkspaceBridge._message` always renumbers attached images and
    // appends `[Image #N]` itself. Strip local placeholders when images are
    // attached so the remote message never renders duplicate image chips.
    final wireText = imagesJson.isEmpty
        ? turn.text
        : turn.text
              .replaceAll(imageReferencePattern, '')
              .replaceAll(RegExp(r'[ 	]{2,}'), ' ')
              .trim();

      if (_pendingStartPlan && _sessionId != null) {
        _pendingStartPlan = false;
        await peer.call(LinkMethods.startPlan, {
          'session': _sessionId,
          'text': wireText,
        });
        return;
      }

      if (_pendingRewindEdit case final edit? when _sessionId != null) {
        _pendingRewindEdit = null;
        await peer.call(LinkMethods.edit, {
          'session': _sessionId,
          'index': edit.index,
          'text': wireText,
          if (imagesJson.isNotEmpty) 'images': imagesJson,
          if (turn.mentions.isNotEmpty) 'mentions': turn.mentions,
          if (edit.revertFiles != null) 'revertFiles': edit.revertFiles,
        });
        return;
      }

      final parsedGoalCmd = parseGoalSlashCommand(wireText);
      if (parsedGoalCmd != null) {
        final nowAt = DateTime.now();
        _localGoalOverride = (
          cleared: parsedGoalCmd.cleared,
          condition: parsedGoalCmd.condition,
          at: nowAt,
        );
        emit(
          GoalReported(
            nextSeq,
            parsedGoalCmd.cleared
                ? null
                : KernelGoal(
                    parsedGoalCmd.condition!,
                    state: GoalState.active,
                    setAt: nowAt,
                  ),
          ),
        );
      }

      String? optimisticQueueId;
      if (_live && !turn.now && _sessionId != null) {
        optimisticQueueId = 'optimistic-${turn.id}';
        _queuedIds.add(optimisticQueueId);
        emit(
          ItemUpserted(
            nextSeq,
            optimisticQueueId,
            UserMessageItem(
              text: turn.text,
              queued: true,
              images: turn.images,
              sentAt: DateTime.now(),
            ),
          ),
        );
      }
      final Object? res;
      try {
        res = await peer.call(LinkMethods.send, {
          'id': turn.id,
          'session': ?_sessionId,
          if (_sessionId == null) 'project': ?_projectId,
          'text': wireText,
          if (imagesJson.isNotEmpty) 'images': imagesJson,
          if (turn.mentions.isNotEmpty) 'mentions': turn.mentions,
          if (turn.now) 'now': true,
        });
      } on Object {
        if (optimisticQueueId != null && _queuedIds.remove(optimisticQueueId)) {
          emit(ItemRemoved(nextSeq, optimisticQueueId));
        }
        rethrow;
      }
      if (res case {'turn': final String rTurnId} when rTurnId.isNotEmpty) {
        resolvedRemoteTurnId = rTurnId;
        _remoteTurnIds[turn.id] = rTurnId;
        while (_remoteTurnIds.length > 64) {
          _remoteTurnIds.remove(_remoteTurnIds.keys.first);
        }
      }
      if (res case {'session': final String newId} when newId.isNotEmpty) {
        final wasNull = _sessionId == null || _sessionId != newId;
        _sessionId = newId;
        if (wasNull) {
          _opening = false;
          await _ensureFollowed();
        }
      }
    } on Object catch (error) {
      debugPrint('Remote send failed: $error');
    } finally {
      _inFlightTurnIds.remove(turn.id);
      if (!turnIdCompleter.isCompleted) {
        turnIdCompleter.complete(resolvedRemoteTurnId);
      }
    }
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    if (_activeInteractionId == requestId) {
      _activeInteractionId = null;
      emit(InteractionResolved(nextSeq, requestId));
    }
    unawaited(
      peer
          .call(LinkMethods.answer, {
            'session': id,
            'request': requestId,
            'answer': LinkInteractionDecoder.encodeAnswer(answer),
          })
          .catchError((Object e) {
            debugPrint('Remote answer failed: $e');
            return null;
          }),
    );
  }

  @override
  void cancel() {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    unawaited(
      peer.call(LinkMethods.stop, {'session': id}).catchError((Object _) => null),
    );
  }

  @override
  void startBuilding() {
    _pendingStartPlan = true;
  }

  @override
  Future<List<FileSuggestion>> suggestFiles(String query) async {
    final peer = controller.peer;
    final projId = _projectId;
    if (peer == null || peer.isClosed || projId == null) return const [];

    final now = DateTime.now();
    if (_cachedProjectFiles == null ||
        _cachedFilesAt == null ||
        now.difference(_cachedFilesAt!) > const Duration(seconds: 15)) {
      try {
        final res = await peer.call(LinkMethods.files, {'project': projId});
        if (res case {'paths': final List raw}) {
          _cachedProjectFiles = [for (final p in raw.whereType<String>()) p];
          _cachedFilesAt = now;
        }
      } on Object {
        return const [];
      }
    }
    final all = _cachedProjectFiles ?? const [];
    final q = query.trim().toLowerCase();
    if (q.isEmpty) {
      return [for (final p in all.take(60)) FileSuggestion(p)];
    }
    final matched = <String>[];
    for (final p in all) {
      if (p.toLowerCase().contains(q)) {
        matched.add(p);
        if (matched.length >= 60) break;
      }
    }
    return [for (final p in matched) FileSuggestion(p)];
  }

  @override
  Future<void> refreshUsage({bool force = false}) async {
    if (!force || _refreshingQuota || _disposed) return;
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    _refreshingQuota = true;
    emit(
      StatsReported(
        nextSeq,
        UsageStats(
          limits: _accountLimits,
          account: _usageAccount,
          limitsState: LimitsState.checking,
        ),
      ),
    );
    try {
      await controller.runSessionQuotaRefresh(id);
    } finally {
      _refreshingQuota = false;
      if (!_disposed) {
        emit(
          StatsReported(
            nextSeq,
            UsageStats(
              limits: _accountLimits,
              account: _usageAccount,
              limitsState: LimitsState.idle,
            ),
          ),
        );
      }
    }
  }

  @override
  void stopTask(String taskId) {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    unawaited(
      peer
          .call(LinkMethods.stopTask, {'session': id, 'task': taskId})
          .catchError((Object _) => null),
    );
  }

  @override
  void moveToBackground(String toolUseId) {}

  @override
  Future<bool> cancelQueued(String turnId) async {
    final remoteTurnId = await _resolveRemoteQueueId(turnId);
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null || remoteTurnId == null) {
      return false;
    }
    try {
      final res = await peer.call(LinkMethods.cancelQueued, {
        'session': id,
        'id': remoteTurnId,
      });
      return res is Map && res['cancelled'] == true;
    } on Object {
      return false;
    }
  }

  @override
  void sendQueuedNow(String turnId) {
    unawaited(_sendQueuedNowAsync(turnId));
  }

  Future<void> _sendQueuedNowAsync(String turnId) async {
    final remoteTurnId = await _resolveRemoteQueueId(turnId);
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null || remoteTurnId == null) {
      return;
    }
    await peer
        .call(LinkMethods.sendQueuedNow, {'session': id, 'id': remoteTurnId})
        .catchError((Object _) => null);
  }

  @override
  void moveQueued(String turnId, int index) {
    unawaited(_moveQueuedAsync(turnId, index));
  }

  Future<void> _moveQueuedAsync(String turnId, int index) async {
    final remoteTurnId = await _resolveRemoteQueueId(turnId);
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null || remoteTurnId == null) {
      return;
    }
    await peer
        .call(LinkMethods.moveQueued, {
          'session': id,
          'id': remoteTurnId,
          'index': index,
        })
        .catchError((Object _) => null);
  }

  @override
  Future<bool> rewind({
    required String itemId,
    required int index,
    required int turns,
    String? lastSeen,
  }) async {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return false;
    bool? revert;
    try {
      final plan = await peer.call(LinkMethods.rewindPlan, {
        'session': id,
        'index': index,
      });
      if (plan case {'setting': final String setting}) {
        revert = switch (setting) {
          'revert' => true,
          'keep' => false,
          _ => RewindFilesSetting.current() == RewindFilesSetting.revert,
        };
      }
    } on Object {
      revert = null;
    }
    _pendingRewindEdit = (index: index, revertFiles: revert);
    emit(Rewound(nextSeq, itemId: itemId, index: index));
    return true;
  }

  @override
  void rename(String title) {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    unawaited(
      peer
          .call(LinkMethods.rename, {'session': id, 'title': title})
          .catchError((Object _) => null),
    );
  }

  @override
  Future<void> loadEarlier() async {
    if (_loadingEarlier || !_hasEarlier) return;
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    _loadingEarlier = true;
    emitInfoChanged();
    try {
      await peer.call(LinkMethods.earlier, {'session': id, 'count': 50});
    } on Object catch (error) {
      debugPrint('Remote loadEarlier failed: $error');
    } finally {
      _loadingEarlier = false;
      if (!_disposed) emitInfoChanged();
    }
  }

  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async => const [];

  @override
  Future<void> loadUntil(String promptUuid) async {}

  @override
  Future<void> keepRemoteChanges([List<String>? paths]) async {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    final proj = LinkProjectRegistry.instance.byPath(context.cwd);
    final relPaths = paths == null || proj == null
        ? paths
        : [for (final p in paths) LinkProjectRegistry.relativeInProject(proj, p)];
    await peer.call(LinkMethods.keep, {
      'session': id,
      'paths': ?relPaths,
    });
  }

  @override
  Future<void> undoRemoteChanges([List<String>? paths]) async {
    final peer = controller.peer;
    final id = _sessionId;
    if (peer == null || peer.isClosed || id == null) return;
    final proj = LinkProjectRegistry.instance.byPath(context.cwd);
    final relPaths = paths == null || proj == null
        ? paths
        : [for (final p in paths) LinkProjectRegistry.relativeInProject(proj, p)];
    await peer.call(LinkMethods.undo, {
      'session': id,
      'paths': ?relPaths,
    });
  }

  @override
  Future<String?> readRemoteOriginal(String path) async {
    final peer = controller.peer;
    final proj = LinkProjectRegistry.instance.byPath(context.cwd);
    if (peer == null || peer.isClosed || proj == null) return null;
    try {
      final rel = LinkProjectRegistry.relativeInProject(proj, path);
      final res = await peer.call(LinkMethods.read, {
        'project': proj.id,
        'path': rel,
        if (_sessionId != null) 'session': _sessionId,
      });
      if (res case {'original': final String orig}) return orig;
    } on Object {
      // Ignore.
    }
    return null;
  }

  @override
  Future<String> polishPrompt(String content, {Future<void>? cancel}) async {
    final peer = controller.peer;
    if (peer == null || peer.isClosed) {
      throw const ComposerPolishException('未连接到被控电脑');
    }
    final reqId = 'polish-${++_polishReqCounter}';
    var cancelled = false;
    unawaited(
      cancel?.then((_) {
        cancelled = true;
        if (!peer.isClosed) {
          unawaited(
            peer
                .call(LinkMethods.cancelPolishPrompt, {'id': reqId})
                .catchError((Object _) => null),
          );
        }
      }),
    );
    try {
      final res = await peer.call(
        LinkMethods.polishPrompt,
        {
          'text': content,
          'id': reqId,
          'session': ?_sessionId,
          if (_sessionId == null) 'project': ?_projectId,
        },
        const Duration(seconds: 60),
      );
      if (cancelled) throw const ClaudeHaikuCancelled();
      if (res case {'text': final String text} when text.trim().isNotEmpty) {
        return text;
      }
      throw const ComposerPolishException();
    } on ClaudeHaikuCancelled {
      rethrow;
    } on LinkRemoteException catch (error) {
      if (cancelled || error.code == 'cancelled') {
        throw const ClaudeHaikuCancelled();
      }
      throw ComposerPolishException(error.message);
    } on Object catch (error) {
      if (cancelled) throw const ClaudeHaikuCancelled();
      throw ComposerPolishException('$error');
    }
  }

  /// Max single file size allowed when uploading local client files to the
  /// remote host (`LinkMethods.uploadPieces`), preventing OOM on the host
  /// process if a huge disk image / archive is dropped accidentally.
  static const int maxClientUploadFileBytes = 100 * 1024 * 1024;

  /// Max total batch size allowed in a single drop / upload operation.
  static const int maxClientUploadTotalBytes = 200 * 1024 * 1024;

  static String _formatUploadBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }

  /// Pre-flight size check before sending any bytes to the controlled host.
  static void validateClientUploadSizes(
    List<({String name, int size})> files, {
    int maxFileBytes = maxClientUploadFileBytes,
    int maxTotalBytes = maxClientUploadTotalBytes,
  }) {
    var total = 0;
    for (final entry in files) {
      if (entry.size > maxFileBytes) {
        throw StateError(
          '文件「${entry.name}」过大（${_formatUploadBytes(entry.size)}，单文件上限 '
          '${_formatUploadBytes(maxFileBytes)}），已阻止上传以防被控端内存溢出',
        );
      }
      total += entry.size;
      if (total > maxTotalBytes) {
        throw StateError(
          '本次上传总大小过大（已超 ${_formatUploadBytes(maxTotalBytes)} 上限），'
          '已阻止上传以防被控端内存溢出',
        );
      }
    }
  }

  @override
  Future<List<List<String>>> uploadClientFiles(
    List<({String path, bool directory})> items, {
    void Function(int done, int total)? onProgress,
    void Function(int read, int size)? onFile,
    Future<void>? cancel,
  }) async {
    final peer = controller.peer;
    final projId = _projectId;
    if (peer == null || peer.isClosed || projId == null) {
      throw StateError('未连接到被控电脑');
    }
    var cancelled = false;
    unawaited(cancel?.then((_) => cancelled = true));
    void checkCancelled() {
      if (cancelled) throw const TransferCancelledException();
    }

    final expanded = <List<File>>[];
    var totalFiles = 0;
    for (final item in items) {
      checkCancelled();
      if (item.directory || FileSystemEntity.isDirectorySync(item.path)) {
        final dir = Directory(item.path);
        final found = <File>[];
        if (await dir.exists()) {
          await for (final entity in dir.list(
            recursive: true,
            followLinks: false,
          )) {
            checkCancelled();
            if (entity is File) found.add(entity);
          }
          found.sort((a, b) => a.path.compareTo(b.path));
        }
        expanded.add(found);
        totalFiles += found.length;
      } else {
        final f = File(item.path);
        if (!await f.exists()) {
          throw FileSystemException('Local file not found', item.path);
        }
        expanded.add([f]);
        totalFiles += 1;
      }
    }

    final sizedEntries = <({String name, int size})>[];
    for (final group in expanded) {
      for (final file in group) {
        checkCancelled();
        sizedEntries.add((
          name: p.basename(file.path),
          size: await file.length(),
        ));
      }
    }
    validateClientUploadSizes(sizedEntries);

    onProgress?.call(0, totalFiles);
    var doneFiles = 0;
    final results = <List<String>>[];
    for (final group in expanded) {
      final groupPaths = <String>[];
      for (final file in group) {
        checkCancelled();
        final remotePath = await _uploadSingleFile(
          peer: peer,
          projId: projId,
          file: file,
          onFile: onFile,
          isCancelled: () => cancelled,
        );
        groupPaths.add(remotePath);
        doneFiles += 1;
        onProgress?.call(doneFiles, totalFiles);
      }
      results.add(groupPaths);
    }
    return results;
  }

  Future<String> _uploadSingleFile({
    required LinkPeer peer,
    required String projId,
    required File file,
    void Function(int read, int size)? onFile,
    required bool Function() isCancelled,
  }) async {
    final size = await file.length();
    final name = p.basename(file.path);
    onFile?.call(0, size);
    Stream<Uint8List> pieceStream() async* {
      var sent = 0;
      await for (final chunk in file.openRead()) {
        if (isCancelled()) throw const TransferCancelledException();
        var offset = 0;
        while (offset < chunk.length) {
          if (isCancelled()) throw const TransferCancelledException();
          final end = (offset + LinkLimits.piece < chunk.length)
              ? offset + LinkLimits.piece
              : chunk.length;
          final slice = Uint8List.fromList(chunk.sublist(offset, end));
          sent += slice.length;
          offset = end;
          yield slice;
          onFile?.call(sent, size);
        }
      }
    }

    Object? res;
    try {
      res = await peer.callWithPieces(
        LinkMethods.uploadPieces,
        {
          'project': projId,
          'name': name,
          'size': size,
        },
        size,
        pieceStream(),
        timeout: const Duration(minutes: 5),
        idle: const Duration(seconds: 60),
      );
    } on LinkRemoteException catch (error) {
      if (error.code == 'unknown' && size <= LinkLimits.upload) {
        if (isCancelled()) throw const TransferCancelledException();
        final bytes = await file.readAsBytes();
        if (isCancelled()) throw const TransferCancelledException();
        onFile?.call(bytes.length, size);
        res = await peer.call(
          LinkMethods.upload,
          {
            'project': projId,
            'name': name,
            'data': base64.encode(bytes),
          },
          const Duration(minutes: 2),
        );
      } else {
        rethrow;
      }
    }
    if (isCancelled()) throw const TransferCancelledException();
    if (res case {'path': final String remotePath} when remotePath.isNotEmpty) {
      return remotePath;
    }
    if (res case {'tooLarge': true}) {
      throw StateError('文件过大，被控端拒绝接收');
    }
    throw StateError('上传失败：未返回远端文件路径');
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.removeListener(_onControllerChanged);
    unawaited(_eventSub?.cancel());
    final peer = controller.peer;
    final id = _sessionId;
    if (id != null) {
      controller.unmarkSessionFollowed(id);
    }
    if (peer != null && !peer.isClosed && id != null && _openedOnce) {
      unawaited(
        peer.call(LinkMethods.close, {'session': id}).catchError((Object _) => null),
      );
    }
    closeEvents();
    if (!_stopped.isCompleted) _stopped.complete();
  }
}

class _RemoteChoiceSource implements KernelChoiceSource {
  _RemoteChoiceSource({required this.kind, required this.onPick});

  final String kind;
  final void Function(String id) onPick;

  List<KernelOption> _options = const [];
  String? _selected;

  @override
  List<KernelOption> get options => _options;

  @override
  String? get selected => _selected ?? _options.firstOrNull?.id;

  void updateFromRemote(List<KernelOption> opts, String? sel) {
    _options = opts;
    _selected = sel;
  }

  @override
  void select(String id) {
    if (id == _selected) return;
    _selected = id;
    onPick(id);
  }
}

class _RemoteModelSetting implements ModelSetting {
  _RemoteModelSetting({
    required this.kind,
    required this.onPick,
    this.toggle = false,
  });

  final String kind;
  final void Function(String model, String id) onPick;
  @override
  final bool toggle;

  List<KernelOption> _options = const [];
  String? _selected;

  @override
  List<KernelOption> optionsFor(String model) => _options;

  @override
  String? get selected => _selected;

  @override
  String? selectedFor(String model) => _selected ?? _options.firstOrNull?.id;

  void updateFromRemote(List<KernelOption> opts, String? sel) {
    _options = opts;
    _selected = sel;
  }

  @override
  void select(String model, String id) {
    _selected = id;
    onPick(model, id);
  }
}

final _goalSlashPattern = RegExp(
  r'^/goal(?:\s+([\s\S]*))?$',
  caseSensitive: false,
);
const _goalClearArgs = {'clear', 'off', 'cancel', 'stop', 'reset', 'none'};

/// Parses a user `/goal ...` slash command. Returns `null` when [text] is not
/// a `/goal` mutation command (e.g. plain text or bare `/goal` status check).
({bool cleared, String? condition})? parseGoalSlashCommand(String text) {
  final match = _goalSlashPattern.firstMatch(text.trim());
  if (match == null) return null;
  final arg = (match.group(1) ?? '').trim();
  if (arg.isEmpty) return null;
  if (_goalClearArgs.contains(arg.toLowerCase())) {
    return (cleared: true, condition: null);
  }
  return (cleared: false, condition: arg);
}

/// Reconciles the host's reported [hostGoal] against newer `/goal` commands or
/// `<!-- GOAL_CANCELLED -->` / `<!-- GOAL_MET -->` assistant markers present in
/// the synced transcript [items] and any optimistic [localOverride].
///
/// This prevents stale Claude Code `goal_status` attachments from pinning the
/// GoalPanel after switching a conversation to a plugin/Gemini model.
KernelGoal? reconcileRemoteGoal({
  required KernelGoal? hostGoal,
  required List<ChatItem?> items,
  ({bool cleared, String? condition, DateTime at})? localOverride,
}) {
  var txIndex = -1;
  var txCleared = false;
  String? txCondition;
  GoalState txState = GoalState.active;
  DateTime? txAt;

  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    if (item is UserMessageItem) {
      final parsed = parseGoalSlashCommand(item.text);
      if (parsed == null) continue;
      txIndex = i;
      txCleared = parsed.cleared;
      txCondition = parsed.condition;
      txState = GoalState.active;
      txAt = item.sentAt;
    } else if (item is AssistantTextItem) {
      final text = item.text;
      if (text.contains('<!-- GOAL_CANCELLED -->')) {
        txIndex = i;
        txCleared = true;
        txCondition = null;
        txState = GoalState.active;
        txAt = item.at ?? txAt;
      } else if ((text.contains('<!-- GOAL_MET -->') ||
              text.contains('<!-- GOAL_COMPLETE -->')) &&
          txCondition != null) {
        txIndex = i;
        txCleared = false;
        txState = GoalState.met;
        txAt = item.at ?? txAt;
      }
    }
  }

  // 1. Optimistic local clear/set takes precedence while waiting for the host
  //    or when the host still reports an older goal_status timestamp.
  if (localOverride != null) {
    final txAfterOverride = txAt != null &&
        txAt.isAfter(localOverride.at.add(const Duration(seconds: 2)));
    final hostAfterOverride = hostGoal?.setAt != null &&
        hostGoal!.setAt!.isAfter(
          localOverride.at.add(const Duration(seconds: 2)),
        );
    if (!txAfterOverride && !hostAfterOverride) {
      return localOverride.cleared
          ? null
          : KernelGoal(
              localOverride.condition!,
              state: GoalState.active,
              setAt: localOverride.at,
            );
    }
  }

  // 2. If transcript recorded a `/goal` mutation newer than `hostGoal`,
  //    prefer the transcript state over a stale Claude Code attachment.
  if (txIndex >= 0) {
    if (hostGoal == null) {
      return txCleared || txCondition == null
          ? null
          : KernelGoal(txCondition, state: txState, setAt: txAt);
    }
    final hostSetAt = hostGoal.setAt;
    final txStrictlyNewerByTime = txAt != null &&
        hostSetAt != null &&
        txAt.isAfter(hostSetAt.add(const Duration(seconds: 2)));
    final txNewerWithoutTimestamps = (txAt == null || hostSetAt == null) &&
        (txCleared ||
            (txCondition != null &&
                txCondition.trim() != hostGoal.condition.trim()));
    if (txStrictlyNewerByTime || txNewerWithoutTimestamps) {
      return txCleared || txCondition == null
          ? null
          : KernelGoal(txCondition, state: txState, setAt: txAt);
    }
  }

  return hostGoal;
}
