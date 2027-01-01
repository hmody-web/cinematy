import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tv_models.dart';

dynamic _decodeJsonInIsolate(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const <dynamic>[];
  try {
    return jsonDecode(trimmed);
  } catch (_) {
    return const <dynamic>[];
  }
}

List<TvCategory> _parseCategoriesInIsolate(dynamic data) {
  final dynamic decoded = data is String ? _decodeJsonInIsolate(data) : data;
  final List<dynamic> list = decoded is List
      ? decoded
      : (decoded is Map ? decoded.values.toList(growable: false) : const <dynamic>[]);
  final parsed = list
      .whereType<Map>()
      .map((e) => TvCategory.fromJson(Map<String, dynamic>.from(e)))
      .where((e) => e.id.isNotEmpty)
      .toList(growable: false);
  return sortTvCategoriesSmart(parsed);
}

List<TvChannel> _parseChannelsInIsolate(dynamic data) {
  final dynamic decoded = data is String ? _decodeJsonInIsolate(data) : data;
  final List<dynamic> list = decoded is List
      ? decoded
      : (decoded is Map ? decoded.values.toList(growable: false) : const <dynamic>[]);
  final parsed = list
      .whereType<Map>()
      .map((e) => TvChannel.fromJson(Map<String, dynamic>.from(e)))
      .where((e) => e.id > 0 && e.name.isNotEmpty)
      .toList(growable: false);
  return sortTvChannelsSmart(parsed);
}

class TvSourceConfig {
  const TvSourceConfig({
    required this.server,
    required this.username,
    required this.password,
  });

  final String server;
  final String username;
  final String password;

  bool get isConfigured =>
      server.trim().isNotEmpty &&
      username.trim().isNotEmpty &&
      password.trim().isNotEmpty;

  String get cacheNamespace =>
      '${server.trim()}|${username.trim()}'.replaceAll(RegExp(r'[^a-zA-Z0-9]+'), '_');

  static TvSourceConfig active = TvSourceConfig.fromEnvironment();

  factory TvSourceConfig.fromEnvironment() => const TvSourceConfig(
        server: String.fromEnvironment(
          'CINEMATY_TV_SERVER',
          defaultValue: 'http://ultramax.online:2052',
        ),
        username: String.fromEnvironment(
          'CINEMATY_TV_USERNAME',
          defaultValue: '17860075088178',
        ),
        password: String.fromEnvironment(
          'CINEMATY_TV_PASSWORD',
          defaultValue: '96904663972136',
        ),
      );
}

