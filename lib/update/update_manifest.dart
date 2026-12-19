// Plain Dart, no Flutter: parses both GitHub Releases API JSON
// (https://api.github.com/repos/fwz233-RE/BaoLink/releases/latest) and
// explicit platform manifest JSON.

import 'dart:convert';

import 'version.dart';

/// BaoLink's canonical GitHub repository slug (`owner/repo`).
const baolinkRepositorySlug = 'fwz233-RE/BaoLink';

/// Where BaoLink checks for its latest release: GitHub Releases REST API.
const defaultManifestUrl =
    'https://api.github.com/repos/$baolinkRepositorySlug/releases/latest';

/// Environment variable overriding [defaultManifestUrl] (e.g. local test server).
const manifestUrlVariable = 'BAOLINK_UPDATE_URL';

/// Legacy environment variable alias accepted for test compatibility.
const legacyManifestUrlVariable = 'BAOCODE_UPDATE_URL';

/// A manifest that cannot be parsed or whose download URL violates [UpdateUrlPolicy].
class UpdateManifestException implements Exception {
  const UpdateManifestException(this.message);

  final String message;

  @override
  String toString() => 'Invalid update manifest: $message';
}

/// Restricts update downloads strictly to BaoLink's own GitHub Releases
/// (`https://github.com/fwz233-RE/BaoLink/...`, never `baocode.dev` or another
/// repository), plus [extraOrigins] when overridden via [manifestUrlVariable].
class UpdateUrlPolicy {
  const UpdateUrlPolicy({this.extraOrigins = const {}});

  factory UpdateUrlPolicy.forManifest(Uri manifest) =>
      manifest.toString() == defaultManifestUrl ||
          !(manifest.scheme == 'http' || manifest.scheme == 'https')
      ? const UpdateUrlPolicy()
      : UpdateUrlPolicy(extraOrigins: {manifest.origin});

  static const domain = 'github.com';
  static const allowedRepoPathPrefix = '/$baolinkRepositorySlug/';

  final Set<String> extraOrigins;

  bool allows(Uri url) {
    if (url.hasScheme &&
        (url.scheme == 'http' || url.scheme == 'https') &&
        url.host.isNotEmpty &&
        extraOrigins.contains(url.origin)) {
      return true;
    }
    final host = url.host.toLowerCase();
    if (url.scheme != 'https' || url.hasPort || url.userInfo.isNotEmpty) {
      return false;
    }
    if (host == domain) {
      return url.path.toLowerCase().startsWith(
        allowedRepoPathPrefix.toLowerCase(),
      );
    }
    return host == 'objects.githubusercontent.com' ||
        host == 'release-assets.githubusercontent.com';
  }
}

/// One platform's installer asset in a release.
class UpdateAsset {
  const UpdateAsset({
    required this.url,
    required this.size,
    required this.sha256,
    this.signature = '',
  });

  final Uri url;

  /// Exact file size in bytes.
  final int size;

  /// Lowercase 64-character hex SHA-256 digest (from GitHub Release `digest`
  /// or manifest `sha256`), or empty only when not supplied by GitHub yet.
  final String sha256;

  /// Optional Ed25519 signature (base64); empty for GitHub Releases assets
  /// verified via HTTPS + SHA-256 digest.
  final String signature;

  /// File basename from [url].
  String get fileName =>
      url.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => 'update');

  Map<String, Object?> toJson() => {
    'url': '$url',
    'size': size,
    'sha256': sha256,
    if (signature.isNotEmpty) 'signature': signature,
  };
}

/// Parsed release metadata for BaoLink self-update.
class UpdateManifest {
  const UpdateManifest({
    required this.version,
    this.pubDate,
    this.notes = const {},
    this.minimumVersion,
    this._platforms = const {},
    this._invalidPlatforms = const {},
  });

  final AppVersion version;
  final DateTime? pubDate;
  final Map<String, String> notes;
  final AppVersion? minimumVersion;

  final Map<String, UpdateAsset> _platforms;
  final Map<String, String> _invalidPlatforms;

  Iterable<String> get platforms => _platforms.keys;

  UpdateAsset? assetFor(String platform) {
    if (_invalidPlatforms[platform] case final error?) {
      throw UpdateManifestException('platforms.$platform: $error');
    }
    return _platforms[platform];
  }

