import 'dart:async';

import 'package:bao_link/bao_link.dart';

import 'link_client_controller.dart';

/// Streams and caches live background command output over `baocode/link/2`
/// (`LinkMethods.watchOutput` + `LinkEvents.output` + `LinkMethods.output`)
/// behind virtual `baolink-task-output://<session>/<task>` file URIs so
/// `TerminalPreview` and `TerminalDeck` display real-time terminal output.
class LinkTaskOutputManager {
  LinkTaskOutputManager._(this.controller) {
    _eventSub = controller.events.listen(_onLinkEvent);
  }

  static final Expando<LinkTaskOutputManager> _instances =
      Expando<LinkTaskOutputManager>('LinkTaskOutputManager');

  static LinkTaskOutputManager forController(LinkClientController controller) =>
      _instances[controller] ??= LinkTaskOutputManager._(controller);

  static const String schemePrefix = 'baolink-task-output://';

  static String uriFor(String sessionId, String taskId) =>
      '$schemePrefix${Uri.encodeComponent(sessionId)}/${Uri.encodeComponent(taskId)}';

  static ({String sessionId, String taskId})? parseUri(String path) {
    if (!path.startsWith(schemePrefix)) return null;
    final rest = path.substring(schemePrefix.length);
    final slash = rest.indexOf('/');
    if (slash <= 0 || slash >= rest.length - 1) return null;
    return (
      sessionId: Uri.decodeComponent(rest.substring(0, slash)),
      taskId: Uri.decodeComponent(rest.substring(slash + 1)),
    );
  }

  final LinkClientController controller;
  StreamSubscription<LinkEvent>? _eventSub;
  Timer? _sweepTimer;

  final Map<String, _WatchedTaskEntry> _entries = {};

  static String _key(String sessionId, String taskId) => '$sessionId\n$taskId';

  void syncTasks(String? sessionId, List<LinkTask> tasks) {
    if (sessionId == null || sessionId.isEmpty) return;
    final runningIds = <String>{};
    for (final t in tasks) {
      if (!t.output) continue;
      final key = _key(sessionId, t.id);
      final entry = _entries.putIfAbsent(
        key,
        () => _WatchedTaskEntry(sessionId: sessionId, taskId: t.id),
      );
      final isRunning = t.status == 'running';
      if (isRunning) {
        runningIds.add(t.id);
        entry.ended = false;
        entry.finalFetched = false;
      } else if (!entry.ended) {
        entry.ended = true;
        _unwatchEntry(entry);
      }
    }
    for (final entry in _entries.values) {
      if (entry.sessionId == sessionId &&
          !runningIds.contains(entry.taskId) &&
          !entry.ended) {
        entry.ended = true;
        _unwatchEntry(entry);
      }
    }
  }

  Future<String> readOutput(String sessionId, String taskId) async {
    final peer = controller.peer;
    final key = _key(sessionId, taskId);
    final entry = _entries.putIfAbsent(
      key,
      () => _WatchedTaskEntry(sessionId: sessionId, taskId: taskId),
    );
    entry.lastReadAt = DateTime.now();

    if (peer == null || peer.isClosed) {
      return entry.text;
    }

    if (entry.ended) {
      _unwatchEntry(entry);
      if (!entry.finalFetched) {
        final inflight = entry.opening ??= _fetchOnce(peer, entry);
        try {
          return await inflight;
        } finally {
          if (identical(entry.opening, inflight)) entry.opening = null;
        }
      }
      return entry.text;
    }

    if (!entry.watching || !identical(entry.watchedPeer, peer)) {
      final inflight = entry.opening ??= _startWatch(peer, entry);
      try {
        return await inflight;
      } finally {
        if (identical(entry.opening, inflight)) entry.opening = null;
      }
    }

    return entry.text;
  }

  Future<String> _fetchOnce(LinkPeer peer, _WatchedTaskEntry entry) async {
    try {
      final res = await peer.call(LinkMethods.output, {
        'session': entry.sessionId,
        'task': entry.taskId,
      });
      if (res case {'text': final String text}) {
        entry.text = text;
        entry.finalFetched = true;
      }
    } on Object {
      // Keep any buffered text we already accumulated.
    }
    return entry.text;
  }

  Future<String> _startWatch(LinkPeer peer, _WatchedTaskEntry entry) async {
    try {
      final res = await peer.call(LinkMethods.watchOutput, {
        'session': entry.sessionId,
        'task': entry.taskId,
      });
      if (res case {'text': final String text}) {
        entry.text = text;
        entry.watching = true;
        entry.watchedPeer = peer;
        _ensureSweepTimer();
        return entry.text;
      }
    } on LinkRemoteException catch (e) {
      if (e.code == 'unknown') {
        return _fetchOnce(peer, entry);
      }
    } on Object {
      // Ignore transient errors while connecting.
    }
    return entry.text;
  }

  void _onLinkEvent(LinkEvent event) {
    if (event.name != LinkEvents.output) return;
    final out = LinkOutput.fromJson(event.data);
    if (out == null) return;
    final key = _key(out.session, out.task);
    final entry = _entries[key];
    if (entry == null) return;
    if (out.reset) {
      entry.text = out.text;
    } else if (out.text.isNotEmpty) {
      var combined = entry.text + out.text;
      if (combined.length > LinkLimits.output) {
        combined = combined.substring(combined.length - LinkLimits.output);
      }
      entry.text = combined;
    }
  }

  void _ensureSweepTimer() {
    _sweepTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
      final now = DateTime.now();
      var anyWatching = false;
      for (final entry in _entries.values) {
        if (!entry.watching) continue;
        if (now.difference(entry.lastReadAt) > const Duration(seconds: 4)) {
          _unwatchEntry(entry);
        } else {
          anyWatching = true;
        }
      }
      if (!anyWatching) {
        _sweepTimer?.cancel();
        _sweepTimer = null;
      }
    });
  }

  void _unwatchEntry(_WatchedTaskEntry entry) {
    if (!entry.watching) return;
    final peer = entry.watchedPeer;
    entry.watching = false;
    entry.watchedPeer = null;
    if (peer != null && !peer.isClosed) {
      unawaited(
        peer
            .call(LinkMethods.unwatchOutput, {
              'session': entry.sessionId,
              'task': entry.taskId,
            })
            .catchError((Object _) => null),
      );
    }
  }

  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    for (final entry in _entries.values) {
      _unwatchEntry(entry);
    }
    _entries.clear();
    unawaited(_eventSub?.cancel());
  }
}

class _WatchedTaskEntry {
  _WatchedTaskEntry({required this.sessionId, required this.taskId});

  final String sessionId;
  final String taskId;
  String text = '';
  bool watching = false;
  bool ended = false;
  bool finalFetched = false;
  LinkPeer? watchedPeer;
  DateTime lastReadAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<String>? opening;
}