class XtreamTvService {
  XtreamTvService({TvSourceConfig? config, Dio? dio})
      : config = config ?? TvSourceConfig.active,
        _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 8),
                receiveTimeout: const Duration(seconds: 15),
                sendTimeout: const Duration(seconds: 8),
                // Many Xtream servers behind Cloudflare return application/octet-stream
                // instead of application/json. Read as plain text and decode safely.
                responseType: ResponseType.plain,
                headers: streamHeaders,
              ),
            );

  // Standard IPTV/VLC User-Agent accepted by Xtream panels and Cloudflare.
  static const Map<String, String> streamHeaders = <String, String>{
    'Accept': '*/*',
    'User-Agent': 'VLC/3.0.20 LibVLC/3.0.20',
  };

  TvSourceConfig config;
  final Dio _dio;

  static const _activeServerKey = 'cinematy_active_tv_server_config';

  // Fast in-memory cache so navigating back to TV is instantaneous.
  static final Map<String, List<TvCategory>> _memoryCategories =
      <String, List<TvCategory>>{};
  static final Map<String, List<TvChannel>> _memoryChannels =
      <String, List<TvChannel>>{};
  static final Map<String, Future<dynamic>> _inFlight =
      <String, Future<dynamic>>{};
  static bool _prewarmStarted = false;

  /// Synchronous RAM peek so TvScreen renders channels on frame 1 (0ms wait).
  List<TvCategory> peekMemoryCategories() =>
      _memoryCategories[config.cacheNamespace] ?? const <TvCategory>[];

  List<TvChannel> peekMemoryChannels({String? categoryId}) {
    final all =
        _memoryChannels['${config.cacheNamespace}|all'] ?? const <TvChannel>[];
    if (categoryId == null || categoryId.isEmpty) return all;
    return all
        .where((c) => c.categoryId == categoryId)
        .toList(growable: false);
  }

  /// Silently warms disk cache (and network if empty) in background isolates
  /// after HomeScreen settles so opening the TV tab is instantaneous.
  static Future<void> prewarmInBackground() async {
    if (_prewarmStarted) return;
    _prewarmStarted = true;
    try {
      await restoreActiveConfig();
      final service = XtreamTvService();
      if (!service.config.isConfigured) return;
      final cached = await Future.wait([
        service.readCachedCategories(),
        service.readCachedChannels(),
      ]);
      final cachedChs = cached[1] as List<TvChannel>;
      if (cachedChs.isEmpty) {
        await Future.wait([
          service.getCategories(),
          service.getChannels(),
        ]);
      }
    } catch (_) {}
  }

  static Future<void> restoreActiveConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_activeServerKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final map = Map<String, dynamic>.from(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
      TvSourceConfig.active = TvSourceConfig(
        server: map['server'] as String? ?? TvSourceConfig.fromEnvironment().server,
        username: map['username'] as String? ?? '',
        password: map['password'] as String? ?? '',
      );
    } catch (_) {}
  }

  static Future<void> setActiveConfig(TvSourceConfig value) async {
    TvSourceConfig.active = value;
    _memoryCategories.clear();
    _memoryChannels.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _activeServerKey,
      jsonEncode({
        'server': value.server,
        'username': value.username,
        'password': value.password,
      }),
    );
  }

  String get _base => config.server.replaceAll(RegExp(r'/+$'), '');

  String get _endpoint => '$_base/player_api.php';

  Map<String, dynamic> _query(String action, [Map<String, dynamic>? extra]) => {
        'username': config.username,
        'password': config.password,
        'action': action,
        ...?extra,
      };

  static dynamic _decodeBody(dynamic data) {
    if (data is List || data is Map) return data;
    if (data is String) {
      final trimmed = data.trim();
      if (trimmed.isEmpty) return const <dynamic>[];
      try {
        return jsonDecode(trimmed);
      } catch (_) {
        return const <dynamic>[];
      }
    }
    return data;
  }

  Future<File?> _cacheFile(String kind) async {
    if (kIsWeb) return null;
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/cinematy_tv_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      return File('${dir.path}/${config.cacheNamespace}_$kind.json');
    } catch (_) {
      return null;
    }
  }

  Future<List<TvCategory>> readCachedCategories() async {
    await _syncConfig();
    final mem = _memoryCategories[config.cacheNamespace];
    if (mem != null && mem.isNotEmpty) return mem;

    final file = await _cacheFile('categories');
    if (file == null || !await file.exists()) return const <TvCategory>[];
    try {
      final content = await file.readAsString();
      final list = kIsWeb
          ? _parseCategoriesInIsolate(content)
          : await compute(_parseCategoriesInIsolate, content);
      if (list.isNotEmpty) {
        _memoryCategories[config.cacheNamespace] = list;
      }
      return list;
    } catch (_) {
      return const <TvCategory>[];
    }
  }

  Future<List<TvChannel>> readCachedChannels({String? categoryId}) async {
    await _syncConfig();
    final key = '${config.cacheNamespace}|all';
    var all = _memoryChannels[key];
    if (all == null || all.isEmpty) {
      final file = await _cacheFile('channels_all');
      if (file != null && await file.exists()) {
        try {
          final content = await file.readAsString();
          all = kIsWeb
              ? _parseChannelsInIsolate(content)
              : await compute(_parseChannelsInIsolate, content);
          if (all.isNotEmpty) {
            _memoryChannels[key] = all;
          }
        } catch (_) {
          all = const <TvChannel>[];
        }
      } else {
        all = const <TvChannel>[];
      }
    }
    if (categoryId == null || categoryId.isEmpty) return all;
    return all
        .where((c) => c.categoryId == categoryId)
        .toList(growable: false);
  }

  List<TvCategory> _parseCategories(dynamic data) {
    final list = _asList(_decodeBody(data));
    final parsed = list
        .whereType<Map>()
        .map((e) => TvCategory.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.id.isNotEmpty)
        .toList(growable: false);
    return sortTvCategoriesSmart(parsed);
  }

  List<TvChannel> _parseChannels(dynamic data) {
    final list = _asList(_decodeBody(data));
    final parsed = list
        .whereType<Map>()
        .map((e) => TvChannel.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.id > 0 && e.name.isNotEmpty)
        .toList(growable: false);
    return sortTvChannelsSmart(parsed);
  }

  Future<void> _saveCache(String kind, dynamic data) async {
    final file = await _cacheFile(kind);
    if (file == null) return;
    try {
      if (data is String && data.trim().isNotEmpty) {
        await file.writeAsString(data, flush: false);
      } else {
        final decoded = _decodeBody(data);
        await file.writeAsString(jsonEncode(decoded), flush: false);
      }
    } catch (_) {}
  }

  Future<List<TvCategory>> getCategories({bool forceRefresh = false}) async {
    await _syncConfig();
    _ensureConfigured();
    final cacheKey = config.cacheNamespace;

    if (!forceRefresh) {
      final mem = _memoryCategories[cacheKey];
      if (mem != null && mem.isNotEmpty) return mem;
    }

    final flightKey = 'cats|$cacheKey';
    final pending = _inFlight[flightKey];
    if (pending != null && !forceRefresh) {
      return await pending as List<TvCategory>;
    }

    Future<List<TvCategory>> load() async {
      final response = await _dio.get<dynamic>(
        _endpoint,
        queryParameters: _query('get_live_categories'),
      );
      final categories = kIsWeb
          ? _parseCategoriesInIsolate(response.data)
          : await compute(_parseCategoriesInIsolate, response.data);
      if (categories.isNotEmpty) {
        _memoryCategories[cacheKey] = categories;
        unawaited(_saveCache('categories', response.data));
      }
      return categories;
    }

    final future = load();
    _inFlight[flightKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[flightKey], future)) _inFlight.remove(flightKey);
    }
  }

  Future<List<TvChannel>> getChannels({
    String? categoryId,
    bool forceRefresh = false,
  }) async {
    await _syncConfig();
    _ensureConfigured();
    final isAll = categoryId == null || categoryId.isEmpty;
    final memKey = '${config.cacheNamespace}|all';

    if (!forceRefresh && !isAll) {
      final cachedAll = _memoryChannels[memKey];
      if (cachedAll != null && cachedAll.isNotEmpty) {
        return cachedAll
            .where((c) => c.categoryId == categoryId)
            .toList(growable: false);
      }
    }
    if (!forceRefresh && isAll) {
      final cachedAll = _memoryChannels[memKey];
      if (cachedAll != null && cachedAll.isNotEmpty) return cachedAll;
    }

    final flightKey = 'chs|${config.cacheNamespace}|${categoryId ?? 'all'}';
    final pending = _inFlight[flightKey];
    if (pending != null && !forceRefresh) {
      return await pending as List<TvChannel>;
    }

    Future<List<TvChannel>> load() async {
      final response = await _dio.get<dynamic>(
        _endpoint,
        queryParameters: _query(
          'get_live_streams',
          isAll ? null : {'category_id': categoryId},
        ),
      );
      final channels = kIsWeb
          ? _parseChannelsInIsolate(response.data)
          : await compute(_parseChannelsInIsolate, response.data);
      if (isAll && channels.isNotEmpty) {
        _memoryChannels[memKey] = channels;
        unawaited(_saveCache('channels_all', response.data));
      }
      return channels;
    }

    final future = load();
    _inFlight[flightKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[flightKey], future)) _inFlight.remove(flightKey);
    }
  }

  /// مكتبة المسلسلات من نفس Xtream المصدر المستخدم لقنوات التلفاز.
  Future<List<Map<String, dynamic>>> getSeriesCatalog() async {
    await _syncConfig();
    _ensureConfigured();
    final response = await _dio.get<dynamic>(
      _endpoint,
      queryParameters: _query('get_series'),
    );
    return _asList(_decodeBody(response.data))
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);
  }

  /// تفاصيل مسلسل Xtream، وتشمل عادةً info + seasons + episodes.
  Future<Map<String, dynamic>> getSeriesInfo(String seriesId) async {
    await _syncConfig();
    _ensureConfigured();
    final response = await _dio.get<dynamic>(
      _endpoint,
      queryParameters: _query('get_series_info', {'series_id': seriesId}),
    );
    final data = _decodeBody(response.data);
    if (data is Map) return Map<String, dynamic>.from(data);
    return const <String, dynamic>{};
  }

  /// يحول أي مسار ترجمة/وسائط يعيده Xtream إلى رابط كامل على نفس السيرفر.
  String absoluteMediaUrl(String value) {
    final raw = value.trim();
    if (raw.isEmpty) return '';
    if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
    if (raw.startsWith('/')) return '$_base$raw';
    return '$_base/$raw';
  }

  /// رابط تشغيل حلقة مسلسل من نفس حساب Xtream.
  String seriesEpisodeUrl({required String episodeId, String extension = 'mp4'}) {
    final ext = extension.trim().isEmpty
        ? 'mp4'
        : extension.trim().replaceFirst(RegExp(r'^\.'), '');
    return '$_base/series/${Uri.encodeComponent(config.username)}/${Uri.encodeComponent(config.password)}/${Uri.encodeComponent(episodeId)}.$ext';
  }

  /// Raw MPEG-TS URL (primary for media_kit / libmpv on both iOS & Android).
  String streamUrl(TvChannel channel) =>
      '$_base/live/${Uri.encodeComponent(config.username)}/${Uri.encodeComponent(config.password)}/${channel.id}.ts';

  /// HLS (.m3u8) URL (fallback for media_kit and primary for native iOS AVPlayer PiP).
  String hlsStreamUrl(TvChannel channel) =>
      '$_base/live/${Uri.encodeComponent(config.username)}/${Uri.encodeComponent(config.password)}/${channel.id}.m3u8';

  /// Legacy Xtream direct URL without /live/ prefix or extension.
  String directStreamUrl(TvChannel channel) =>
      '$_base/${Uri.encodeComponent(config.username)}/${Uri.encodeComponent(config.password)}/${channel.id}';

  /// Ordered stream URLs to try automatically if the panel rejects one format.
  List<String> streamCandidates(TvChannel channel) => <String>[
        streamUrl(channel),
        hlsStreamUrl(channel),
        directStreamUrl(channel),
      ];

  static List<dynamic> _asList(dynamic data) {
    if (data is List) return data;
    if (data is Map && data['data'] is List) return data['data'] as List;
    return const [];
  }

  Future<void> _syncConfig() async {
    await restoreActiveConfig();
    config = TvSourceConfig.active;
  }

  void _ensureConfigured() {
    if (!config.isConfigured) {
      throw StateError('TV_SOURCE_NOT_CONFIGURED');
    }
  }
}

