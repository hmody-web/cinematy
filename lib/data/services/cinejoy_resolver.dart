import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/video_source.dart';

class CinejoyResolvedMedia {
  const CinejoyResolvedMedia({
    this.videos = const <VideoSource>[],
    this.subtitles = const <SubtitleSource>[],
  });

  static const empty = CinejoyResolvedMedia();

  final List<VideoSource> videos;
  final List<SubtitleSource> subtitles;
}

class CinejoyResolver {
  CinejoyResolver._();

  static final CinejoyResolver instance = CinejoyResolver._();

  static const String defaultBaseUrl = 'https://cinejoy.to';
  static const Duration _cacheTtl = Duration(minutes: 5);
  static const Duration _defaultTimeout = Duration(seconds: 45);
  static const Duration _subtitleGraceDelay = Duration(milliseconds: 1200);

  static final RegExp _videoPattern = RegExp(
    r'\.(m3u8|mp4|mpd)(?:[?#]|$)',
    caseSensitive: false,
  );
  static final RegExp _subtitlePattern = RegExp(
    r'\.(vtt|srt)(?:[?#]|$)',
    caseSensitive: false,
  );
  static const Set<String> _droppedHeaderKeys = <String>{
    'host',
    'connection',
    'content-length',
    'range',
    'accept-encoding',
  };

  final Map<String, _CacheEntry> _cache = <String, _CacheEntry>{};
  final Map<String, Future<CinejoyResolvedMedia>> _inFlight =
      <String, Future<CinejoyResolvedMedia>>{};

  /// Builds the Cinejoy watch URL from either a `tmdb:` ID or a direct watch URL.
  String? buildWatchUrl(String id, {String baseUrl = defaultBaseUrl}) {
    final trimmed = id.trim();
    if (trimmed.isEmpty) return null;

    final normalizedBase =
        (baseUrl.trim().isEmpty ? defaultBaseUrl : baseUrl.trim())
            .replaceFirst(RegExp(r'/+$'), '');

    if (trimmed.startsWith('https://') || trimmed.startsWith('http://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri != null &&
          RegExp(r'^/watch/(movie/\d+|tv/\d+/\d+/\d+)$').hasMatch(uri.path)) {
        return trimmed;
      }
      return null;
    }

    if (!trimmed.startsWith('tmdb:')) return null;
    final parts = trimmed.split(':');
    if (parts.length < 3) return null;

    final type = parts[1] == 'tv' ? 'tv' : 'movie';
    final tmdbId = int.tryParse(parts[2]);
    if (tmdbId == null || tmdbId <= 0) return null;

    if (type == 'movie') {
      return '$normalizedBase/watch/movie/$tmdbId';
    }

    if (parts.length >= 5) {
      final season = int.tryParse(parts[3]);
      final episode = int.tryParse(parts[4]);
      if (season != null && season >= 0 && episode != null && episode > 0) {
        return '$normalizedBase/watch/tv/$tmdbId/$season/$episode';
      }
    }
    return null;
  }

  /// Resolves video streams + headers + subtitles from a Cinejoy watch page.
  /// Concurrent calls for the same item share a single headless WebView run.
  Future<CinejoyResolvedMedia> resolve(
    String id, {
    String baseUrl = defaultBaseUrl,
    Duration timeout = _defaultTimeout,
  }) async {
    if (kIsWeb) return CinejoyResolvedMedia.empty;

    final watchUrl = buildWatchUrl(id, baseUrl: baseUrl);
    if (watchUrl == null) return CinejoyResolvedMedia.empty;

    final cached = _cache[watchUrl];
    if (cached != null &&
        DateTime.now().difference(cached.createdAt) < _cacheTtl) {
      return cached.result;
    }

    final existing = _inFlight[watchUrl];
    if (existing != null) return existing;

    final future = _resolveInternal(watchUrl, timeout: timeout).then((result) {
      if (result.videos.isNotEmpty) {
        _cache[watchUrl] = _CacheEntry(DateTime.now(), result);
      }
      return result;
    }).whenComplete(() {
      _inFlight.remove(watchUrl);
    });

    _inFlight[watchUrl] = future;
    return future;
  }

  void clearCache() {
    _cache.clear();
  }

  Future<CinejoyResolvedMedia> _resolveInternal(
    String watchUrl, {
    required Duration timeout,
  }) async {
    final completer = Completer<CinejoyResolvedMedia>();
    final videos = <VideoSource>[];
    final seenVideos = <String>{};
    final subtitles = <SubtitleSource>[];
    final seenSubtitles = <String>{};
    Timer? finishTimer;

    void completeNow() {
      finishTimer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(
          CinejoyResolvedMedia(
            videos: List<VideoSource>.unmodifiable(videos),
            subtitles: List<SubtitleSource>.unmodifiable(subtitles),
          ),
        );
      }
    }