  String? notesFor(String languageCode) =>
      notes[languageCode] ?? notes['zh'] ?? notes['en'] ?? notes.values.firstOrNull;

  static UpdateManifest parse(
    String text, {
    UpdateUrlPolicy policy = const UpdateUrlPolicy(),
  }) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException catch (error) {
      throw UpdateManifestException('not JSON (${error.message})');
    }
    return fromJson(json, policy: policy);
  }

  static UpdateManifest fromJson(
    Object? json, {
    UpdateUrlPolicy policy = const UpdateUrlPolicy(),
  }) {
    if (json is! Map<String, Object?>) {
      throw const UpdateManifestException('not an object');
    }
    if (json.containsKey('tag_name') && json['assets'] is List) {
      return _fromGitHubRelease(json, policy);
    }
    final version = switch (json['version']) {
      final String text => AppVersion.tryParse(text),
      _ => null,
    };
    if (version == null) {
      throw const UpdateManifestException('"version" is missing or wrong');
    }
    final pubDate = switch (json['pubDate']) {
      null => null,
      final String text => DateTime.tryParse(text),
      _ => null,
    };
    final minimumVersion = switch (json['minimumVersion']) {
      null => null,
      final String text =>
        AppVersion.tryParse(text) ??
            (throw const UpdateManifestException('"minimumVersion" is wrong')),
      _ => throw const UpdateManifestException('"minimumVersion" is wrong'),
    };
    final notes = switch (json['notes']) {
      null => const <String, String>{},
      final String text => {'en': text},
      final Map<String, Object?> map => {
        for (final MapEntry(:key, :value) in map.entries)
          if (value is String) key: value,
      },
      _ => throw const UpdateManifestException('"notes" is wrong'),
    };
    final entries = switch (json['platforms']) {
      final Map<String, Object?> map => map,
      _ => throw const UpdateManifestException('"platforms" is missing'),
    };
    final platforms = <String, UpdateAsset>{};
    final invalid = <String, String>{};
    for (final MapEntry(:key, :value) in entries.entries) {
      try {
        platforms[key] = _asset(value, policy);
      } on UpdateManifestException catch (error) {
        invalid[key] = error.message;
      }
    }
    return UpdateManifest(
      version: version,
      pubDate: pubDate,
      notes: notes,
      minimumVersion: minimumVersion,
      platforms: platforms,
      invalidPlatforms: invalid,
    );
  }

  /// Parses GitHub REST API `GET /repos/fwz233-RE/BaoLink/releases/latest`.
  static UpdateManifest _fromGitHubRelease(
    Map<String, Object?> json,
    UpdateUrlPolicy policy,
  ) {
    if (json['draft'] == true) {
      throw const UpdateManifestException('release is a draft');
    }
    final rawTag = switch (json['tag_name']) {
      final String s => s.trim(),
      _ => '',
    };
    final version = AppVersion.tryParse(rawTag);
    if (version == null) {
      throw UpdateManifestException('invalid GitHub tag_name "$rawTag"');
    }
    final pubDate = switch (json['published_at']) {
      final String s => DateTime.tryParse(s),
      _ => null,
    };
    final body = switch (json['body']) {
      final String s => s.trim(),
      _ => '',
    };
    final notes = body.isEmpty
        ? const <String, String>{}
        : <String, String>{'zh': body, 'en': body};

    final rawAssets = json['assets'] as List<Object?>;
    final platforms = <String, UpdateAsset>{};
    final invalid = <String, String>{};

    for (final item in rawAssets) {
      if (item is! Map<String, Object?>) continue;
      final name = switch (item['name']) {
        final String s => s.trim(),
        _ => '',
      };
      final platform = platformForAssetName(name);
      if (platform == null) continue;
      try {
        final urlText = item['browser_download_url'];
        final url = urlText is String ? Uri.tryParse(urlText) : null;
        if (url == null) {
          throw const UpdateManifestException('"browser_download_url" missing');
        }
        if (!policy.allows(url)) {
          throw UpdateManifestException(
            '"$url" is not an allowed BaoLink GitHub Release URL',
          );
        }
        final size = item['size'];
        if (size is! int || size <= 0) {
          throw const UpdateManifestException('"size" is missing or wrong');
        }
        var sha = '';
        if (item['digest'] case final String digest when digest.isNotEmpty) {
          final stripped = digest.startsWith('sha256:')
              ? digest.substring('sha256:'.length)
              : digest;
          if (!_hex64.hasMatch(stripped)) {
            throw const UpdateManifestException('"digest" is malformed');
          }
          sha = stripped.toLowerCase();
        }
        platforms[platform] = UpdateAsset(
          url: url,
          size: size,
          sha256: sha,
        );
      } on UpdateManifestException catch (error) {
        invalid[platform] = error.message;
      }
    }

    return UpdateManifest(
      version: version,
      pubDate: pubDate,
      notes: notes,
      platforms: platforms,
      invalidPlatforms: invalid,
    );
  }

  /// Maps a BaoLink GitHub Release asset filename to its update platform key.
  ///
  /// Only matches `BaoLink-*` installer packages (`.exe` on Windows, `.deb`
  /// on Linux, `-mac-*.zip` on macOS) so portable tarballs/zips or unrelated
  /// files are never mistaken for the self-updater package.
  static String? platformForAssetName(String name) {
    final lower = name.toLowerCase();
    if (!lower.startsWith('baolink-')) return null;
    final channel = lower.contains('-channel.');
    String? base;
    if (lower.endsWith('-windows-x64-setup.exe') ||
        lower.endsWith('-windows-x64-setup-channel.exe')) {
      base = 'windows-x64';
    } else if (lower.endsWith('-windows-arm64-setup.exe') ||
        lower.endsWith('-windows-arm64-setup-channel.exe')) {
      base = 'windows-arm64';
    } else if (lower.endsWith('-linux-amd64.deb') ||
        lower.endsWith('-linux-amd64-channel.deb') ||
        lower.endsWith('-linux-x64.deb')) {
      base = 'linux-x64';
    } else if (lower.endsWith('-linux-arm64.deb') ||
        lower.endsWith('-linux-arm64-channel.deb')) {
      base = 'linux-arm64';
    } else if (lower.endsWith('-mac-arm64.zip') ||
        lower.endsWith('-mac-arm64-channel.zip')) {
      base = 'macos-arm64';
    } else if (lower.endsWith('-mac-x64.zip') ||
        lower.endsWith('-mac-x64-channel.zip')) {
      base = 'macos-x64';
    }
    if (base == null) return null;
    return channel ? '$base-channel' : base;
  }

  static final _hex64 = RegExp(r'^[0-9a-fA-F]{64}$');

  static UpdateAsset _asset(Object? json, UpdateUrlPolicy policy) {
    if (json is! Map<String, Object?>) {
      throw const UpdateManifestException('not an object');
    }
    final url = switch (json['url']) {
      final String text => Uri.tryParse(text),
      _ => null,
    };
    if (url == null) throw const UpdateManifestException('"url" is missing');
    if (!policy.allows(url)) {
      throw UpdateManifestException(
        '"$url" is not an https link on ${UpdateUrlPolicy.domain}$baolinkRepositorySlug',
      );
    }
    final size = json['size'];
    if (size is! int || size <= 0) {
      throw const UpdateManifestException('"size" is missing or wrong');
    }
    final sha = json['sha256'];
    if (sha is! String || !_hex64.hasMatch(sha)) {
      throw const UpdateManifestException('"sha256" is missing or wrong');
    }
    final rawSig = json['signature'];
    var signature = '';
    if (rawSig != null) {
      if (rawSig is! String ||
          (rawSig.isNotEmpty && _base64Length(rawSig) != 64)) {
        throw const UpdateManifestException('"signature" is missing or wrong');
      }
      signature = rawSig;
    }
    return UpdateAsset(
      url: url,
      size: size,
      sha256: sha.toLowerCase(),
      signature: signature,
    );
  }

  static int? _base64Length(String text) {
    try {
      return base64.decode(text).length;
    } on FormatException {
      return null;
    }
  }

  Map<String, Object?> toJson() => {
    'version': '$version',
    if (pubDate case final date?) 'pubDate': date.toUtc().toIso8601String(),
    if (notes.isNotEmpty) 'notes': notes,
    if (minimumVersion case final minimum?) 'minimumVersion': '$minimum',
    'platforms': {
      for (final MapEntry(:key, :value) in _platforms.entries)
        key: value.toJson(),
    },
  };
}