/// Orders TV categories cleanly so major Arabic, Sports, Iraq, News, Movies,
/// and Kids categories appear first (matching Cinema Max UX).
List<TvCategory> sortTvCategoriesSmart(List<TvCategory> categories) {
  int priority(String name) {
    final n = name.toLowerCase();
    if (n.contains('bein') || n.contains('بي ان') || n.contains('بين')) return 1;
    if (n.contains('ssc') || n.contains('رياض') || n.contains('sport')) return 2;
    if (n.contains('العراق') || n.contains('عراق') || n.contains('iraq')) return 3;
    if (n.contains('mbc') || n.contains('إم بي سي')) return 4;
    if (n.contains('osn') || n.contains('shahid') || n.contains('شاهد')) return 5;
    if (n.contains('أفلام') || n.contains('افلام') || n.contains('movie') || n.contains('cinema')) return 6;
    if (n.contains('أخبار') || n.contains('اخبار') || n.contains('news')) return 7;
    if (n.contains('أطفال') || n.contains('اطفال') || n.contains('kids') || n.contains('cartoon')) return 8;
    if (n.contains('عربي') || n.contains('arab')) return 9;
    return 50;
  }

  final copy = List<TvCategory>.from(categories);
  copy.sort((a, b) {
    final pa = priority(a.name);
    final pb = priority(b.name);
    if (pa != pb) return pa.compareTo(pb);
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return copy;
}

/// Orders channels naturally (e.g. beIN Sports 1, 2, 3, ..., 10) and puts
/// higher-stability/quality feeds first within the same channel number.
List<TvChannel> sortTvChannelsSmart(List<TvChannel> channels) {
  int networkPriority(TvChannel c) {
    final n = c.name.toLowerCase();
    if (n.contains('bein') || n.contains('بي ان')) return 1;
    if (n.contains('ssc')) return 2;
    if (n.contains('mbc')) return 3;
    if (n.contains('osn')) return 4;
    return 10;
  }

  int qualityRank(String name) {
    final n = name.toLowerCase();
    if (n.contains('4k') || n.contains('uhd')) return 1;
    if (n.contains('fhd') || n.contains('1080')) return 2;
    if (n.contains('hd') || n.contains('720')) return 3;
    if (n.contains('hevc') || n.contains('h265')) return 4;
    if (n.contains('sd') || n.contains('low')) return 5;
    return 6;
  }

  int? channelNumber(String name) {
    final m = RegExp(r'(\d{1,3})').firstMatch(name);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  final copy = List<TvChannel>.from(channels);
  copy.sort((a, b) {
    final na = networkPriority(a);
    final nb = networkPriority(b);
    if (na != nb) return na.compareTo(nb);

    final ga = a.groupKey;
    final gb = b.groupKey;
    if (ga != gb) {
      final baseA = ga.replaceAll(RegExp(r'\d+'), '').trim();
      final baseB = gb.replaceAll(RegExp(r'\d+'), '').trim();
      if (baseA == baseB) {
        final numA = channelNumber(a.name) ?? 9999;
        final numB = channelNumber(b.name) ?? 9999;
        if (numA != numB) return numA.compareTo(numB);
      }
      return ga.compareTo(gb);
    }

    final qa = qualityRank(a.name);
    final qb = qualityRank(b.name);
    if (qa != qb) return qa.compareTo(qb);

    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return copy;
}