    void recordCandidate(String rawUrl, Map<String, String>? rawHeaders) {
      if (completer.isCompleted) return;
      final url = rawUrl.trim();
      if (!url.startsWith('http://') && !url.startsWith('https://')) return;

      if (_subtitlePattern.hasMatch(url)) {
        if (seenSubtitles.add(url)) {
          subtitles.add(_buildSubtitle(url));
        }
        return;
      }

      if (_videoPattern.hasMatch(url)) {
        if (seenVideos.add(url)) {
          final cleanedHeaders = _cleanHeaders(rawHeaders, watchUrl);
          videos.add(
            VideoSource(
              url: url,
              quality: _qualityLabelFor(url),
              container: _containerFor(url),
              headers: cleanedHeaders,
            ),
          );
          if (subtitles.isNotEmpty) {
            completeNow();
          } else {
            finishTimer ??= Timer(_subtitleGraceDelay, completeNow);
          }
        }
      }
    }

    final headless = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(watchUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        useShouldInterceptRequest: true,
        useOnLoadResource: true,
        domStorageEnabled: true,
        databaseEnabled: true,
        thirdPartyCookiesEnabled: true,
      ),
      shouldInterceptRequest: (controller, request) async {
        recordCandidate(request.url.toString(), request.headers);
        return null;
      },
      onLoadResource: (controller, resource) {
        final url = resource.url?.toString() ?? '';
        if (url.isNotEmpty) {
          recordCandidate(url, null);
        }
      },
    );

    try {
      await headless.run();
      return await completer.future.timeout(
        timeout,
        onTimeout: () => CinejoyResolvedMedia(
          videos: List<VideoSource>.unmodifiable(videos),
          subtitles: List<SubtitleSource>.unmodifiable(subtitles),
        ),
      );
    } catch (_) {
      return CinejoyResolvedMedia(
        videos: List<VideoSource>.unmodifiable(videos),
        subtitles: List<SubtitleSource>.unmodifiable(subtitles),
      );
    } finally {
      finishTimer?.cancel();
      try {
        await headless.dispose();
      } catch (_) {}
    }
  }

  Map<String, String> _cleanHeaders(
    Map<String, String>? rawHeaders,
    String watchUrl,
  ) {
    final cleaned = <String, String>{};
    if (rawHeaders != null) {
      for (final entry in rawHeaders.entries) {
        final key = entry.key.trim();
        final value = entry.value.trim();
        if (key.isEmpty || value.isEmpty) continue;
        if (_droppedHeaderKeys.contains(key.toLowerCase())) continue;
        cleaned[key] = value;
      }
    }
    final hasReferer = cleaned.keys.any((k) => k.toLowerCase() == 'referer');
    if (!hasReferer) {
      cleaned['Referer'] = watchUrl;
    }
    return Map<String, String>.unmodifiable(cleaned);
  }

  String _qualityLabelFor(String url) {
    final lower = url.toLowerCase();
    for (final q in const ['2160', '1440', '1080', '720', '480', '360']) {
      if (lower.contains('${q}p') || lower.contains('_$q') || lower.contains('/$q/')) {
        return '${q}p';
      }
    }
    final base = lower.split('?').first;
    if (base.endsWith('.m3u8')) return 'HLS';
    if (base.endsWith('.mpd')) return 'DASH';
    if (base.endsWith('.mp4')) return 'MP4';
    return 'Cinejoy';
  }

  String _containerFor(String url) {
    final base = url.toLowerCase().split('?').first;
    if (base.endsWith('.m3u8')) return 'm3u8';
    if (base.endsWith('.mpd')) return 'mpd';
    if (base.endsWith('.mp4')) return 'mp4';
    return '';
  }

  SubtitleSource _buildSubtitle(String url) {
    final lower = url.toLowerCase();
    if (RegExp(r'(?:^|[/_.\-])(ar|ara|arabic)(?:[/_.\-]|$)').hasMatch(lower)) {
      return SubtitleSource(url: url, language: 'العربية', label: 'العربية (Cinejoy)');
    }
    if (RegExp(r'(?:^|[/_.\-])(en|eng|english)(?:[/_.\-]|$)').hasMatch(lower)) {
      return SubtitleSource(url: url, language: 'English', label: 'English (Cinejoy)');
    }
    return SubtitleSource(url: url, language: 'Cinejoy', label: 'Cinejoy');
  }
}

class _CacheEntry {
  const _CacheEntry(this.createdAt, this.result);
  final DateTime createdAt;
  final CinejoyResolvedMedia result;
}
