import 'package:bao_link/bao_link.dart';
import 'package:path/path.dart' as p;

import '../ide/host_paths.dart';

/// Tracks the remote host's `ProjectInfo` records by both remote `id` and
/// remote `path` so `LinkAgentKernel`, `LinkProjectHost`, and
/// `LinkWorkspaceSync` resolve cross-OS project roots (Windows <-> Linux/macOS)
/// deterministically.
class LinkProjectRegistry {
  LinkProjectRegistry._();

  static final LinkProjectRegistry instance = LinkProjectRegistry._();

  final Map<String, ProjectInfo> _byId = {};
  final Map<String, ProjectInfo> _byPath = {};

  void update(Iterable<ProjectInfo> projects) {
    _byId.clear();
    _byPath.clear();
    for (final proj in projects) {
      _byId[proj.id] = proj;
      _byPath[proj.path] = proj;
      _byPath[_normalizeKey(proj.path)] = proj;
    }
  }

  void clear() {
    _byId.clear();
    _byPath.clear();
  }

  ProjectInfo? byId(String id) => _byId[id];

  ProjectInfo? byPath(String? path) {
    if (path == null || path.isEmpty) return null;
    if (_byPath[path] case final exact?) return exact;
    if (_byPath[_normalizeKey(path)] case final norm?) return norm;
    // Check if `path` is inside one of the known project roots.
    for (final proj in _byId.values) {
      final ctx = pathsFor(proj.path);
      final rootNorm = ctx.normalize(proj.path);
      final candidateNorm = ctx.normalize(path);
      if (ctx.equals(rootNorm, candidateNorm) ||
          ctx.isWithin(rootNorm, candidateNorm)) {
        return proj;
      }
    }
    return null;
  }

  String? projectIdForPath(String? path) => byPath(path)?.id;

  /// Returns `p.windows` for Windows drive/UNC paths and `p.posix` otherwise,
  /// regardless of which OS the BaoLink client itself is running on.
  static p.Context pathsFor(String remotePath) => hostPathsFor(remotePath);

  /// Relative POSIX-slash path inside [project] as `WorkspaceBridge` expects
  /// (`LinkMethods.read`, `LinkMethods.folder`, `LinkMethods.image`).
  static String relativeInProject(ProjectInfo project, String targetPath) {
    if (targetPath.isEmpty) return '';
    final ctx = pathsFor(project.path);
    final root = ctx.normalize(project.path);
    final candidate = ctx.normalize(targetPath);
    if (ctx.equals(root, candidate)) return '';
    if (ctx.isWithin(root, candidate)) {
      return ctx.relative(candidate, from: root).replaceAll(r'\', '/');
    }
    if (ctx.isAbsolute(targetPath) || targetPath.startsWith('~/')) {
      return targetPath.replaceAll(r'\', '/');
    }
    final joined = ctx.normalize(ctx.join(root, targetPath));
    if (ctx.equals(root, joined)) return '';
    if (ctx.isWithin(root, joined)) {
      return ctx.relative(joined, from: root).replaceAll(r'\', '/');
    }
    return targetPath.replaceAll(r'\', '/');
  }

  static String _normalizeKey(String raw) =>
      raw.replaceAll(r'\', '/').replaceAll(RegExp(r'/+$'), '');
}
