import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:path/path.dart' as p;

import '../ide/file_service.dart';
import '../ide/git/git_repository.dart';
import '../ide/git/git_service.dart';
import '../ide/git/repository_scan.dart';
import '../ide/lsp/catalog/standard_lsp.dart';
import '../ide/lsp/language_features.dart';
import '../ide/search/text_search.dart';
import '../ide/terminal/terminal_instance.dart';
import '../remote/project_host.dart';
import '../remote/remote_location.dart';
import 'link_client_controller.dart';
import 'link_project_registry.dart';
import 'link_task_output_manager.dart';

/// Read/Diff-capable `IdeHostFiles` backed by `baocode/link/2` (`folder`,
/// `files`, `read`, `image`, `download`), enabling chat file links, Quick Open,
/// Explorer browsing, and side-by-side Monaco Diffs without SSH setup.
/// Thrown when the connected remote BaoCode desktop predates file-write RPCs
/// in `baocode/link/2` (e.g. mobile-only read protocol).
class LinkUnsupportedRemoteWriteException implements Exception {
  const LinkUnsupportedRemoteWriteException();

  @override
  String toString() =>
      '被控端 BaoCode 当前版本仅开放只读看文件协议，尚未支持远端新建或保存文件';
}

class LinkIdeFileService implements IdeHostFiles {
  LinkIdeFileService({
    required this.controller,
    required this.root,
  }) {
    controller.onManualSyncFiles ??= notifyAllChanged;
  }

  static final StreamController<String> _dirChanges =
      StreamController<String>.broadcast();

  static void notifyAllChanged() {
    if (!_dirChanges.isClosed) {
      _dirChanges.add('');
    }
  }

  final LinkClientController controller;
  final String root;

  ProjectInfo? get _project =>
      LinkProjectRegistry.instance.byPath(root) ??
      controller.remoteState?.projects.firstOrNull;

  p.Context get _paths => LinkProjectRegistry.pathsFor(_project?.path ?? root);

  String _rel(ProjectInfo proj, String target) =>
      LinkProjectRegistry.relativeInProject(proj, target);

  @override
  Future<List<IdeFile>> list(String directory) async {
    final peer = controller.peer;
    final proj = _project;
    if (peer == null || peer.isClosed || proj == null) return const [];
    final rel = _rel(proj, directory);
    try {
      final res = await peer.call(LinkMethods.folder, {
        'project': proj.id,
        'path': rel,
      });
      if (res is! Map) return const [];
      final folders = [
        for (final name in (res['folders'] as List?) ?? const [])
          if (name is String && name.isNotEmpty) name,
      ]..sort();
      final files = [
        for (final name in (res['files'] as List?) ?? const [])
          if (name is String && name.isNotEmpty) name,
      ]..sort();
      final base = directory.isEmpty ? proj.path : directory;
      return [
        for (final dir in folders)
          IdeFile(_paths.join(base, dir), dir, isDirectory: true),
        for (final file in files)
          IdeFile(_paths.join(base, file), file, isDirectory: false),
      ];
    } on LinkRemoteException catch (e) {
      if (e.code == LinkErrors.notFound) {
        throw IdeFileNotFoundException(directory);
      }
      rethrow;
    }
  }

  @override
  Future<String> read(String path, {bool force = false}) async {
    if (LinkTaskOutputManager.parseUri(path)
        case (:final sessionId, :final taskId)) {
      return LinkTaskOutputManager.forController(
        controller,
      ).readOutput(sessionId, taskId);
    }
    final peer = controller.peer;
    final proj = _project;
    if (peer == null || peer.isClosed || proj == null) {
      throw IdeFileNotFoundException(path);
    }
    final rel = _rel(proj, path);
    try {
      final res = await peer.call(LinkMethods.read, {
        'project': proj.id,
        'path': rel,
      });
      if (res is Map) {
        if (res['binary'] == true) throw IdeBinaryFileException(path);
        if (res['tooLarge'] == true) {
          throw IdeFileTooLargeException(
            path,
            (res['size'] as num?)?.toInt() ?? 5 * 1024 * 1024,
          );
        }
        if (res['text'] case final String text) return text;
      }
      throw IdeFileNotFoundException(path);
    } on LinkRemoteException catch (e) {
      if (e.code == LinkErrors.notFound) throw IdeFileNotFoundException(path);
      rethrow;
    }
  }

