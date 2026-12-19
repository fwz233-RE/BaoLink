import 'dart:convert';

import 'package:baocode/update/update_manifest.dart';
import 'package:baocode/update/version.dart';
import 'package:flutter_test/flutter_test.dart';

final _signature = base64.encode(List.filled(64, 7));

Map<String, Object?> _asset({
  String url =
      'https://github.com/fwz233-RE/BaoLink/releases/download/v1.2.0/BaoLink-1.2.0-windows-x64-setup.exe',
  Object? size = 1000,
  Object? sha256,
  Object? signature,
}) => {
  'url': url,
  'size': ?size,
  'sha256': sha256 ?? 'a' * 64,
  'signature': signature ?? _signature,
};

String _manifest({
  Object? version = '1.2.0+12',
  Object? notes = const {'en': 'Fixes', 'zh': '修复'},
  Object? minimumVersion,
  Object? platforms,
}) => jsonEncode({
  'version': ?version,
  'pubDate': '2026-10-04T00:00:00Z',
  'notes': ?notes,
  'minimumVersion': ?minimumVersion,
  'platforms':
      platforms ??
      {
        'windows-x64': _asset(),
        'macos-arm64': _asset(
          url:
              'https://github.com/fwz233-RE/BaoLink/releases/download/v1.2.0/BaoLink-1.2.0-mac-arm64.zip',
        ),
      },
});

void main() {
  group('UpdateManifest (GitHub Releases API)', () {
    test('parses live GitHub Releases JSON for Windows x64/arm64 and Linux amd64/arm64', () {
      final ghJson = jsonEncode({
        'tag_name': 'v1.0.2',
        'draft': false,
        'prerelease': false,
        'published_at': '2026-12-19T14:00:00Z',
        'body': '## BaoLink v1.0.2\n- Built-in GitHub Releases self-update',
        'assets': [
          {
            'name': 'BaoLink-1.0.2-windows-x64-setup.exe',
            'size': 27061861,
            'digest': 'sha256:${'1' * 64}',
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/BaoLink-1.0.2-windows-x64-setup.exe',
          },
          {
            'name': 'BaoLink-1.0.2-windows-arm64-setup.exe',
            'size': 25686086,
            'digest': 'sha256:${'2' * 64}',
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/BaoLink-1.0.2-windows-arm64-setup.exe',
          },
          {
            'name': 'BaoLink-1.0.2-linux-amd64.deb',
            'size': 23517872,
            'digest': 'sha256:${'3' * 64}',
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/BaoLink-1.0.2-linux-amd64.deb',
          },
          {
            'name': 'BaoLink-1.0.2-linux-amd64.tar.gz',
            'size': 32496841,
            'digest': 'sha256:${'9' * 64}',
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/BaoLink-1.0.2-linux-amd64.tar.gz',
          },
          {
            'name': 'BaoLink-1.0.2-linux-arm64.deb',
            'size': 21995712,
            'digest': 'sha256:${'4' * 64}',
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/BaoLink-1.0.2-linux-arm64.deb',
          },
          {
            'name': 'SHA256SUMS.txt',
            'size': 602,
            'browser_download_url':
                'https://github.com/fwz233-RE/BaoLink/releases/download/v1.0.2/SHA256SUMS.txt',
          },
        ],
      });

      final manifest = UpdateManifest.parse(ghJson);
      expect(manifest.version, AppVersion.parse('1.0.2'));
      expect(manifest.pubDate, DateTime.utc(2026, 12, 19, 14));
      expect(manifest.notesFor('zh'), contains('BaoLink v1.0.2'));
      expect(
        manifest.platforms,
        containsAll(['windows-x64', 'windows-arm64', 'linux-x64', 'linux-arm64']),
      );

      final win = manifest.assetFor('windows-x64')!;
      expect(win.fileName, 'BaoLink-1.0.2-windows-x64-setup.exe');
      expect(win.size, 27061861);
      expect(win.sha256, '1' * 64);

      final linuxArm = manifest.assetFor('linux-arm64')!;
      expect(linuxArm.fileName, 'BaoLink-1.0.2-linux-arm64.deb');
      expect(linuxArm.sha256, '4' * 64);
    });

    test('strictly rejects baocode.dev and baocode-dev/baocode download URLs', () {
      UpdateManifest at(String url) => UpdateManifest.parse(
        _manifest(platforms: {'windows-x64': _asset(url: url)}),
      );
      for (final rejected in [
        'https://baocode.dev/releases/1.2.0/BaoCode-1.2.0-setup.exe',
        'https://dl.baocode.dev/releases/1.2.0/BaoCode-1.2.0-setup.exe',
        'https://github.com/baocode-dev/baocode/releases/download/v2.0.15/BaoCode-2.0.15-setup.exe',
        'https://github.com/evil-user/BaoLink/releases/download/v1.2.0/BaoLink-1.2.0-windows-x64-setup.exe',
        'http://github.com/fwz233-RE/BaoLink/releases/download/v1.2.0/x.exe',
        'https://evil.example/x.exe',
      ]) {
        expect(
          () => at(rejected).assetFor('windows-x64'),
          throwsA(isA<UpdateManifestException>()),
          reason: 'Must reject $rejected',
        );
      }

      for (final allowed in [
        'https://github.com/fwz233-RE/BaoLink/releases/download/v1.2.0/BaoLink-1.2.0-windows-x64-setup.exe',
        'https://objects.githubusercontent.com/github-production-release-asset/12345',
      ]) {
        expect(
          at(allowed).assetFor('windows-x64'),
          isNotNull,
          reason: 'Must allow $allowed',
        );
      }
    });

    test('allows local override server origin when BAOLINK_UPDATE_URL is set', () {
      final policy = UpdateUrlPolicy.forManifest(
        Uri.parse('http://127.0.0.1:8080/latest.json'),
      );
      final manifest = UpdateManifest.parse(
        _manifest(
          platforms: {
            'windows-x64': _asset(url: 'http://127.0.0.1:8080/BaoLink-setup.exe'),
          },
        ),
        policy: policy,
      );
      expect(manifest.assetFor('windows-x64'), isNotNull);
      expect(
        UpdateUrlPolicy.forManifest(Uri.parse(defaultManifestUrl)).extraOrigins,
        isEmpty,
      );
    });
  });
}
