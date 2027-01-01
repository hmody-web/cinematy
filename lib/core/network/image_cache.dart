import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Pure `dart:io` high-concurrency [FileService] for [CacheManager].
///
/// Uses a pooled [HttpClient] (12 concurrent connections per host, 6-second
/// connect timeout, permissive TLS for IPTV logo hosts) with zero external
/// `package:http` dependency so slow/dead channel logo hosts never stall
/// movie posters or other channel artwork.
class _FastIoFileService extends FileService {
  _FastIoFileService() {
    concurrentFetches = 16;
  }

  final HttpClient _client = HttpClient()
    ..maxConnectionsPerHost = 12
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = true
    ..badCertificateCallback = (_, __, ___) => true;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    final uri = Uri.parse(url);
    final req = await _client
        .getUrl(uri)
        .timeout(const Duration(seconds: 7));
    req.followRedirects = true;
    req.maxRedirects = 5;
    headers?.forEach((key, value) => req.headers.set(key, value));
    final res = await req.close().timeout(const Duration(seconds: 10));
    return _FastIoFileServiceResponse(res);
  }
}

class _FastIoFileServiceResponse implements FileServiceResponse {
  _FastIoFileServiceResponse(this._response)
      : _receivedTime = DateTime.now();

  final HttpClientResponse _response;
  final DateTime _receivedTime;

  @override
  Stream<List<int>> get content => _response;

  @override
  int? get contentLength =>
      _response.contentLength >= 0 ? _response.contentLength : null;

  @override
  int get statusCode => _response.statusCode;

  @override
  String? get eTag => _response.headers.value(HttpHeaders.etagHeader);

  @override
  DateTime get validTill {
    var ageDuration = const Duration(days: 30);
    final controlHeader =
        _response.headers.value(HttpHeaders.cacheControlHeader);
    if (controlHeader != null) {
      for (final directive in controlHeader.split(',')) {
        final trimmed = directive.trim().toLowerCase();
        if (trimmed == 'no-cache') {
          ageDuration = const Duration(days: 7);
        } else if (trimmed.startsWith('max-age=')) {
          final seconds = int.tryParse(trimmed.substring(8));
          if (seconds != null && seconds > 0) {
            ageDuration = Duration(seconds: seconds);
          }
        }
      }
    }
    return _receivedTime.add(ageDuration);
  }

  @override
  String get fileExtension {
    final mime = _response.headers.contentType?.mimeType.toLowerCase() ?? '';
    switch (mime) {
      case 'image/jpeg':
      case 'image/jpg':
        return '.jpg';
      case 'image/png':
        return '.png';
      case 'image/webp':
        return '.webp';
      case 'image/gif':
        return '.gif';
      case 'image/avif':
        return '.avif';
      case 'image/svg+xml':
        return '.svg';
      default:
        return '';
    }
  }
}

class CinematyImageCacheManager {
  CinematyImageCacheManager._();

  static FileService _buildFastFileService() {
    if (kIsWeb) return HttpFileService();
    return _FastIoFileService();
  }

  /// High-concurrency long-lived artwork cache.
  static final CacheManager instance = CacheManager(
    Config(
      'cinematy_image_cache_v2',
      stalePeriod: const Duration(days: 365),
      maxNrOfCacheObjects: 6000,
      fileService: _buildFastFileService(),
    ),
  );
}