  @override
  Future<Uint8List> readBytes(String path) async {
    final peer = controller.peer;
    final proj = _project;
    if (peer == null || peer.isClosed || proj == null) {
      throw IdeFileNotFoundException(path);
    }
    final rel = _rel(proj, path);
    final ext = _paths.extension(path).toLowerCase();
    if (const {'.png', '.jpg', '.jpeg', '.gif', '.webp'}.contains(ext)) {
      try {
        final img = await peer.call(LinkMethods.image, {
          'project': proj.id,
          'path': rel,
        });
        if (img case {'data': final String b64}) {
          return Uint8List.fromList(base64.decode(b64));
        }
      } on Object {
        // Fall through to generic download.
      }
    }
    final fetched = await peer.fetch(LinkMethods.download, {
      'project': proj.id,
      'path': rel,
      'pieces': true,
    });
    if (fetched is LinkPieces) {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in fetched.bytes) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    }
    if (fetched case {'data': final String b64}) {
      return Uint8List.fromList(base64.decode(b64));
    }
    throw IdeFileNotFoundException(path);
  }

  @override
  Future<IdeFileListing> listProject(String root, {int limit = 50000}) async {
    final peer = controller.peer;
    final proj = _project;
    if (peer == null || peer.isClosed || proj == null) {
      return IdeFileListing(const []);
    }
    final res = await peer.call(LinkMethods.files, {'project': proj.id});
    if (res is! Map) return IdeFileListing(const []);
    final raw = (res['paths'] as List?) ?? const [];
    final truncated = res['truncated'] == true || raw.length > limit;
    final base = proj.path;
    final joined = <String>[
      for (final rel in raw.whereType<String>().take(limit))
        _paths.normalize(_paths.join(base, rel.replaceAll('/', _paths.separator))),
    ];
    return IdeFileListing(joined, truncated: truncated);
  }

  void _notifyPathChanged(String targetPath) {
    if (_dirChanges.isClosed) return;
    _dirChanges.add(_paths.dirname(targetPath));
  }

  Never _translateMutationError(LinkRemoteException e, String path) {
    switch (e.code) {
      case LinkErrors.exists:
        throw IdeFileExistsException(path);
      case LinkErrors.conflict:
        throw IdeFileConflictException(path);
      case LinkErrors.notFound:
        throw IdeFileNotFoundException(path);
      case LinkErrors.accessDenied:
        throw IdeFileAccessDeniedException(path);
      case LinkErrors.unknown:
      case LinkErrors.unsupported:
        throw const LinkUnsupportedRemoteWriteException();
      default:
        throw e;
    }
  }

  (LinkPeer, ProjectInfo) _requireWritablePeer(String path) {
    final peer = controller.peer;
    final proj = _project;
    if (peer == null || peer.isClosed || proj == null) {
      throw IdeFileAccessDeniedException(path);
    }
    return (peer, proj);
  }

  @override
  Stream<void> watchDirectory(String directory) => _dirChanges.stream
      .where(
        (changedDir) =>
            changedDir.isEmpty ||
            _paths.equals(changedDir, directory) ||
            _paths.isWithin(directory, changedDir) ||
            _paths.isWithin(changedDir, directory),
      )
      .map((_) {});

  @override
  Stream<Object> searchText(String root, IdeTextQuery query) =>
      const Stream<Object>.empty();

  @override
  Future<void> write(String path, String text, {String? expectedText}) async {
    final (peer, proj) = _requireWritablePeer(path);
    final rel = _rel(proj, path);
    try {
      await peer.call(LinkMethods.writeFile, {
        'project': proj.id,
        'path': rel,
        'text': text,
        'expectedText': ?expectedText,
      });
      _notifyPathChanged(path);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, path);
    }
  }

  @override
  Future<void> create(String path, {bool directory = false}) async {
    final (peer, proj) = _requireWritablePeer(path);
    final rel = _rel(proj, path);
    try {
      await peer.call(LinkMethods.createFile, {
        'project': proj.id,
        'path': rel,
        if (directory) 'directory': true,
      });
      _notifyPathChanged(path);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, path);
    }
  }

  @override
  Future<void> rename(String from, String to) async {
    final (peer, proj) = _requireWritablePeer(from);
    try {
      await peer.call(LinkMethods.renameFile, {
        'project': proj.id,
        'from': _rel(proj, from),
        'to': _rel(proj, to),
      });
      _notifyPathChanged(from);
      _notifyPathChanged(to);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, to);
    }
  }

  @override
  Future<void> copy(String from, String to) async {
    final (peer, proj) = _requireWritablePeer(from);
    try {
      await peer.call(LinkMethods.copyFile, {
        'project': proj.id,
        'from': _rel(proj, from),
        'to': _rel(proj, to),
      });
      _notifyPathChanged(to);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, to);
    }
  }

  @override
  Future<void> delete(String path) async {
    final (peer, proj) = _requireWritablePeer(path);
    try {
      await peer.call(LinkMethods.deleteFile, {
        'project': proj.id,
        'path': _rel(proj, path),
      });
      _notifyPathChanged(path);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, path);
    }
  }

  @override
  Future<void> writeBytes(String path, Uint8List bytes) async {
    final (peer, proj) = _requireWritablePeer(path);
    try {
      await peer.call(LinkMethods.writeFileBytes, {
        'project': proj.id,
        'path': _rel(proj, path),
        'data': base64.encode(bytes),
      });
      _notifyPathChanged(path);
    } on LinkRemoteException catch (e) {
      _translateMutationError(e, path);
    }
  }
}

/// `ProjectHost` routing all project file operations in BaoLink over `LinkPeer`
/// instead of accessing the viewer machine's local filesystem.
class LinkProjectHost implements ProjectHost {
  LinkProjectHost({
    required this.controller,
    required this.location,
  });

  final LinkClientController controller;
  final String location;

  String get _cleanPath => RemoteLocation.pathOf(location);

  @override
  String? get name => controller.activeDesktop?.name ?? 'BaoLink Remote';

  @override
  p.Context get paths => LinkProjectRegistry.pathsFor(_cleanPath);

  @override
  String? get home => null;

  @override
  String? get dataDir => null;

  @override
  String pathOf(String loc) => RemoteLocation.pathOf(loc);

  @override
  IdeFileService files(String root) =>
      LinkIdeFileService(controller: controller, root: root);

  @override
  IdeGitRepository git(String root) => IdeGitRepository(
    IdeGitService(
      root,
      runner:
          (args, {required workingDirectory, limit, stdin, environment}) async =>
              const IdeGitOutput(128, '', 'Remote link'),
    ),
  );

  @override
  Future<List<String>> repositoriesIn(String root, IdeRepositoryScan scan) async =>
      const [];

  @override
  LanguageFeatures languages(String root) => standardLspManager(root);

  @override
  TerminalBackend terminals(TerminalBackend local) => local;
}
