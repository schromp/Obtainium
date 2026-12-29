import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:obtainium/app_sources/app_source.dart';
import 'package:obtainium/components/generated_form_model.dart';
import 'package:obtainium/custom_errors.dart';
import 'package:obtainium/models/app.dart';
import 'package:obtainium/models/typed_settings.dart';
import 'package:obtainium/providers/settings_provider.dart';
import 'package:obtainium/services/apk_filter_service.dart';
import 'package:obtainium/services/http_service.dart';
import 'package:obtainium/utils/min_update_age.dart';

class Tangled extends AppSource {
  static const _webHost = 'tangled.org';
  static const _apiHost = 'api.tangled.org';
  static final _did = RegExp(r'^did:[a-z0-9]+:[a-zA-Z0-9._:%-]+$');
  static final _manifestUri = RegExp(
    r'^at://([^/]+)/org\.tangled\.repo\.manifest/self$',
  );
  static final _handle = RegExp(r'^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$');
  static final _repoName = RegExp(r'^[a-zA-Z0-9._~-]+$');

  Tangled() {
    hosts = [_webHost];
    allowOverride = false;
    showReleaseDateAsVersionToggle = true;
    urlsAlwaysHaveExtension = true;
  }

  @override
  String get versionSourceStandardLabel => tr('releaseTag');

  @override
  List<List<GeneratedFormItem>>
  get additionalSourceAppSpecificSettingFormItems => [
    AppSource.fallbackToOlderReleasesFormItem,
  ];

  @override
  String sourceSpecificStandardizeURL(String url, {bool forSelection = false}) {
    final uri = Uri.tryParse(url);
    if (uri == null || !matchesHost(uri.host) || uri.userInfo.isNotEmpty) {
      throw InvalidURLError(name);
    }

    final parts = uri.pathSegments.where((part) => part.isNotEmpty).toList();
    if (parts.isEmpty) {
      throw InvalidURLError(name);
    }

    var owner = parts.first.replaceFirst(RegExp(r'^@'), '');
    if (!_did.hasMatch(owner)) {
      if (!_handle.hasMatch(owner)) {
        throw InvalidURLError(name);
      }

      owner = owner.toLowerCase();
    } else if (parts.length == 1) {
      return Uri.https(_webHost, '').replace(pathSegments: [owner]).toString();
    }

    if (parts.length < 2) {
      throw InvalidURLError(name);
    }

    final repoName = parts[1].replaceFirst(RegExp(r'\.git$'), '');
    if (!_repoName.hasMatch(repoName) || repoName == '.' || repoName == '..') {
      throw InvalidURLError(name);
    }

    return Uri.https(
      _webHost,
      '',
    ).replace(pathSegments: [owner, repoName]).toString();
  }

  @override
  String changeLogPageFromStandardUrl(String standardUrl) =>
      '$standardUrl/tags';

