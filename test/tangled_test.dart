import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:obtainium/app_sources/tangled.dart';
import 'package:obtainium/custom_errors.dart';
import 'package:obtainium/providers/source_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _owner = 'did:plc:owner';
const _repo = 'did:plc:repo';
const _url = 'https://tangled.org/example.com/Example';
const _blobDate = '2026-09-02T10:00:00Z';

Map<String, dynamic> _artifact(String name, String oid, String cid) => {
  'value': {
    'name': name,
    'subject': {'oid': oid},
    'artifact': {
      'ref': {r'$link': cid},
    },
    'createdAt': _blobDate,
  },
};

class _TangledFixture extends Tangled {
  final requests = <Uri>[];

  @override
  Future<http.Response> sourceRequest(
    String url,
    Map<String, dynamic> additionalSettings, {
    bool followRedirects = true,
    Object? postBody,
    Map<String, String>? headers,
  }) async {
    final uri = Uri.parse(url);
    requests.add(uri);
    expect(uri.host, 'api.tangled.org');
    final params = uri.queryParameters;
    final method = uri.pathSegments.last;
    final response = switch (method) {
      'blue.microcosm.identity.resolveMiniDoc' => {
        'did': _owner,
        'handle': params['identifier'],
      },
      'org.tangled.repo.getRepoByName'
          when params['owner'] == _owner && params['name'] == 'Example' =>
        _manifest,
      'org.tangled.repo.getRepoByRepoDid' when params['repoDid'] == _repo =>
        _manifest,
      'org.tangled.repo.listArtifacts' when params['subject'] == _repo =>
        params['cursor'] == 'next-assets'
            ? {
                'items': [
                  _artifact('app-universal.xapk', 'commit-1', 'bundle'),
                ],
              }
            : {
                'items': [
                  _artifact('notes.txt', 'commit-2', 'notes'),
                  _artifact('app.apk', 'tag-1', 'apk'),
                ],
                'cursor': 'next-assets',
              },
      'org.tangled.temp.git.listTags' when params['repo'] == _repo =>
        params['cursor'] == 'next-tags'
            ? {
                'tags': [
                  {
                    'name': 'refs/tags/android/v1.0',
                    'oid': 'commit-1',
                    'annotation': {
                      'oid': 'tag-1',
                      'message': 'Résumé\n',
                      'tagger': {'when': '2026-09-01T10:00:00Z'},
                    },
                  },
                ],
              }
            : {
                'tags': [
                  {
                    'name': 'v2.0',
                    'oid': 'commit-2',
                    'author': {'when': '2026-09-03T10:00:00Z'},
                  },
                ],
                'cursor': 'next-tags',
              },
      _ => throw StateError('Unexpected fixture request $uri'),
    };
    return http.Response.bytes(utf8.encode(jsonEncode(response)), 200);
  }

  static const _manifest = {
    'uri': 'at://$_repo/org.tangled.repo.manifest/self',
    'knot': 'knot.example.com',
    'value': {
      'declaration': {'owner': _owner, 'name': 'Example'},
    },
  };
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  const deviceChannel = MethodChannel('dev.fluttercommunity.plus/device_info');
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      pathChannel,
      (_) async => Directory.systemTemp.path,
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      deviceChannel,
      (_) async => {
        'version': {
          'codename': 'REL',
          'incremental': '',
          'release': '17',
          'sdkInt': 37,
        },
        for (final key in [
          'board',
          'bootloader',
          'brand',
          'device',
          'display',
          'fingerprint',
          'hardware',
          'host',
          'id',
          'manufacturer',
          'model',
          'product',
          'tags',
          'type',
        ])
          key: '',
        for (final key in [
          'time',
          'freeDiskSize',
          'totalDiskSize',
          'physicalRamSize',
          'availableRamSize',
        ])
          key: 0,
        'isPhysicalDevice': false,
        'isLowRamDevice': false,
      },
    );
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      deviceChannel,
      null,
    );
  });

  test('detects Tangled and standardizes repo and tag page URLs', () {
    final source = SourceProvider().getSource(_url);
    expect(source, isA<Tangled>());
    expect(
      source.standardizeUrl('tangled.org/@Example.com/Example/tags/v1?foo=bar'),
      _url,
    );
    expect(
      source.standardizeUrl('https://www.tangled.org/$_owner/Example.git'),
      'https://tangled.org/$_owner/Example',
    );
    expect(
      source.standardizeUrl('https://tangled.org/$_repo'),
      'https://tangled.org/$_repo',
    );
    expect(
      () => source.standardizeUrl('https://tangled.org/example.com'),
      throwsA(isA<InvalidURLError>()),
    );
  });

  test('does not auto-select Tangled for the legacy domain', () {
    final provider = SourceProvider();
    expect(
      provider.getSource('https://tangled.sh/example.com/Example'),
      isNot(isA<Tangled>()),
    );
  });

  test(
    'matches paginated artifacts on both a commit and an annotated tag',
    () async {
      final source = _TangledFixture();
      final details = await source.getLatestAPKDetails(_url, {});
      expect(details.version, 'android/v1.0');
      expect(details.names.name, 'Example');
      expect(details.changeLog, 'Résumé');
      expect(details.releaseDate, DateTime.parse(_blobDate));
      expect(details.releaseUrl, '$_url/tags/android%2Fv1.0');
      expect(details.apkUrls.map((entry) => entry.key), [
        'app-universal.xapk',
        'app.apk',
      ]);
      final download = Uri.parse(details.apkUrls.last.value);
      expect(download.origin, 'https://knot.example.com');
      expect(download.path, '/xrpc/com.atproto.sync.getBlob');
      expect(download.queryParameters, {'did': _repo, 'cid': 'apk'});
      expect(
        source.requests.map((request) => request.queryParameters['cursor']),
        containsAll(['next-assets', 'next-tags']),
      );
    },
  );

  test('uses the repo DID directly and tracks tags without APKs', () async {
    final source = _TangledFixture();
    final details = await source.getLatestAPKDetails(
      'https://tangled.org/$_repo',
      {'trackOnly': true},
    );
    expect(
      source.requests.first.path,
      '/xrpc/org.tangled.repo.getRepoByRepoDid',
    );
    expect(details.version, 'v2.0');
    expect(details.apkUrls, isEmpty);
    expect(details.allAssetUrls.single.key, 'notes.txt');
  });

  test('honors disabling fallback to older tags', () async {
    final source = _TangledFixture();
    final details = await source.getLatestAPKDetails(_url, {
      'fallbackToOlderReleases': false,
    });
    expect(details.version, 'v2.0');
    expect(details.apkUrls, isEmpty);
  });
}
