import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart';

import '../workspace/workspace.dart';
import 'link_client_controller.dart';
import 'link_project_registry.dart';

/// Synchronizes the connected remote desktop's `LinkState` (projects, icons,
/// pinned projects, sessions, statuses) into the local `Workspace`, and
/// forwards user mutations from the Desktop Sidebar back over `LinkPeer`.
class LinkWorkspaceSync {
  LinkWorkspaceSync({
    required this.controller,
    required this.workspace,
  }) {
    _wireWorkspaceCallbacks();
    controller.addListener(_onControllerChanged);
    _eventSub = controller.events.listen(_onLinkEvent);
    _syncIfAvailable();
  }

  final LinkClientController controller;
  final Workspace workspace;
  StreamSubscription<LinkEvent>? _eventSub;
  final Set<String> _fetchedIcons = {};
  String? _lastDesktopId;

  void _wireWorkspaceCallbacks() {
    workspace.onRemoteRenameSession = (sessionId, title) {
      final peer = controller.peer;
      if (peer == null || peer.isClosed) return;
      unawaited(
        peer
            .call(LinkMethods.rename, {'session': sessionId, 'title': title})
            .catchError((Object _) => null),
      );
    };
    workspace.onRemotePinSession = (sessionId, pinned) {
      final peer = controller.peer;
      if (peer == null || peer.isClosed) return;
      unawaited(
        peer
            .call(LinkMethods.pin, {'session': sessionId, 'pinned': pinned})
            .catchError((Object _) => null),
      );
    };
    workspace.onRemoteArchiveSession = (sessionId, archived) {
      if (!archived) return;
      final peer = controller.peer;
      if (peer == null || peer.isClosed) return;
      unawaited(
        peer
            .call(LinkMethods.archive, {'session': sessionId})
            .catchError((Object _) => null),
      );
    };
    workspace.onRemotePinProject = (projectPath, pinned) {
      final peer = controller.peer;
      final projId = LinkProjectRegistry.instance.projectIdForPath(projectPath);
      if (peer == null || peer.isClosed || projId == null) return;
      unawaited(
        peer
            .call(LinkMethods.pinProject, {'project': projId, 'pinned': pinned})
            .catchError((Object _) => null),
      );
    };
    workspace.onRemoteHideProject = (projectPath) {
      final peer = controller.peer;
      final projId = LinkProjectRegistry.instance.projectIdForPath(projectPath);
      if (peer == null || peer.isClosed || projId == null) return;
      unawaited(
        peer
            .call(LinkMethods.hideProject, {'project': projId})
            .catchError((Object _) => null),
      );
    };
    workspace.onRemoteMarkSeen = (sessionIds, {all = false}) {
      final peer = controller.peer;
      if (peer == null || peer.isClosed) return;
      unawaited(
        peer
            .call(LinkMethods.markSeen, {
              if (sessionIds.isNotEmpty) 'sessions': sessionIds,
              if (all) 'all': true,
            })
            .catchError((Object _) => null),
      );
    };
  }

  void _onControllerChanged() {
    final activeId = controller.activeDesktop?.id;
    if (activeId != _lastDesktopId) {
      _lastDesktopId = activeId;
      _fetchedIcons.clear();
      if (activeId == null) {
        LinkProjectRegistry.instance.clear();
        workspace.clearRemoteLinkState();
        return;
      }
    }
    _syncIfAvailable();
  }

  void _onLinkEvent(LinkEvent event) {
    if (event.name == LinkEvents.state &&
        event.data is Map<String, Object?>) {
      final state = LinkState.fromJson(event.data! as Map<String, Object?>);
      _applyState(state);
    }
  }

  void _syncIfAvailable() {
    final state = controller.remoteState;
    if (state != null) {
      _applyState(state);
    }
  }

  void _applyState(LinkState state) {
    final desktopId = controller.activeDesktop?.id ?? 'remote';
    LinkProjectRegistry.instance.update(state.projects);
    workspace.applyRemoteLinkState(state, desktopId: desktopId);
    for (final proj in state.projects) {
      if (proj.icon case {'type': 'image', 'id': final String iconId}
          when iconId.isNotEmpty && _fetchedIcons.add(iconId)) {
        unawaited(_fetchCustomProjectIcon(iconId));
      }
    }
  }

  Future<void> _fetchCustomProjectIcon(String iconId) async {
    final peer = controller.peer;
    if (peer == null || peer.isClosed) return;
    try {
      final res = await peer.call(LinkMethods.icon, {'id': iconId});
      if (res case {'data': final String b64} when b64.isNotEmpty) {
        final bytes = base64.decode(b64);
        await workspace.icons.putBytesIfMissing(iconId, bytes);
      }
    } on Object catch (error) {
      debugPrint('Fetching remote project icon $iconId failed: $error');
    }
  }

  Future<void> refreshNow() async {
    final peer = controller.peer;
    if (peer == null || peer.isClosed) return;
    try {
      final raw = await peer.call(LinkMethods.state);
      if (raw is Map<String, Object?>) {
        _applyState(LinkState.fromJson(raw));
      }
    } on Object catch (error) {
      debugPrint('Manual remote state refresh failed: $error');
    }
  }

  void dispose() {
    controller.removeListener(_onControllerChanged);
    unawaited(_eventSub?.cancel());
  }
}