  Future<Map<String, dynamic>> _query(
    String method,
    Map<String, String> parameters,
    Map<String, dynamic> settings,
  ) async {
    final url = Uri.https(_apiHost, '/xrpc/$method', parameters);
    final response = await sourceRequest(url.toString(), settings);
    ensureHttpSuccess(response);
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  Stream<Map<String, dynamic>> _list(
    String method,
    Map<String, String> parameters,
    String itemsKey,
    Map<String, dynamic> settings,
  ) async* {
    String? cursor;
    final seenCursors = <String>{};
    do {
      final page = await _query(method, {
        ...parameters,
        'cursor': ?cursor,
      }, settings);
      for (final item in page[itemsKey] as List) {
        yield item as Map<String, dynamic>;
      }
      cursor = page['cursor'] as String?;
    } while (cursor != null && cursor.isNotEmpty && seenCursors.add(cursor));
  }

  @override
  Future<APKDetails> getLatestAPKDetails(
    String standardUrl,
    Map<String, dynamic> additionalSettings,
  ) async {
    final repoUrl = Uri.parse(standardUrl);
    final parts = repoUrl.pathSegments;
    final repoName = parts.length > 1 ? parts[1] : null;
    final owner = parts.first;
    var ownerDid = owner;
    if (!_did.hasMatch(ownerDid)) {
      final identity = await _query('blue.microcosm.identity.resolveMiniDoc', {
        'identifier': owner,
      }, additionalSettings);
      if (identity['handle'] != owner) {
        throw InvalidURLError(name);
      }

      ownerDid = identity['did'] as String;
    }

    final repo = repoName == null
        ? await _query('org.tangled.repo.getRepoByRepoDid', {
            'repoDid': ownerDid,
          }, additionalSettings)
        : await _query('org.tangled.repo.getRepoByName', {
            'owner': ownerDid,
            'name': repoName,
          }, additionalSettings);
    final repoDid = _manifestUri.firstMatch(repo['uri'] as String)?.group(1);
    final declaration = repo['value']['declaration'];
    final names = AppNames(
      repoName == null ? declaration['owner'] as String : owner,
      declaration['name'] as String,
    );
    final knotHost = repo['knot'] as String?;
    final knot = knotHost == null ? null : Uri.tryParse('https://$knotHost');
    if (repoDid == null ||
        !_did.hasMatch(repoDid) ||
        knot == null ||
        knot.host.isEmpty ||
        knot.userInfo.isNotEmpty ||
        knot.path.isNotEmpty ||
        knot.hasQuery ||
        knot.hasFragment) {
      throw NoReleasesError();
    }

    final assetsByOid = <String, Map<String, ({Uri url, DateTime? date})>>{};
    await for (final item in _list(
      'org.tangled.repo.listArtifacts',
      {'subject': repoDid, 'limit': '1000'},
      'items',
      additionalSettings,
    )) {
      final value = item['value'];
      final filename = value['name'] as String;
      if (filename.isEmpty ||
          filename.contains('/') ||
          filename.contains('\\')) {
        continue;
      }

      final cid = value['artifact']['ref'][r'$link'] as String;
      final url = knot.replace(
        path: '/xrpc/com.atproto.sync.getBlob',
        queryParameters: {'did': repoDid, 'cid': cid},
      );
      final oid = value['subject']['oid'] as String;
      (assetsByOid[oid] ??= {}).putIfAbsent(
        filename,
        () => (url: url, date: DateTime.tryParse(value['createdAt'] as String)),
      );
    }

    final trackOnly = additionalSettings['trackOnly'] == true;
    final fallback = additionalSettings['fallbackToOlderReleases'] != false;
    final settings = SettingsProvider();
    await settings.initializeSettings();
    final apkFilter =
        TypedSettings(additionalSettings).getStringOrNull('apkFilterRegEx') ??
        settings.globalApkFilterRegEx;
    final minAgeDays = await effectiveMinUpdateAgeDays(
      additionalSettings,
      settingsProvider: settings,
    );
    APKDetails? newest;
    var hasTags = false;
    await for (final tag in _list(
      'org.tangled.temp.git.listTags',
      {'repo': repoDid},
      'tags',
      additionalSettings,
    )) {
      hasTags = true;
      final annotation = tag['annotation'];
      final version = (tag['name'] as String).replaceFirst(
        RegExp(r'^refs/tags/'),
        '',
      );
      final assets = {
        ...?assetsByOid[tag['oid']],
        ...?assetsByOid[annotation?['oid']],
      };
      final allUrls = <MapEntry<String, String>>[];
      final apkUrls = <MapEntry<String, String>>[];
      for (final asset in assets.entries) {
        final entry = MapEntry(asset.key, asset.value.url.toString());
        allUrls.add(entry);
        if (AppSource.isApkOrContainerFile(asset.key)) {
          apkUrls.add(entry);
        }
      }

      final matchingApks = filterApks(
        apkUrls,
        apkFilter,
        additionalSettings['invertAPKFilter'],
      );
      if (fallback && !trackOnly && matchingApks.isEmpty) {
        continue;
      }

      final tagDate = DateTime.tryParse(
        (annotation?['tagger']?['when'] ?? tag['author']?['when'] ?? '')
            as String,
      );
      var releaseDate = tagDate;
      for (final apk in matchingApks) {
        final date = assets[apk.key]?.date;
        if (date != null &&
            (releaseDate == null || date.isAfter(releaseDate))) {
          releaseDate = date;
        }
      }

      final details = APKDetails(
        version,
        apkUrls,
        names,
        releaseDate: releaseDate,
        changeLog: (annotation?['message'] as String?)?.trim(),
        releaseUrl: repoUrl
            .replace(pathSegments: [names.author, names.name, 'tags', version])
            .toString(),
        allAssetUrls: allUrls,
      );
      newest ??= details;
      if (!isReleaseTooYoung(releaseDate, minAgeDays)) {
        return details;
      }
    }

    if (newest != null) {
      return newest;
    }

    if (hasTags) {
      throw NoAPKError();
    }

    throw NoReleasesError();
  }
}
