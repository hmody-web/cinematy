import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import '../../core/network/api_cache.dart';
import '../../core/utils/json_utils.dart';
import '../models/category.dart';
import '../models/content_details.dart';
import '../models/episode.dart';
import '../models/media_item.dart';
import '../models/network_access_state.dart';
import '../models/video_source.dart';
import '../../features/tv/xtream_tv_service.dart';

class CinemanaApi {
  CinemanaApi();

  // نجرب .cc أولاً، وإذا فشل الطلب نجرب .com تلقائياً.
  static const List<String> _contentBases = <String>[
    // تطبيق Cinemana 3.4.2 الرسمي المرفق يستخدم نطاق .com حرفياً.
    'https://cinemana.shabakaty.com',
    // يبقى .cc كـ fallback فقط للإصدارات/الشبكات التي تحوله إليه.
    'https://cinemana.shabakaty.cc',
  ];

  static const List<String> _recommendationBases = <String>[
    'https://recommend.shabakaty.cc',
    'https://recommend.shabakaty.com',
  ];

  final ApiDiskCache _cache = ApiDiskCache();
  final Map<String, Dio> _dioPool = <String, Dio>{};
  final Map<String, Future<dynamic>> _inFlightGets = <String, Future<dynamic>>{};
  final Map<String, String> _categoryFingerprints = <String, String>{};
  final Map<String, bool> _categoryFilterIgnoredCache = <String, bool>{};
  // أفلام التصنيفات الحقيقية القادمة داخل /categories نفسه.
  final Map<String, List<MediaItem>> _embeddedCategoryItems = <String, List<MediaItem>>{};
  // langNb المرتبط بكل Category كما يعيده تطبيق Cinemana داخل langArray.
  // هذا الحقل مهم جداً لطلب /video/V/2 ولا يجوز إسقاطه.
  final Map<String, String> _categoryLanguageIds = <String, String>{};
  final Map<String, String> _homeCardTitleCache = <String, String>{};

  // نفس Xtream المستخدم في قسم التلفاز. لا توجد بيانات حساب مكررة هنا.
  final XtreamTvService _xtream = XtreamTvService();
  List<Map<String, dynamic>>? _xtreamSeriesCatalogMemory;
  DateTime? _xtreamSeriesCatalogFetchedAt;
  final Map<String, Map<String, dynamic>> _xtreamSeriesInfoMemory = <String, Map<String, dynamic>>{};

  static const String _xtreamSeriesPrefix = 'xtream_series|';
  static const String _xtreamEpisodePrefix = 'xtream_episode|';

  /// Reuse one Dio client per base URL to keep TCP/TLS connections alive and
  /// avoid repeating expensive handshakes on every home-screen request.
  Dio _dioFor(String baseUrl) => _dioPool.putIfAbsent(
        baseUrl,
        () => Dio(
          BaseOptions(
            baseUrl: baseUrl,
            connectTimeout: const Duration(seconds: 7),
            receiveTimeout: AppConfig.requestTimeout,
            sendTimeout: const Duration(seconds: 7),
            headers: const {
              'Accept': 'application/json, text/plain, */*',
              'Accept-Language': 'ar-IQ,ar;q=0.9,en;q=0.4',
              'User-Agent': 'Cinematy/1.0 (Flutter; Android/iOS)',
            },
            // بعض نسخ المصدر ترجع JSON مع Content-Type غير صحيح.
            responseType: ResponseType.plain,
          ),
        ),
      );

  Future<dynamic> _get(
    String path, {
    Map<String, dynamic>? query,
    Duration ttl = AppConfig.apiCacheTtl,
    bool refresh = false,
    bool requireNonEmpty = false,
  }) async {
    // v3 يمنع استعمال أي Cache قديم فارغ تم حفظه من النسخة السابقة.
    final key = 'cinemana-v3|$path?${jsonEncode(query ?? const {})}';

    if (!refresh) {
      final cached = await _cache.get(key, ttl);
      if (cached != null && (!requireNonEmpty || _hasUsefulData(cached))) {
        _debug('CACHE', path, 200, cached);
        return cached;
      }
    }

    // Deduplicate concurrent identical GET requests (e.g. homeFeed + newlyAdded
    // both falling back to videoGroups during startup).
    if (!refresh) {
      final pending = _inFlightGets[key];
      if (pending != null) return pending;
    }

    Future<dynamic> execute() async {
      Object? lastError;
      for (final base in _contentBases) {
        try {
          final response = await _dioFor(base).get<dynamic>(
            path,
            queryParameters: query,
          );
          final data = _decodeResponse(response.data);
          _debug('GET', '$base$path', response.statusCode ?? 0, data);

          if (requireNonEmpty && !_hasUsefulData(data)) {
            lastError = StateError('المصدر أعاد استجابة فارغة من $base$path');
            continue;
          }

          unawaited(_cache.put(key, data));
          return data;
        } on DioException catch (error) {
          lastError = error;
          _debugError('GET', '$base$path', error);
        } catch (error) {
          lastError = error;
          if (kDebugMode) {
            debugPrint('[Cinematy API] GET $base$path -> $error');
          }
        }
      }

      throw StateError(
        'فشل الاتصال بمصدر سينمانا عبر .cc و .com. آخر خطأ: ${_shortError(lastError)}',
      );
    }

    final future = execute();
    _inFlightGets[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightGets[key], future)) {
        _inFlightGets.remove(key);
      }
    }
  }

  Future<dynamic> _postForm(
    String path, {
    Map<String, dynamic>? data,
    String? forceBase,
  }) async {
    Object? lastError;
    final bases = forceBase == null
        ? _contentBases
        : <String>[forceBase, ..._contentBases.where((e) => e != forceBase)];

    for (final base in bases) {
      try {
        final response = await _dioFor(base).post<dynamic>(
          path,
          data: data,
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            headers: const {
              'Accept': 'application/json, text/plain, */*',
            },
          ),
        );
        final decoded = _decodeResponse(response.data);
        _debug('POST-FORM', '$base$path', response.statusCode ?? 0, decoded);
        return decoded;
      } on DioException catch (error) {
        lastError = error;
        _debugError('POST-FORM', '$base$path', error);
      } catch (error) {
        lastError = error;
      }
    }
    throw StateError('فشل POST form على مصدر سينمانا: ${_shortError(lastError)}');
  }

  Future<dynamic> _post(
    String path, {
    Map<String, dynamic>? data,
  }) async {
    Object? lastError;
    for (final base in _contentBases) {
      try {
        final response = await _dioFor(base).post<dynamic>(path, data: data);
        final decoded = _decodeResponse(response.data);
        _debug('POST', '$base$path', response.statusCode ?? 0, decoded);
        return decoded;
      } on DioException catch (error) {
        lastError = error;
        _debugError('POST', '$base$path', error);
      } catch (error) {
        lastError = error;
      }
    }
    throw StateError('فشل POST على مصدر سينمانا: ${_shortError(lastError)}');
  }

  Future<List<MediaItem>> homeHighlights({bool refresh = false}) async {
    final candidates = <MediaItem>[];
    Object? lastError;

    try {
      final raw = await _get(
        CinemanaRoutes.banner(0),
        refresh: refresh,
        requireNonEmpty: true,
      );
      candidates.addAll(_mediaList(raw));
    } catch (error) {
      lastError = error;
      if (kDebugMode) debugPrint('[Cinematy API] homeHighlights banner: $error');
    }

    if (candidates.length < 5) {
      try {
        final sections = await homeSections(refresh: refresh);
        candidates.addAll(sections.expand((e) => e.items));
      } catch (error) {
        lastError = error;
        if (kDebugMode) debugPrint('[Cinematy API] homeHighlights fallback: $error');
      }
    }

    if (candidates.isEmpty && lastError != null) {
      throw StateError('تعذر تحميل واجهة سينمانا: ${_shortError(lastError)}');
    }

    return _unique(candidates).take(8).toList();
  }

  Future<List<MediaItem>> newlyAdded({bool refresh = false}) async {
    final raw = await _get(
      CinemanaRoutes.newlyVideos(0),
      refresh: refresh,
      // هذا المسار يرجع [] حالياً من سينمانا رغم أن الاتصال ناجح.
      // لذلك لا نعتبر القائمة الفارغة خطأ شبكة.
      requireNonEmpty: false,
    );
    final items = _mediaList(raw);
    if (items.isNotEmpty) return items;

    // fallback عملي: اجلب أحدث/مختارات الصفحة من videoGroups إذا newlyVideos فارغ.
    final sections = await homeSections(refresh: refresh);
    return _unique(sections.expand((e) => e.items).toList()).take(30).toList();
  }

  Future<List<MediaSection>> homeSections({bool refresh = false}) async {
    final raw = await _get(
      CinemanaRoutes.videoGroups(AppConfig.language),
      refresh: refresh,
      requireNonEmpty: true,
    );

    final top = JsonUtils.list(raw, candidateKeys: const ['groups', 'videoGroups']);
    final sections = <MediaSection>[];

    for (final item in top) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final nested = JsonUtils.list(
        map,
        candidateKeys: const ['content', 'videos', 'items', 'videoList'],
      );
      final sectionTitle = JsonUtils.string(
        map,
        ['lang_ar_title', 'ar_title', 'title', 'name'],
        fallback: 'مختارات',
      );
      // Extract titles synchronously from the home payload so startup never
      // stalls behind dozens of per-card /allVideoInfo detail requests.
      final media = nested
          .whereType<Map>()
          .map((e) {
            final rawItem = Map<String, dynamic>.from(e);
            final item = MediaItem.fromJson(rawItem);
            return _extractHomeCardTitleFast(item, rawItem, sectionTitle);
          })
          .toList();
      media.removeWhere((e) => e.id.isEmpty);
      if (media.isEmpty) continue;

      sections.add(
        MediaSection(
          id: JsonUtils.string(
            map,
            ['id', 'groupID', 'groupId', 'catNb'],
            fallback: '${sections.length}',
          ),
          title: sectionTitle,
          items: _unique(media),
        ),
      );
    }

    if (sections.isEmpty) {
      final flat = _mediaList(raw);
      if (flat.isNotEmpty) {
        sections.add(MediaSection(id: 'all', title: 'مختارات', items: flat));
      }
    }

    return sections;
  }


  MediaItem _extractHomeCardTitleFast(
    MediaItem item,
    Map<String, dynamic> raw,
    String sectionTitle,
  ) {
    String normalized(String value) => value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), ' ');

    bool isBad(String value) {
      final v = normalized(value);
      final section = normalized(sectionTitle);
      return v.isEmpty || v == 'بدون عنوان' || (section.isNotEmpty && v == section);
    }

    if (!isBad(item.title)) return item;

    final direct = JsonUtils.string(raw, const [
      'videoTitle', 'video_title',
      'videoArTitle', 'video_ar_title',
      'movieTitle', 'movie_title',
      'seriesTitle', 'series_title',
      'custom_ar_title', 'ar_title', 'arTitle',
      'display_name', 'displayName',
      'name', 'title',
      'en_title', 'enTitle', 'videoEnTitle', 'lang_en_title',
    ]).trim();
    if (!isBad(direct)) return item.copyWith(title: direct);

    for (final key in const ['videoInfo', 'video', 'media', 'item']) {
      final nested = raw[key];
      if (nested is! Map) continue;
      final nestedMap = Map<String, dynamic>.from(nested);
      final nestedTitle = JsonUtils.string(nestedMap, const [
        'videoTitle', 'video_title',
        'videoArTitle', 'video_ar_title',
        'movieTitle', 'movie_title',
        'seriesTitle', 'series_title',
        'custom_ar_title', 'ar_title', 'arTitle',
        'display_name', 'displayName',
        'name', 'title',
        'en_title', 'enTitle',
      ]).trim();
      if (!isBad(nestedTitle)) return item.copyWith(title: nestedTitle);
    }

    final cached = _homeCardTitleCache[item.id];
    if (cached != null && !isBad(cached)) {
      return item.copyWith(title: cached);
    }
    return item.title.trim().isNotEmpty && normalized(item.title) != normalized(sectionTitle)
        ? item
        : item.copyWith(title: '');
  }

  Future<MediaItem> _repairHomeCardTitleFromDetails(
    MediaItem item,
    Map<String, dynamic> raw,
    String sectionTitle,
  ) async {
    String normalized(String value) => value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), ' ');

    bool isBad(String value) {
      final v = normalized(value);
      final section = normalized(sectionTitle);
      return v.isEmpty || v == 'بدون عنوان' || (section.isNotEmpty && v == section);
    }

    if (!isBad(item.title)) return item;

    // First try title-like fields that belong to the content object itself.
    final direct = JsonUtils.string(raw, const [
      'videoTitle', 'video_title',
      'videoArTitle', 'video_ar_title',
      'movieTitle', 'movie_title',
      'seriesTitle', 'series_title',
      'custom_ar_title', 'ar_title', 'arTitle',
      'display_name', 'displayName',
      'name', 'title',
      'en_title', 'enTitle', 'videoEnTitle', 'lang_en_title',
    ]).trim();
    if (!isBad(direct)) return item.copyWith(title: direct);

    // Some videoGroups payloads wrap the actual media one level deeper.
    for (final key in const ['videoInfo', 'video', 'media', 'item']) {
      final nested = raw[key];
      if (nested is! Map) continue;
      final nestedMap = Map<String, dynamic>.from(nested);
      final nestedTitle = JsonUtils.string(nestedMap, const [
        'videoTitle', 'video_title',
        'videoArTitle', 'video_ar_title',
        'movieTitle', 'movie_title',
        'seriesTitle', 'series_title',
        'custom_ar_title', 'ar_title', 'arTitle',
        'display_name', 'displayName',
        'name', 'title',
        'en_title', 'enTitle',
      ]).trim();
      if (!isBad(nestedTitle)) return item.copyWith(title: nestedTitle);
    }

    // The authoritative fallback: use the exact title from the content details
    // page (/videoInfo/{id}) rather than the row/group title. Cache it so the
    // home screen does not repeatedly request the same title.
    final cached = _homeCardTitleCache[item.id];
    if (cached != null && !isBad(cached)) {
      return item.copyWith(title: cached);
    }

    try {
      final detail = await details(item.id);
      final actual = detail.media.title.trim();
      if (!isBad(actual)) {
        _homeCardTitleCache[item.id] = actual;
        return item.copyWith(title: actual);
      }

      // Last check against the raw details payload exposed by MediaItem.
      final rawActual = JsonUtils.string(detail.media.raw, const [
        'videoTitle', 'video_title',
        'videoArTitle', 'video_ar_title',
        'movieTitle', 'movie_title',
        'seriesTitle', 'series_title',
        'custom_ar_title', 'ar_title', 'arTitle',
        'display_name', 'displayName',
        'name', 'title',
        'en_title', 'enTitle',
      ]).trim();
      if (!isBad(rawActual)) {
        _homeCardTitleCache[item.id] = rawActual;
        return item.copyWith(title: rawActual);
      }
    } catch (_) {
      // Keep the card available; a later refresh can resolve the title.
    }

    // Never show the section name as a movie/series title. Keep the original
    // non-section title if there is one; otherwise leave a neutral empty title.
    if (item.title.trim().isNotEmpty && normalized(item.title) != normalized(sectionTitle)) {
      return item;
    }
    return item.copyWith(title: '');
  }

  Future<List<MediaItem>> videoGroups({bool refresh = false}) async {
    final sections = await homeSections(refresh: refresh);
    return _unique(sections.expand((e) => e.items).toList());
  }

  /// تصنيفات صفحة «اكتشف» من نفس endpoint الذي يستخدمه Cinemana الأصلي.
  ///
  /// ملاحظة مهمة من الـ IPA: Category.videoInfo ليس شرطاً أن يكون Map، كما أن
  /// categoryNb قد لا يكون في جذر Category بل داخل langArray. الإصدار السابق
  /// اشترط شكل JSON واحداً فقط، ولذلك أسقط كل التصنيفات عند بعض استجابات الخادم.
  Future<List<MediaCategory>> categories({bool refresh = false}) async {
    try {
      final raw = await _get(
        CinemanaRoutes.categories,
        refresh: refresh,
        ttl: const Duration(minutes: 30),
        requireNonEmpty: true,
      );

      final found = <MediaCategory>[];
      final seen = <String>{};
      _embeddedCategoryItems.clear();
      _categoryLanguageIds.clear();

      List<Map<String, dynamic>> languageEntries(dynamic value) {
        final out = <Map<String, dynamic>>[];
        void walkLang(dynamic node) {
          if (node is List) {
            for (final e in node) walkLang(e);
            return;
          }
          if (node is! Map) return;
          final map = Map<String, dynamic>.from(node);
          final hasCat = JsonUtils.string(map, const [
            'catNb', 'categoryNb', 'category_id', 'nb'
          ]).trim().isNotEmpty;
          final hasLang = JsonUtils.string(map, const [
            'langNb', 'languageNb', 'langArTitle', 'langEnTitle'
          ]).trim().isNotEmpty;
          if (hasCat || hasLang) out.add(map);
          for (final v in map.values) {
            if (v is List || v is Map) walkLang(v);
          }
        }
        walkLang(value);
        return out;
      }

      String firstImage(dynamic node) {
        String result = '';
        void walkImage(dynamic value) {
          if (result.isNotEmpty || value == null) return;
          if (value is String) {
            final v = value.trim();
            if (v.startsWith('http://') || v.startsWith('https://')) {
              result = normalizeMediaUrl(v);
            }
            return;
          }
          if (value is List) {
            for (final e in value) {
              walkImage(e);
              if (result.isNotEmpty) return;
            }
            return;
          }
          if (value is! Map) return;
          final map = Map<String, dynamic>.from(value);
          for (final key in const [
            'imgMediumThumbObjUrl',
            'imgThumbObjUrl',
            'imgObjUrl',
            'imgMediumThumb',
            'imgThumb',
            'poster',
            'image',
            'cover',
          ]) {
            final candidate = (map[key] ?? '').toString().trim();
            if (candidate.isNotEmpty) {
              result = normalizeMediaUrl(candidate);
              if (result.isNotEmpty) return;
            }
          }
          for (final v in map.values) {
            if (v is List || v is Map || v is String) {
              walkImage(v);
              if (result.isNotEmpty) return;
            }
          }
        }
        walkImage(node);
        return result;
      }

      void addCategory(Map<String, dynamic> map) {
        final title = JsonUtils.string(map, const [
          'arTitle', 'ar_title', 'lang_ar_title', 'custom_ar_title',
          'title', 'enTitle', 'en_title', 'lang_en_title', 'name',
        ]).trim();
        if (title.isEmpty || _looksLikeLanguageCategory(title)) return;

        // نفس خصائص Category الموجودة كسلاسل داخل تطبيق Cinemana.
        final looksLikeCategory = map.containsKey('langArray') ||
            map.containsKey('videoInfo') ||
            map.containsKey('categoryDescription') ||
            map.containsKey('porder');
        if (!looksLikeCategory) return;

        final langs = languageEntries(map['langArray']);
        Map<String, dynamic>? selected;
        if (langs.isNotEmpty) {
          // نفضل السجل العربي إن وجد، وإلا أول سجل فعلي.
          for (final lang in langs) {
            final label = JsonUtils.string(lang, const [
              'langArTitle', 'langEnTitle', 'lang_ar_title', 'lang_en_title'
            ]).toLowerCase();
            if (label.contains('عرب') || label.contains('arab')) {
              selected = lang;
              break;
            }
          }
          selected ??= langs.first;
        }

        var id = JsonUtils.string(map, const [
          'categoryNb', 'catNb', 'nb', 'categoryID', 'categoryId', 'category_id'
        ]).trim();
        if (id.isEmpty && selected != null) {
          id = JsonUtils.string(selected, const [
            'catNb', 'categoryNb', 'category_id', 'nb'
          ]).trim();
        }
        // لا نسقط التصنيف لمجرد اختلاف شكل الاستجابة؛ هذا fallback للعرض فقط.
        if (id.isEmpty) id = 'title:${_normalizeSearch(title)}';

        final key = _normalizeSearch(title);
        if (key.isEmpty || !seen.add(key)) return;

        final langNb = selected == null
            ? ''
            : JsonUtils.string(selected, const ['langNb', 'languageNb']).trim();
        if (langNb.isNotEmpty) _categoryLanguageIds[id] = langNb;

        var count = JsonUtils.integer(map, const ['count', 'itemsCount']);
        if (count <= 0 && selected != null) {
          count = JsonUtils.integer(selected, const ['langFreq', 'count', 'itemsCount']);
        }

        final embedded = <MediaItem>[];
        final vi = map['videoInfo'];
        if (vi != null) embedded.addAll(_mediaList(vi));
        final ready = _unique(embedded)
            .where((e) => e.id.isNotEmpty)
            .toList(growable: false);
        if (ready.isNotEmpty) _embeddedCategoryItems[id] = ready;

        found.add(MediaCategory(
          id: id,
          title: title,
          count: count > ready.length ? count : ready.length,
          coverUrl: firstImage(vi),
          languageId: langNb,
          order: JsonUtils.integer(map, const ['porder', 'order']),
        ));
      }

      void walk(dynamic node) {
        if (node is List) {
          for (final e in node) walk(e);
          return;
        }
        if (node is! Map) return;
        final map = Map<String, dynamic>.from(node);
        addCategory(map);
        // langArray لا يتم تحويله إلى تصنيفات لأن addCategory يتطلب خصائص Category.
        for (final v in map.values) {
          if (v is List || v is Map) walk(v);
        }
      }

      walk(raw);

      // في بعض إصدارات الخادم تكون /category قائمة Genres أبسط. نستخدمها فقط
      // إذا /categories نفسها لم تنتج أي بطاقة، بدون إضافة أي تصنيف يدوي.
      if (found.isEmpty) {
        final fallbackRaw = await _get(
          CinemanaRoutes.category,
          refresh: refresh,
          ttl: const Duration(minutes: 30),
          requireNonEmpty: true,
        );
        for (final map in _flattenMaps(fallbackRaw)) {
          final title = JsonUtils.string(map, const [
            'arTitle', 'ar_title', 'lang_ar_title', 'title',
            'enTitle', 'en_title', 'name'
          ]).trim();
          if (title.isEmpty || _looksLikeLanguageCategory(title)) continue;
          final id = JsonUtils.string(map, const [
            'nb', 'categoryNb', 'catNb', 'categoryID', 'categoryId', 'category_id', 'id'
          ]).trim();
          if (id.isEmpty) continue;
          final key = _normalizeSearch(title);
          if (key.isEmpty || !seen.add(key)) continue;
          found.add(MediaCategory(id: id, title: title));
        }
      }

      // المطلوب: التصنيفات التي لديها محتوى/غلاف أولاً، ثم ترتيب Cinemana.
      found.sort((a, b) {
        final aReady = (a.count > 0 || a.coverUrl.isNotEmpty) ? 1 : 0;
        final bReady = (b.count > 0 || b.coverUrl.isNotEmpty) ? 1 : 0;
        final byReady = bReady.compareTo(aReady);
        if (byReady != 0) return byReady;
        final byCount = b.count.compareTo(a.count);
        if (byCount != 0) return byCount;
        final ao = a.order <= 0 ? 1 << 20 : a.order;
        final bo = b.order <= 0 ? 1 << 20 : b.order;
        return ao.compareTo(bo);
      });

      if (found.isNotEmpty) unawaited(_warmCategoryFirstPages(found));
      return found;
    } catch (error) {
      if (kDebugMode) {
        debugPrint('[Cinematy API] Cinemana categories -> $error');
      }
      return const <MediaCategory>[];
    }
  }

  bool _looksLikeLanguageCategory(String value) {
    final v = _normalizeSearch(value);
    const blocked = <String>{
      'arabic', 'english', 'العربية', 'العربي', 'انجليزي', 'الانجليزية',
      'english language', 'arabic language', 'languages', 'language', 'اللغات', 'لغة',
    };
    return blocked.contains(v);
  }

  /// أول صفحة يتم تخزينها في الذاكرة حتى الدخول إلى التصنيف يكون فورياً.
  List<MediaItem> categoryCachedVideos(String categoryId) {
    final items = _embeddedCategoryItems[categoryId.trim()];
    if (items == null || items.isEmpty) return const <MediaItem>[];
    return List<MediaItem>.unmodifiable(items);
  }

  Future<void> _warmCategoryFirstPages(List<MediaCategory> categories) async {
    // أول التصنيفات هي الأكثر ظهوراً للمستخدم؛ نسخن 8 بالتوازي فوراً.
    final first = categories.take(8).toList(growable: false);
    await Future.wait(first.map((category) async {
      try {
        await categoryVideos(category.id, page: 1);
      } catch (_) {}
    }));

    // البقية تسخن بالتتابع حتى لا نغرق خادم Cinemana بعشرات الطلبات دفعة واحدة.
    for (final category in categories.skip(8)) {
      if (_embeddedCategoryItems.containsKey(category.id)) continue;
      try {
        await categoryVideos(category.id, page: 1);
      } catch (_) {}
    }
  }

  Future<List<MediaItem>> groupVideos(
    String groupId, {
    int page = 1,
    String query = '',
  }) async {
    final raw = await _get(
      CinemanaRoutes.groupPage(groupId),
      query: {
        'pageNumber': page,
        'page': page,
        if (query.isNotEmpty) 'query': query,
      },
      ttl: const Duration(minutes: 5),
    );
    return _mediaList(raw);
  }

  /// بحث Cinemana المطابق لطريقة البحث الفعلية في تطبيق Cinemana:
  /// GET /api/android/AdvancedSearch?videoTitle=...&type=movie|series
  ///
  /// إذا لم يحدد المستدعي النوع، نبحث movie و series بالتوازي حتى تبقى
  /// الاستجابة سريعة وتظهر المكتبة كاملة كما في التطبيق الأصلي.
  Future<List<MediaItem>> search(
    String query, {
    int page = 1,
    String category = '',
    String type = '',
    int? fromYear,
    int? toYear,
    String star = '',
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const <MediaItem>[];

    final normalizedType = type.trim().toLowerCase();
    final requestedTypes = normalizedType == 'movie' || normalizedType == 'series'
        ? <String>[normalizedType]
        : const <String>['movie', 'series'];

    final batches = await Future.wait<List<MediaItem>>(
      requestedTypes.map((mediaType) async {
        try {
          final raw = await _advancedSearchExactFast(
            title: q,
            type: mediaType,
            page: page,
            star: star,
            category: category,
            fromYear: fromYear,
            toYear: toYear,
          );
          return _mediaList(raw);
        } catch (error) {
          if (kDebugMode) {
            debugPrint('[Cinematy API] exact search $mediaType: ${_shortError(error)}');
          }
          return <MediaItem>[];
        }
      }),
    );

    final cinemanaResults = _rankSearch(_unique(batches.expand((e) => e).toList()), q);

    // «حب ع ورق» مطلوب من نفس Xtream الخاص بـ Cinema Max / قسم التلفاز.
    // لا نضيفه إلى الرئيسية؛ نستعلم من Xtream فقط عندما يكون نص البحث مناسباً.
    if (_looksLikeHobAlaWaraq(q)) {
      try {
        final xtreamMatches = await _searchXtreamHobAlaWaraq();
        if (xtreamMatches.isNotEmpty) {
          return <MediaItem>[
            ...xtreamMatches,
            ...cinemanaResults.where((e) => !_looksLikeHobAlaWaraq(e.title)),
          ];
        }
      } catch (error) {
        if (kDebugMode) {
          debugPrint('[Cinematy API] Xtream series search unavailable: ${_shortError(error)}');
        }
      }
    }

    return cinemanaResults;
  }

  /// نفس طلب تطبيق Cinemana حرفياً تقريباً، لكن ندعم .com و .cc معاً.
  /// النطاقان ينطلقان بالتوازي ونأخذ أول استجابة تحتوي بيانات فعلية.
  Future<dynamic> _advancedSearchExactFast({
    required String title,
    required String type,
    int page = 1,
    String star = '',
    String category = '',
    int? fromYear,
    int? toYear,
  }) async {
    final params = <String, dynamic>{
      'videoTitle': title,
      'type': type,
      if (star.trim().isNotEmpty) 'star': star.trim(),
      if (category.trim().isNotEmpty) 'category': category.trim(),
      if (fromYear != null) 'fromYear': fromYear,
      if (toYear != null) 'toYear': toYear,
      if (page > 1) 'page': page,
    };

    final cacheKey = 'cinemana-exact-search-v7|${jsonEncode(params)}';
    final cached = await _cache.get(cacheKey, const Duration(minutes: 3));
    if (cached != null && _hasUsefulData(cached)) return cached;

    final completer = Completer<dynamic>();
    var finished = 0;
    dynamic firstEmpty;
    Object? lastError;

    Future<void> launch(String base) async {
      try {
        final response = await _dioFor(base).get<dynamic>(
          CinemanaRoutes.advancedSearch,
          queryParameters: params,
          options: Options(
            headers: const {'Accept': 'application/json, text/plain, */*'},
          ),
        );
        final decoded = _decodeResponse(response.data);
        _debug('SEARCH', '$base${CinemanaRoutes.advancedSearch}',
            response.statusCode ?? 0, decoded);

        if (_hasUsefulData(decoded)) {
          if (!completer.isCompleted) completer.complete(decoded);
          return;
        }
        firstEmpty ??= decoded;
      } catch (error) {
        lastError = error;
        if (kDebugMode) {
          debugPrint('[Cinematy API] SEARCH $base -> ${_shortError(error)}');
        }
      } finally {
        finished++;
        if (finished == _contentBases.length && !completer.isCompleted) {
          if (firstEmpty != null) {
            completer.complete(firstEmpty);
          } else {
            completer.completeError(
              StateError('فشل بحث سينمانا: ${_shortError(lastError)}'),
            );
          }
        }
      }
    }

    for (final base in _contentBases) {
      launch(base);
    }

    final result = await completer.future;
    if (_hasUsefulData(result)) {
      await _cache.put(cacheKey, result);
    }
    return result;
  }

  Future<List<MediaItem>> searchAll(String query, {int page = 1}) async {
    final q = query.trim();
    if (q.isEmpty) return const <MediaItem>[];

    // المسار الأساسي: نفس AdvancedSearch في تطبيق Cinemana، movie + series
    // بالتوازي. لا نفحص مجموعات أو صفحات عديدة، لذلك البحث سريع.
    final direct = await search(q, page: page);
    if (direct.isNotEmpty) return direct;

    // Alias صغير فقط للأعمال التي لها اسم تجاري مختلف تماماً.
    final aliases = _exactSearchAliases(q);
    if (aliases.isEmpty) return const <MediaItem>[];

    final batches = await Future.wait<List<MediaItem>>(
      aliases.map((alias) => search(alias, page: page)),
    );
    return _rankSearch(_unique(batches.expand((e) => e).toList()), q);
  }

  List<String> _exactSearchAliases(String query) {
    final normalized = _normalizeSearch(query);
    const aliases = <String, List<String>>{
      'la casa de papel': <String>['Money Heist'],
      'money heist': <String>['La Casa de Papel'],
    };
    return aliases[normalized] ?? const <String>[];
  }

  /// محتوى التصنيف بنفس endpoint الموجود حرفياً في Cinemana 3.4.2:
  /// /api/android/video/V/2
  ///
  /// CategoryMoviesRequest في الـ IPA يحمل الحقول:
  /// categoryNb, videoKind, langNb, itemsPerPage, pageNumber,
  /// level, sortParam, currentPage.
  Future<List<MediaItem>> categoryVideos(
    String categoryId, {
    String categoryTitle = '',
    int page = 1,
  }) async {
    final id = categoryId.trim();
    if (id.isEmpty) return const <MediaItem>[];

    if (page == 1) {
      final cached = _embeddedCategoryItems[id];
      if (cached != null && cached.isNotEmpty) return cached;
    }

    final cacheKey = 'cinemana-category-v2-exact|$id|$page';
    final diskCached = await _cache.get(cacheKey, const Duration(minutes: 20));
    if (diskCached != null) {
      final cachedItems = _unique(_mediaList(diskCached));
      if (cachedItems.isNotEmpty) {
        if (page == 1) _embeddedCategoryItems[id] = cachedItems;
        return cachedItems;
      }
    }

    // kind=1 و kind=2 هما Movies / Series في بيانات Cinemana. نطلقهما
    // بالتوازي ونمزجهما حتى لا يضيع أي نوع من التصنيف.
    final langNb = _categoryLanguageIds[id] ?? '';

    // في Binary تطبيق Cinemana، RawValue الخاص بـ CategoryMovieType يظهر
    // كـ Movies / Series. لذلك نجرب القيم النصية أولاً مع langNb الحقيقي.
    final batches = await Future.wait<List<MediaItem>>([
      _categoryMoviesExact(id, videoKind: 'Movies', langNb: langNb, page: page),
      _categoryMoviesExact(id, videoKind: 'Series', langNb: langNb, page: page),
    ]);
    var result = _unique(batches.expand((e) => e).toList());

    // fallback فقط للخوادم التي تتوقع enum رقمي.
    if (result.isEmpty) {
      final numericBatches = await Future.wait<List<MediaItem>>([
        _categoryMoviesExact(id, videoKind: '1', langNb: langNb, page: page),
        _categoryMoviesExact(id, videoKind: '2', langNb: langNb, page: page),
      ]);
      result = _unique(numericBatches.expand((e) => e).toList());
    }

    if (result.isNotEmpty) {
      await _cache.put(cacheKey, result.map((e) => e.toJson()).toList());
      if (page == 1) _embeddedCategoryItems[id] = result;
    }
    return result;
  }

  Future<List<MediaItem>> _categoryMoviesExact(
    String categoryNb, {
    required String videoKind,
    required String langNb,
    required int page,
  }) async {
    const path = '/api/android/video/V/2';
    final params = <String, dynamic>{
      'categoryNb': categoryNb,
      'videoKind': videoKind,
      'itemsPerPage': 60,
      'pageNumber': page,
      'currentPage': page,
      'level': 0,
      'sortParam': '',
      if (langNb.isNotEmpty) 'langNb': langNb,
    };

    // نستخدم .com و .cc بالتوازي كما طلب المستخدم. كذلك نجرب GET و
    // form-urlencoded بالتوازي لأن نسخ Shabakaty المختلفة قبلت الطريقتين،
    // ونأخذ أول نتيجة مفيدة ثم نلغي انتظار البقية منطقياً.
    final completer = Completer<List<MediaItem>>();
    var finished = 0;
    final total = _contentBases.length * 2;
    Object? lastError;

    Future<void> finishOne(List<MediaItem> items) async {
      if (items.isNotEmpty && !completer.isCompleted) {
        completer.complete(items);
      }
      finished++;
      if (finished >= total && !completer.isCompleted) {
        if (lastError != null && kDebugMode) {
          debugPrint('[Cinematy API] category exact empty: ${_shortError(lastError)}');
        }
        completer.complete(const <MediaItem>[]);
      }
    }

    for (final base in _contentBases) {
      () async {
        try {
          final response = await _dioFor(base).get<dynamic>(path, queryParameters: params);
          final raw = _decodeResponse(response.data);
          _debug('CATEGORY-GET', '$base$path', response.statusCode ?? 0, raw);
          await finishOne(_unique(_mediaList(raw)));
        } catch (e) {
          lastError = e;
          await finishOne(const <MediaItem>[]);
        }
      }();

      () async {
        try {
          final response = await _dioFor(base).post<dynamic>(
            path,
            data: params,
            options: Options(contentType: Headers.formUrlEncodedContentType),
          );
          final raw = _decodeResponse(response.data);
          _debug('CATEGORY-FORM', '$base$path', response.statusCode ?? 0, raw);
          await finishOne(_unique(_mediaList(raw)));
        } catch (e) {
          lastError = e;
          await finishOne(const <MediaItem>[]);
        }
      }();
    }

    return completer.future;
  }

  Future<bool> _categoryFilterWasIgnored({
    required List<MediaItem> items,
    required String field,
    required String type,
    required int page,
  }) async {
    if (items.length < 4) return false;
    final supportKey = '$field|$type';
    final cached = _categoryFilterIgnoredCache[supportKey];
    if (cached != null) return cached;

    try {
      final raw = await _get(
        CinemanaRoutes.advancedSearch,
        query: <String, dynamic>{
          field: '__cinematy_category_that_does_not_exist__',
          'type': type,
          'page': page,
          'currentPage': page,
          'moviesDataRequest': type == 'movie',
          'seriesDataRequest': type == 'series',
        },
        ttl: const Duration(minutes: 30),
      );
      final control = _unique(_mediaList(raw));
      final ignored = control.length >= 4 &&
          _mediaFingerprint(items) == _mediaFingerprint(control);
      _categoryFilterIgnoredCache[supportKey] = ignored;
      return ignored;
    } catch (_) {
      // لا نحفظ نتيجة الخطأ حتى يمكن إعادة التحقق في الطلب اللاحق.
      return false;
    }
  }

  String _mediaFingerprint(List<MediaItem> items) {
    final ids = items.take(12).map((e) => e.id).where((e) => e.isNotEmpty).toList()
      ..sort();
    return ids.join('|');
  }

  List<String> _searchVariants(String query) {
    final q = query.trim();
    if (q.isEmpty) return const <String>[''];
    final values = <String>{q};
    final normalizedSpaces = q.replaceAll(RegExp(r'\s+'), ' ').trim();
    values.add(normalizedSpaces);

    if (RegExp(r'^[A-Za-z0-9 ._\-]+$').hasMatch(q)) {
      final compact = q.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
      if (compact.length >= 4 && compact.toLowerCase() != q.toLowerCase()) {
        values.add(compact);
      }

      // لا نقطع العناوين القصيرة مثل From؛ ذلك كان يولد نتائج بعيدة جداً.
      // نستخدم typo-tolerant variants فقط للعناوين الأطول.
      if (q.length >= 7) {
        values.add(q.substring(0, q.length - 1));
      }
    }
    return values.take(4).toList();
  }

  List<MediaItem> _rankSearch(List<MediaItem> items, String query) {
    final q = query.trim();
    if (q.isEmpty) return items;
    final scored = items
        .map((item) => (item: item, score: _searchScore(item, q)))
        .where((entry) => entry.score >= 150)
        .toList()
      ..sort((a, b) => b.score.compareTo(a.score));
    return scored.map((e) => e.item).toList();
  }

  Set<String> _searchCandidateTitles(MediaItem item) {
    final candidates = <String>{
      _normalizeSearch(item.title),
      for (final key in const <String>[
        'en_title',
        'ar_title',
        'lang_ar_title',
        'custom_ar_title',
        'other_title',
        'otherTitle',
        'original_title',
        'originalTitle',
        'display_name',
        'name',
        'title',
      ])
        _normalizeSearch((item.raw[key] ?? '').toString()),
    }..removeWhere((value) => value.isEmpty);
    return candidates;
  }

  int _searchScore(MediaItem item, String query) {
    final q = _normalizeSearch(query);
    if (q.isEmpty) return 1;
    final candidates = _searchCandidateTitles(item);

    var best = 0;
    for (final title in candidates) {
      if (title == q) best = best < 1000 ? 1000 : best;
      if (title.startsWith(q) || q.startsWith(title)) {
        best = best < 820 ? 820 : best;
      }
      if (title.contains(q) || q.contains(title)) {
        best = best < 680 ? 680 : best;
      }

      final qTokens = q.split(' ').where((e) => e.isNotEmpty).toSet();
      final tTokens = title.split(' ').where((e) => e.isNotEmpty).toSet();
      if (qTokens.isNotEmpty && tTokens.isNotEmpty) {
        final overlap = qTokens.intersection(tTokens).length / qTokens.length;
        final tokenScore = (overlap * 560).round();
        if (tokenScore > best) best = tokenScore;
      }

      final maxLen = q.length > title.length ? q.length : title.length;
      if (maxLen > 0 && maxLen <= 42) {
        final distance = _levenshtein(q, title);
        final similarity = 1 - (distance / maxLen);
        final fuzzy = (similarity * 520).round();
        if (fuzzy > best) best = fuzzy;
      }
    }
    return best;
  }

  String _normalizeSearch(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[أإآ]'), 'ا')
      .replaceAll('ى', 'ي')
      .replaceAll('ة', 'ه')
      .replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  int _levenshtein(String a, String b) {
    if (a == b) return 0;
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;
    var previous = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 0; i < a.length; i++) {
      final current = List<int>.filled(b.length + 1, 0);
      current[0] = i + 1;
      for (var j = 0; j < b.length; j++) {
        final cost = a.codeUnitAt(i) == b.codeUnitAt(j) ? 0 : 1;
        final insert = current[j] + 1;
        final delete = previous[j + 1] + 1;
        final replace = previous[j] + cost;
        current[j + 1] = [insert, delete, replace].reduce(
          (x, y) => x < y ? x : y,
        );
      }
      previous = current;
    }
    return previous.last;
  }

  bool _itemMatchesCategory(
    MediaItem item,
    String categoryId,
    String categoryTitle,
  ) {
    final id = categoryId.trim().toLowerCase();
    final title = _normalizeSearch(categoryTitle);
    final rawValues = <String>[];
    for (final key in const <String>[
      'catNb',
      'categoryNb',
      'categoryID',
      'categoryId',
      'category',
      'categories',
      'genre',
      'genres',
    ]) {
      final value = item.raw[key];
      if (value != null) rawValues.add(value.toString());
    }
    if (rawValues.isEmpty) return false;
    final joined = rawValues.join(' ').toLowerCase();
    if (id.isNotEmpty && joined.contains(id)) return true;
    if (title.isNotEmpty && _normalizeSearch(joined).contains(title)) return true;
    return false;
  }

  bool _looksLikeDuplicatedCategoryResult(
    String key,
    List<MediaItem> items,
  ) {
    if (items.length < 4) return false;
    final fingerprint = _mediaFingerprint(items);
    for (final entry in _categoryFingerprints.entries) {
      if (entry.key != key && entry.value == fingerprint) return true;
    }
    _categoryFingerprints[key] = fingerprint;
    return false;
  }

  final Map<String, double> _imdbRatingMemoryCache = <String, double>{};

  /// Returns the IMDb value used by the native Cinemana UI for this exact
  /// video. Cinemana's allVideoInfo payload exposes the IMDb score in the
  /// `stars` field. We inspect only the exact video object (or the primary
  /// videoInfo object) so nested items can never leak a score into this title.

  Future<List<int>> availableSearchYears({bool refresh = false}) async {
    try {
      final raw = await _get(
        CinemanaRoutes.availableYears,
        refresh: refresh,
        ttl: const Duration(hours: 12),
        requireNonEmpty: false,
      );
      final years = <int>{};
      void walk(dynamic node) {
        if (node == null) return;
        if (node is num) {
          final y = node.toInt();
          if (y >= 1900 && y <= DateTime.now().year + 1) years.add(y);
          return;
        }
        if (node is String) {
          for (final m in RegExp(r'\b(19|20)\d{2}\b').allMatches(node)) {
            years.add(int.parse(m.group(0)!));
          }
          return;
        }
        if (node is List) {
          for (final e in node) walk(e);
          return;
        }
        if (node is Map) {
          for (final v in node.values) walk(v);
        }
      }
      walk(raw);
      final result = years.toList()..sort((a, b) => b.compareTo(a));
      return result;
    } catch (_) {
      final now = DateTime.now().year;
      return [for (var y = now; y >= 1970; y--) y];
    }
  }

  Future<List<MediaSection>> collections({bool refresh = false}) async {
    final raw = await _get(
      CinemanaRoutes.collections,
      refresh: refresh,
      ttl: const Duration(minutes: 30),
      requireNonEmpty: false,
    );
    final result = <MediaSection>[];
    final seen = <String>{};
    for (final map in _flattenMaps(raw)) {
      final id = JsonUtils.string(map, const [
        'collectionID', 'collectionId', 'collection_id', 'id', 'nb'
      ]).trim();
      final title = JsonUtils.string(map, const [
        'arTitle', 'ar_title', 'lang_ar_title', 'title', 'name', 'enTitle'
      ]).trim();
      if (id.isEmpty || title.isEmpty || !seen.add(id)) continue;
      final items = _mediaList(map['videos'] ?? map['items'] ?? map['videoInfo']);
      result.add(MediaSection(id: id, title: title, items: _unique(items)));
    }
    return result;
  }

  Future<List<MediaItem>> collectionVideos(String collectionId) async {
    final id = collectionId.trim();
    if (id.isEmpty) return const <MediaItem>[];
    final collected = <MediaItem>[];
    for (final path in <String>[
      CinemanaRoutes.collectionVideos(id),
      CinemanaRoutes.collection(id),
    ]) {
      try {
        final raw = await _get(
          path,
          ttl: const Duration(minutes: 15),
          requireNonEmpty: false,
        );
        collected.addAll(_mediaList(raw));
        if (collected.isNotEmpty) break;
      } catch (_) {}
    }
    return _unique(collected);
  }

  Future<double> imdbRating(String id, {bool refresh = false}) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return 0;
    if (!refresh && _imdbRatingMemoryCache.containsKey(cleanId)) {
      return _imdbRatingMemoryCache[cleanId]!;
    }

    final raw = await _get(
      CinemanaRoutes.videoInfo(cleanId),
      ttl: AppConfig.detailsCacheTtl,
      refresh: refresh,
      requireNonEmpty: true,
    );

    double directRating(Map<String, dynamic> map) {
      for (final key in const ['stars']) {
        final value = map[key];
        final parsed = value is num
            ? value.toDouble()
            : double.tryParse(value?.toString().trim() ?? '');
        if (parsed != null && parsed > 0 && parsed <= 10) return parsed;
      }
      return 0;
    }

    String mapId(Map<String, dynamic> map) => JsonUtils.string(
          map,
          const ['nb', 'videoId', 'videoID', 'id', 'item_id', '_id'],
        ).trim();

    // 1) Prefer an exact object with the requested video id.
    for (final map in _flattenMaps(raw)) {
      if (mapId(map) != cleanId) continue;
      final value = directRating(map);
      if (value > 0) {
        _imdbRatingMemoryCache[cleanId] = value;
        return value;
      }
    }

    // 2) Cinemana often places the primary object under videoInfo without
    // repeating the id. Check that primary object only, never arbitrary maps.
    final primary = _firstMap(raw, keys: const ['videoInfo', 'video', 'data']);
    final primaryId = mapId(primary);
    if (primaryId.isEmpty || primaryId == cleanId) {
      final value = directRating(primary);
      if (value > 0) {
        _imdbRatingMemoryCache[cleanId] = value;
        return value;
      }
    }

    _imdbRatingMemoryCache[cleanId] = 0;
    return 0;
  }

  Future<ContentDetails> details(String id, {bool refresh = false}) async {
    if (_isXtreamSeriesId(id)) {
      final seriesId = _stripXtreamSeriesId(id);
      final raw = await _xtreamSeriesInfo(seriesId, refresh: refresh);
      return ContentDetails.fromJson(_xtreamDetailsMap(seriesId, raw));
    }

    final raw = await _get(
      CinemanaRoutes.videoInfo(id),
      ttl: AppConfig.detailsCacheTtl,
      refresh: refresh,
      requireNonEmpty: true,
    );
    final map = _firstMap(raw, keys: const ['videoInfo', 'data', 'video']);
    return ContentDetails.fromJson(map);
  }

  Future<List<SeasonGroup>> seasons(String id) async {
    if (_isXtreamSeriesId(id)) {
      return _xtreamSeasons(_stripXtreamSeriesId(id));
    }

    final raw = await _get(
      CinemanaRoutes.seasons(id),
      ttl: const Duration(minutes: 12),
      refresh: true,
    );
    // الاستجابة الأصلية عبارة عن List من الحلقات وتحمل nb كمعرّف الحلقة.
    final maps = _flattenMaps(raw).where((map) {
      final hasEpisode = map.containsKey('episodeNummer') || map.containsKey('episodeNumber') || map.containsKey('episode');
      final hasId = map.containsKey('nb') || map.containsKey('videoId') || map.containsKey('videoID') || map.containsKey('id');
      return hasEpisode && hasId;
    });
    final episodes = maps.map(Episode.fromJson).where((e) => e.id.isNotEmpty).toList();
    final grouped = <int, List<Episode>>{};
    for (final episode in episodes) {
      (grouped[episode.seasonNumber <= 0 ? 1 : episode.seasonNumber] ??= []).add(episode);
    }
    final keys = grouped.keys.toList()..sort();
    return keys.map((key) {
      final values = grouped[key]!
        ..sort((a, b) => a.episodeNumber.compareTo(b.episodeNumber));
      return SeasonGroup(key, values);
    }).toList();
  }

  Future<List<SeasonGroup>> seasonsFor(MediaItem media, {Map<String, dynamic> detailsRaw = const {}}) async {
    final rawSeriesId = (detailsRaw['_xtreamSeriesId'] ?? media.raw['_xtreamSeriesId'])?.toString().trim() ?? '';
    if (rawSeriesId.isNotEmpty) {
      return _xtreamSeasons(rawSeriesId);
    }
    if (_isXtreamSeriesId(media.id)) {
      return _xtreamSeasons(_stripXtreamSeriesId(media.id));
    }

    final ids = <String>{
      media.id,
      for (final key in const ['rootSeries', 'rootSeriesNb', 'seriesNb', 'parentNb', 'parentId', 'seriesID'])
        if ((detailsRaw[key] ?? media.raw[key])?.toString().trim().isNotEmpty == true)
          (detailsRaw[key] ?? media.raw[key]).toString().trim(),
    }..removeWhere((e) => e.isEmpty || e == '0');

    Object? lastError;
    for (final id in ids) {
      try {
        final result = await seasons(id);
        if (result.isNotEmpty) return result;
      } catch (e) {
        lastError = e;
      }
    }
    if (kDebugMode && lastError != null) debugPrint('[Cinematy API] seasonsFor: $lastError');
    return const [];
  }

  Future<List<VideoSource>> videoSources(String id) async {
    final xtreamEpisode = _parseXtreamEpisodeId(id);
    if (xtreamEpisode != null) {
      final episodeId = xtreamEpisode.$1;
      final extension = xtreamEpisode.$2;
      return <VideoSource>[
        VideoSource(
          url: _xtream.seriesEpisodeUrl(episodeId: episodeId, extension: extension),
          quality: 'المصدر الأصلي',
          container: extension,
        ),
      ];
    }

    final raw = await _get(
      CinemanaRoutes.transcodes(id),
      ttl: const Duration(minutes: 10),
    );
    final maps = _flattenMaps(raw).where(
      (map) =>
          map.containsKey('videoUrl') ||
          map.containsKey('transcoddedFileName') ||
          map.containsKey('resolution') ||
          map.containsKey('quality'),
    );
    final result = maps
        .map(VideoSource.fromJson)
        .where((e) => e.url.isNotEmpty)
        .toList();
    final seen = <String>{};
    return result.where((e) => seen.add(e.url)).toList();
  }

  Future<List<SubtitleSource>> subtitlesFor(MediaItem media) async {
    final rawTracks = media.raw['_xtreamSubtitles'];
    if (rawTracks is List) {
      final result = <SubtitleSource>[];
      final seen = <String>{};
      for (final row in rawTracks) {
        if (row is! Map) continue;
        final map = Map<String, dynamic>.from(row);
        final url = (map['url'] ?? '').toString().trim();
        if (url.isEmpty || !seen.add(url)) continue;
        result.add(
          SubtitleSource(
            url: url,
            language: (map['language'] ?? 'غير محدد').toString(),
            label: (map['label'] ?? map['language'] ?? 'ترجمة').toString(),
          ),
        );
      }
      if (result.isNotEmpty) return result;
    }
    return subtitles(media.id);
  }

  Future<List<SubtitleSource>> subtitles(String id) async {
    // حلقة Xtream لا نطلب ترجمتها من Cinemana؛ إن كانت موجودة فإنها
    // تُلتقط من get_series_info داخل subtitlesFor(MediaItem).
    if (_parseXtreamEpisodeId(id) != null || _isXtreamSeriesId(id)) {
      return const <SubtitleSource>[];
    }
    final collected = <SubtitleSource>[];

    // المسار المخصص للترجمة هو الأسرع عندما يكون متوفراً.
    try {
      final raw = await _get(
        CinemanaRoutes.translations(id),
        ttl: const Duration(minutes: 20),
      );
      collected.addAll(_subtitleList(raw));
    } catch (_) {}

    // Cinemana القديمة تضع translations داخل allVideoInfo نفسه
    // (name + file). هذا fallback مهم جداً للتنزيلات وللحلقات.
    if (collected.isEmpty) {
      try {
        final raw = await _get(
          CinemanaRoutes.videoInfo(id),
          ttl: AppConfig.detailsCacheTtl,
        );
        collected.addAll(_subtitleList(raw));
      } catch (_) {}
    }

    final seen = <String>{};
    return collected
        .where((e) => e.url.isNotEmpty && seen.add(e.url))
        .toList();
  }

  List<SubtitleSource> _subtitleList(dynamic raw) {
    final result = <SubtitleSource>[];
    for (final map in _flattenMaps(raw)) {
      final ar = (map['arTranslationFilePath'] ??
              map['arTranslationFile'] ??
              '')
          .toString()
          .trim();
      final en = (map['enTranslationFilePath'] ??
              map['enTranslationFile'] ??
              '')
          .toString()
          .trim();
      if (ar.isNotEmpty) {
        result.add(
          SubtitleSource(
            url: normalizeMediaUrl(ar),
            language: 'ar',
            label: 'العربية',
          ),
        );
      }
      if (en.isNotEmpty) {
        result.add(
          SubtitleSource(
            url: normalizeMediaUrl(en),
            language: 'en',
            label: 'الإنجليزية',
          ),
        );
      }

      // الشكل القديم: {name: "Arabic", file: "...srt"}
      // والشكل العام: {url/path/file, lang/language/display_name}.
      final looksLikeSubtitle =
          map.containsKey('arTranslationFilePath') ||
              map.containsKey('enTranslationFilePath') ||
              ((map.containsKey('file') ||
                      map.containsKey('url') ||
                      map.containsKey('path')) &&
                  (map.containsKey('name') ||
                      map.containsKey('lang') ||
                      map.containsKey('language') ||
                      map.containsKey('display_name')));
      if (looksLikeSubtitle) {
        final generic = SubtitleSource.fromJson(map);
        if (generic.url.isNotEmpty &&
            generic.url != normalizeMediaUrl(ar) &&
            generic.url != normalizeMediaUrl(en)) {
          result.add(generic);
        }
      }
    }
    return result;
  }

  Future<List<MediaItem>> personWorks(Person person) async {
    final collected = <MediaItem>[];

    if (person.id.isNotEmpty) {
      try {
        final raw = await _get(
          CinemanaRoutes.staff(person.id),
          ttl: const Duration(hours: 1),
        );
        collected.addAll(_mediaList(raw));

        // بعض استجابات staff تكون متداخلة ولا تمر مباشرة عبر _mediaList.
        for (final map in _flattenMaps(raw)) {
          final item = MediaItem.fromJson(map);
          if (item.id.isNotEmpty &&
              (map.containsKey('kind') ||
                  map.containsKey('videoUploadDate') ||
                  map.containsKey('videoTitle') ||
                  map.containsKey('title'))) {
            collected.add(item);
          }
        }
      } catch (_) {
        // لا نوقف صفحة الممثل إذا كان endpoint الخاص به غير متاح.
      }
    }

    // fallback: البحث باسم الممثل يعطي الأعمال حتى عندما staff يرجع الملف
    // الشخصي فقط ولا يعيد قائمة الأعمال.
    if (person.name.trim().isNotEmpty) {
      try {
        collected.addAll(await search('', star: person.name.trim()));
      } catch (_) {}
    }

    return _unique(collected);
  }

  Future<Person?> person(String id) async {
    final raw = await _get(
      CinemanaRoutes.staff(id),
      ttl: const Duration(hours: 1),
    );
    final map = _firstMap(raw, keys: const ['staff', 'actor', 'data']);
    return map.isEmpty ? null : Person.fromJson(map);
  }

  Future<List<MediaItem>> recommendations(String id) async {
    if (_isXtreamSeriesId(id)) return const <MediaItem>[];
    Object? lastError;

    for (final base in _recommendationBases) {
      try {
        final response = await _dioFor(base).get<dynamic>(
          '/api/recommendation/recommend',
          queryParameters: {
            'MovieId': id,
            'ReProcessIfExpired': 'true',
          },
        );
        final data = _decodeResponse(response.data);
        _debug('GET', '$base/api/recommendation/recommend', response.statusCode ?? 0, data);
        return _mediaList(data);
      } on DioException catch (error) {
        lastError = error;
        _debugError('GET', '$base/api/recommendation/recommend', error);
      }
    }

    if (kDebugMode) {
      debugPrint('[Cinematy API] recommendations unavailable: ${_shortError(lastError)}');
    }
    return const [];
  }

  Future<NetworkAccessState> accessState() async {
    // لا نعتمد على /api/info/userInfo وحده لتحديد شبكة إيرثلنك.
    // هذا المسار قد يرجع 403 في بعض إعدادات سينمانا حتى والجهاز داخل الشبكة.
    // بدلاً من ذلك نفحص نفس مسارات المحتوى التي يعتمد عليها التطبيق فعلياً.
    final probes = <String>[
      CinemanaRoutes.videoGroups(AppConfig.language),
      CinemanaRoutes.banner(0),
      CinemanaRoutes.categories,
    ];

    Object? lastError;
    var explicitDenied = 0;
    var reachedCinemana = 0;

    for (final base in _contentBases) {
      final dio = Dio(
        BaseOptions(
          baseUrl: base,
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 6),
          sendTimeout: const Duration(seconds: 6),
          responseType: ResponseType.plain,
          validateStatus: (status) => status != null && status < 500,
          headers: const {
            'Accept': 'application/json, text/plain, */*',
            'Accept-Language': 'ar-IQ,ar;q=0.9,en;q=0.4',
            'User-Agent': 'Cinematy/1.0 (Flutter; Android/iOS)',
            'Cache-Control': 'no-cache',
          },
        ),
      );

      for (final path in probes) {
        try {
          final response = await dio.get<dynamic>(path);
          final status = response.statusCode ?? 0;

          if (status >= 200 && status < 400) {
            return const NetworkAccessState(NetworkAccessKind.online);
          }

          // وصلنا فعلياً إلى خادم سينمانا، لكن الخادم رفض الوصول صراحةً.
          if (status == 401 || status == 403 || status == 451) {
            explicitDenied++;
            reachedCinemana++;
            continue;
          }

          // 404/405 مثلاً تعني أن الدومين نفسه قابل للوصول؛
          // لا نعتبرها دليلاً على أن المستخدم خارج إيرثلنك.
          if (status >= 400 && status < 500) {
            reachedCinemana++;
          }
        } on DioException catch (error) {
          lastError = error;
          final code = error.response?.statusCode;
          if (code == 401 || code == 403 || code == 451) {
            explicitDenied++;
            reachedCinemana++;
          }
        } catch (error) {
          lastError = error;
        }
      }
    }

    // إذا لا يوجد إنترنت أصلاً، نعرض وضع عدم الاتصال.
    final internet = await _probeInternet();
    if (!internet) {
      return NetworkAccessState(
        NetworkAccessKind.offline,
        details: _shortError(lastError),
      );
    }

    // نعرض "خارج إيرثلنك" فقط عندما نحصل على رفض صريح من خوادم
    // سينمانا الفعلية. هذا يمنع ظهور الرسالة خطأ بسبب userInfo أو عطل مؤقت.
    if (explicitDenied > 0 && reachedCinemana > 0) {
      return NetworkAccessState(
        NetworkAccessKind.outsideEarthlink,
        details: 'Cinemana access denied ($explicitDenied)',
      );
    }

    // الإنترنت يعمل لكن فحص سينمانا كان غير حاسم (timeout / عطل بالخادم).
    // لا نتهم الشبكة بأنها خارج إيرثلنك؛ نعاملها مؤقتاً كعدم توفر خدمة.
    return NetworkAccessState(
      NetworkAccessKind.offline,
      details: _shortError(lastError),
    );
  }

  Future<bool> _probeInternet() async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 4),
        receiveTimeout: const Duration(seconds: 4),
        validateStatus: (status) => status != null && status < 500,
      ),
    );
    for (final url in const <String>[
      'https://www.gstatic.com/generate_204',
      'https://www.google.com/generate_204',
      'https://www.cloudflare.com/cdn-cgi/trace',
    ]) {
      try {
        final response = await dio.get<dynamic>(url);
        if ((response.statusCode ?? 600) < 500) return true;
      } catch (_) {}
    }
    return false;
  }

  bool _isXtreamSeriesId(String id) => id.startsWith(_xtreamSeriesPrefix);

  String _stripXtreamSeriesId(String id) =>
      _isXtreamSeriesId(id) ? id.substring(_xtreamSeriesPrefix.length) : id;

  String _xtreamEpisodeId(String id, String extension) =>
      '$_xtreamEpisodePrefix${Uri.encodeComponent(id)}|${Uri.encodeComponent(extension.isEmpty ? 'mp4' : extension)}';

  (String, String)? _parseXtreamEpisodeId(String value) {
    if (!value.startsWith(_xtreamEpisodePrefix)) return null;
    final body = value.substring(_xtreamEpisodePrefix.length);
    final split = body.split('|');
    if (split.isEmpty || split.first.isEmpty) return null;
    final id = Uri.decodeComponent(split.first);
    final ext = split.length > 1 && split[1].isNotEmpty
        ? Uri.decodeComponent(split[1])
        : 'mp4';
    return (id, ext);
  }

  String _normalizeArabicTitle(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[أإآٱ]'), 'ا')
      .replaceAll('ى', 'ي')
      .replaceAll('ة', 'ه')
      .replaceAll(RegExp(r'[ًٌٍَُِّْـ]'), '')
      .replaceAll(RegExp(r'[^\u0600-\u06FFa-z0-9]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  bool _looksLikeHobAlaWaraq(String value) {
    final q = _normalizeArabicTitle(value);
    if (q.isEmpty) return false;
    return q == 'حب ع ورق' ||
        q == 'حب علي ورق' ||
        q == 'حب على ورق' ||
        (q.contains('حب') && q.contains('ورق'));
  }

  Future<List<Map<String, dynamic>>> _xtreamSeriesCatalog({bool refresh = false}) async {
    final now = DateTime.now();
    final cached = _xtreamSeriesCatalogMemory;
    final fetchedAt = _xtreamSeriesCatalogFetchedAt;
    if (!refresh && cached != null && fetchedAt != null && now.difference(fetchedAt) < const Duration(minutes: 20)) {
      return cached;
    }
    final result = await _xtream.getSeriesCatalog();
    _xtreamSeriesCatalogMemory = result;
    _xtreamSeriesCatalogFetchedAt = now;
    return result;
  }

  Future<List<MediaItem>> _searchXtreamHobAlaWaraq() async {
    final catalog = await _xtreamSeriesCatalog();
    final exact = <Map<String, dynamic>>[];
    final loose = <Map<String, dynamic>>[];

    for (final item in catalog) {
      final title = (item['name'] ?? item['title'] ?? '').toString();
      final normalized = _normalizeArabicTitle(title);
      if (normalized == 'حب ع ورق' || normalized == 'حب علي ورق' || normalized == 'حب على ورق') {
        exact.add(item);
      } else if (_looksLikeHobAlaWaraq(title)) {
        loose.add(item);
      }
    }

    final chosen = exact.isNotEmpty ? exact : loose;
    return chosen.map(_mediaFromXtreamSeries).where((e) => e.id.isNotEmpty).toList(growable: false);
  }

  MediaItem _mediaFromXtreamSeries(Map<String, dynamic> item) {
    final rawId = (item['series_id'] ?? item['id'] ?? '').toString().trim();
    final title = (item['name'] ?? item['title'] ?? 'حب ع ورق').toString().trim();
    final cover = (item['cover'] ?? item['movie_image'] ?? '').toString().trim();
    String backdrop = '';
    final backdropRaw = item['backdrop_path'];
    if (backdropRaw is List && backdropRaw.isNotEmpty) backdrop = backdropRaw.first.toString();
    if (backdropRaw is String) backdrop = backdropRaw;
    if (backdrop.isEmpty) backdrop = cover;
    final year = _xtreamYear(item['releaseDate'] ?? item['release_date'] ?? item['year']);
    final rating = double.tryParse((item['rating_5based'] ?? item['rating'] ?? '0').toString()) ?? 0;
    final plot = (item['plot'] ?? item['description'] ?? '').toString();

    return MediaItem(
      id: '$_xtreamSeriesPrefix$rawId',
      title: title.isEmpty ? 'حب ع ورق' : title,
      description: plot,
      posterUrl: cover,
      backdropUrl: backdrop,
      year: year,
      rating: rating,
      isSeries: true,
      raw: <String, dynamic>{
        ...item,
        'nb': '$_xtreamSeriesPrefix$rawId',
        'kind': '2',
        'custom_ar_title': title,
        'ar_content': plot,
        'poster': cover,
        'backdrop': backdrop,
        'year': year,
        'stars': rating,
        'isSeries': true,
        '_source': 'xtream',
        '_xtreamSeriesId': rawId,
      },
    );
  }

  int _xtreamYear(dynamic raw) {
    final value = raw?.toString() ?? '';
    final match = RegExp(r'(19|20)\d{2}').firstMatch(value);
    return match == null ? 0 : int.tryParse(match.group(0)!) ?? 0;
  }

  Future<Map<String, dynamic>> _xtreamSeriesInfo(String seriesId, {bool refresh = false}) async {
    if (!refresh) {
      final cached = _xtreamSeriesInfoMemory[seriesId];
      if (cached != null && cached.isNotEmpty) return cached;
    }
    final result = await _xtream.getSeriesInfo(seriesId);
    if (result.isNotEmpty) _xtreamSeriesInfoMemory[seriesId] = result;
    return result;
  }

  Map<String, dynamic> _xtreamDetailsMap(String seriesId, Map<String, dynamic> raw) {
    final infoRaw = raw['info'];
    final info = infoRaw is Map ? Map<String, dynamic>.from(infoRaw) : <String, dynamic>{};
    final title = (info['name'] ?? info['title'] ?? 'حب ع ورق').toString();
    final cover = (info['cover'] ?? info['movie_image'] ?? '').toString();
    String backdrop = '';
    final br = info['backdrop_path'];
    if (br is List && br.isNotEmpty) backdrop = br.first.toString();
    if (br is String) backdrop = br;
    if (backdrop.isEmpty) backdrop = cover;
    final plot = (info['plot'] ?? info['description'] ?? '').toString();
    final rating = double.tryParse((info['rating_5based'] ?? info['rating'] ?? '0').toString()) ?? 0;
    final year = _xtreamYear(info['releaseDate'] ?? info['release_date'] ?? info['year']);

    return <String, dynamic>{
      ...info,
      'nb': '$_xtreamSeriesPrefix$seriesId',
      'kind': '2',
      'custom_ar_title': title,
      'ar_title': title,
      'ar_content': plot,
      'poster': cover,
      'backdrop': backdrop,
      'year': year,
      'stars': rating,
      'isSeries': true,
      'genre': info['genre'] ?? '',
      'trailer': info['youtube_trailer'] ?? info['trailer'] ?? '',
      '_source': 'xtream',
      '_xtreamSeriesId': seriesId,
    };
  }

  List<Map<String, dynamic>> _xtreamSubtitleRows(Map<String, dynamic> episode) {
    final result = <Map<String, dynamic>>[];
    final seen = <String>{};

    void add(dynamic raw, {String fallbackLanguage = ''}) {
      if (raw == null) return;
      if (raw is String) {
        final value = raw.trim();
        if (value.isEmpty) return;
        final lower = value.toLowerCase();
        final looksLikeSubtitle = lower.contains('.srt') ||
            lower.contains('.vtt') ||
            lower.contains('.ass') ||
            lower.contains('.ssa') ||
            lower.startsWith('http://') ||
            lower.startsWith('https://') ||
            lower.startsWith('/');
        if (!looksLikeSubtitle) return;
        final url = _xtream.absoluteMediaUrl(value);
        if (url.isEmpty || !seen.add(url)) return;
        result.add(<String, dynamic>{
          'url': url,
          'language': fallbackLanguage.isEmpty ? 'غير محدد' : fallbackLanguage,
          'label': fallbackLanguage.isEmpty ? 'ترجمة' : fallbackLanguage,
        });
        return;
      }
      if (raw is List) {
        for (final item in raw) add(item, fallbackLanguage: fallbackLanguage);
        return;
      }
      if (raw is Map) {
        final map = Map<String, dynamic>.from(raw);
        final lang = (map['language'] ?? map['lang'] ?? map['name'] ?? map['title'] ?? fallbackLanguage).toString().trim();
        final direct = map['url'] ?? map['file'] ?? map['path'] ?? map['src'];
        if (direct != null) add(direct, fallbackLanguage: lang);
        for (final key in const <String>[
          'subtitles', 'subtitle', 'subs', 'subtitle_tracks', 'subtitleTracks',
          'external_subtitles', 'externalSubtitles', 'tracks'
        ]) {
          if (map.containsKey(key)) add(map[key], fallbackLanguage: lang);
        }
      }
    }

    for (final key in const <String>[
      'subtitles', 'subtitle', 'subs', 'subtitle_tracks', 'subtitleTracks',
      'external_subtitles', 'externalSubtitles', 'tracks'
    ]) {
      if (episode.containsKey(key)) add(episode[key]);
    }
    final info = episode['info'];
    if (info is Map) add(info);
    return result;
  }

  Future<List<SeasonGroup>> _xtreamSeasons(String seriesId) async {
    final raw = await _xtreamSeriesInfo(seriesId);
    final episodesRaw = raw['episodes'];
    if (episodesRaw is! Map) return const <SeasonGroup>[];

    final grouped = <int, List<Episode>>{};
    for (final entry in episodesRaw.entries) {
      final seasonFromKey = int.tryParse(entry.key.toString()) ?? 1;
      final value = entry.value;
      if (value is! List) continue;
      for (final row in value) {
        if (row is! Map) continue;
        final map = Map<String, dynamic>.from(row);
        final rawEpisodeId = (map['id'] ?? map['stream_id'] ?? '').toString().trim();
        if (rawEpisodeId.isEmpty) continue;
        final season = int.tryParse((map['season'] ?? seasonFromKey).toString()) ?? seasonFromKey;
        final episodeNumber = int.tryParse((map['episode_num'] ?? map['episode'] ?? map['episode_number'] ?? '0').toString()) ?? 0;
        final extension = (map['container_extension'] ?? 'mp4').toString().trim();
        final infoRaw = map['info'];
        final info = infoRaw is Map ? Map<String, dynamic>.from(infoRaw) : <String, dynamic>{};
        final poster = (info['movie_image'] ?? info['cover_big'] ?? info['cover'] ?? '').toString();
        final description = (info['plot'] ?? info['description'] ?? '').toString();
        final duration = (info['duration'] ?? info['duration_secs'] ?? '').toString();
        final rating = double.tryParse((info['rating'] ?? '0').toString()) ?? 0;
        final title = (map['title'] ?? map['name'] ?? '').toString().trim();
        final id = _xtreamEpisodeId(rawEpisodeId, extension);
        final xtreamSubtitles = _xtreamSubtitleRows(map);

        final episode = Episode(
          id: id,
          title: title.isEmpty ? 'الحلقة ${episodeNumber > 0 ? episodeNumber : grouped.length + 1}' : title,
          seasonNumber: season <= 0 ? 1 : season,
          episodeNumber: episodeNumber,
          posterUrl: poster,
          duration: duration,
          rating: rating,
          description: description,
          raw: <String, dynamic>{
            ...map,
            'nb': id,
            'season': season <= 0 ? 1 : season,
            'episodeNummer': episodeNumber,
            'episodePoster': poster,
            'ar_content': description,
            '_source': 'xtream',
            '_xtreamSeriesId': seriesId,
            '_xtreamEpisodeId': rawEpisodeId,
            '_xtreamContainerExtension': extension,
            '_xtreamSubtitles': xtreamSubtitles,
          },
        );
        (grouped[episode.seasonNumber] ??= <Episode>[]).add(episode);
      }
    }

    final seasons = grouped.keys.toList()..sort();
    return seasons.map((season) {
      final episodes = grouped[season]!
        ..sort((a, b) {
          final ae = a.episodeNumber <= 0 ? 1 << 30 : a.episodeNumber;
          final be = b.episodeNumber <= 0 ? 1 << 30 : b.episodeNumber;
          return ae.compareTo(be);
        });
      return SeasonGroup(season, episodes);
    }).toList(growable: false);
  }

  Future<void> clearApiCache() async {
    _xtreamSeriesCatalogMemory = null;
    _xtreamSeriesCatalogFetchedAt = null;
    _xtreamSeriesInfoMemory.clear();
    await _cache.clear();
  }

  dynamic _decodeResponse(dynamic raw) {
    if (raw is! String) return raw;
    final value = raw.trim();
    if (value.isEmpty) return const <dynamic>[];
    try {
      return jsonDecode(value);
    } catch (_) {
      // إذا وصل HTML بدل JSON، نخليه نص حتى يظهر بالتشخيص ولا ينحفظ كمحتوى صالح.
      return value;
    }
  }

  bool _hasUsefulData(dynamic value) {
    if (value == null) return false;
    if (value is String) {
      final text = value.trim().toLowerCase();
      if (text.isEmpty) return false;
      if (text.startsWith('<!doctype html') || text.startsWith('<html')) return false;
      return true;
    }
    if (value is List) return value.isNotEmpty;
    if (value is Map) {
      if (value.isEmpty) return false;
      for (final entry in value.values) {
        if (_hasUsefulData(entry)) return true;
      }
      return false;
    }
    return true;
  }

  void _debug(String method, String target, int status, dynamic data) {
    if (!kDebugMode) return;
    var body = _safeJson(data);
    if (body.length > 1200) body = '${body.substring(0, 1200)}…';
    debugPrint('[Cinematy API] $method $target -> $status');
    debugPrint('[Cinematy API] RESPONSE: $body');
  }

  void _debugError(String method, String target, DioException error) {
    if (!kDebugMode) return;
    final status = error.response?.statusCode;
    final data = _decodeResponse(error.response?.data);
    var body = _safeJson(data);
    if (body.length > 800) body = '${body.substring(0, 800)}…';
    debugPrint('[Cinematy API] $method $target -> ERROR ${status ?? '-'}');
    debugPrint('[Cinematy API] ${error.type}: ${error.message}');
    if (body.isNotEmpty && body != 'null') {
      debugPrint('[Cinematy API] ERROR RESPONSE: $body');
    }
  }

  String _safeJson(dynamic value) {
    try {
      return jsonEncode(value);
    } catch (_) {
      return value?.toString() ?? 'null';
    }
  }

  String _shortError(Object? error) {
    if (error == null) return 'غير معروف';
    if (error is DioException) {
      final code = error.response?.statusCode;
      return code == null ? '${error.type}: ${error.message}' : 'HTTP $code: ${error.message}';
    }
    return error.toString();
  }

  List<MediaItem> _mediaList(dynamic raw) => JsonUtils.list(
        raw,
        candidateKeys: const [
          'videos',
          'videoList',
          'items',
          'movies',
          'series',
          'recommendations',
          'banners',
          'data',
          'results',
          'content',
        ],
      )
          .whereType<Map>()
          .map((e) => MediaItem.fromJson(Map<String, dynamic>.from(e)))
          .where((e) => e.id.isNotEmpty)
          .toList();

  Map<String, dynamic> _firstMap(dynamic raw, {List<String> keys = const []}) {
    if (raw is Map) {
      final map = Map<String, dynamic>.from(raw);
      for (final key in keys) {
        final value = map[key];
        if (value is Map) return Map<String, dynamic>.from(value);
        if (value is List && value.isNotEmpty && value.first is Map) {
          return Map<String, dynamic>.from(value.first as Map);
        }
      }
      return map;
    }
    if (raw is List && raw.isNotEmpty && raw.first is Map) {
      return Map<String, dynamic>.from(raw.first as Map);
    }
    return const {};
  }

  Iterable<Map<String, dynamic>> _flattenMaps(dynamic raw) sync* {
    if (raw is Map) {
      final map = Map<String, dynamic>.from(raw);
      yield map;
      for (final value in map.values) {
        if (value is Map || value is List) yield* _flattenMaps(value);
      }
      return;
    }
    if (raw is List) {
      for (final value in raw) {
        if (value is Map || value is List) yield* _flattenMaps(value);
      }
    }
  }

  List<MediaItem> _unique(List<MediaItem> input) {
    final seen = <String>{};
    return input.where((e) => seen.add(e.id)).toList();
  }
}
