import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// Local loopback HTTP server (127.0.0.1) that bridges Xtream IPTV streams
/// (.m3u8 with redirects/custom User-Agent OR raw continuous .ts streams)
/// into clean Apple-compliant HLS playlists for native iOS AVPlayer + PiP.
class TvLocalHlsProxy {
  TvLocalHlsProxy._();

  static final TvLocalHlsProxy instance = TvLocalHlsProxy._();

  HttpServer? _server;
  int? _port;
  int _sessionCounter = 0;

  // Active HLS passthrough session
  String? _hlsSessionId;
  String? _hlsMasterUrl;
  Map<String, String> _activeHeaders = const {};

  // Active live MPEG-TS -> HLS segmenter session
  _TsLiveSession? _tsSession;

  Future<void> _ensureStarted() async {
    if (_server != null && _port != null) return;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    _port = srv.port;
    srv.listen(
      _handleRequest,
      onError: (_) {},
      cancelOnError: false,
    );
  }

  /// Stops any currently active upstream TS stream (e.g. when leaving player
  /// or switching to MPV).
  void stopActiveSession() {
    _tsSession?.dispose();
    _tsSession = null;
    _hlsSessionId = null;
    _hlsMasterUrl = null;
  }

  /// Prepares a local `http://127.0.0.1:<port>/...m3u8` URL for AVPlayer.
  /// 1) Probes `hlsUrl` first with custom headers & redirect preservation.
  ///    If upstream returns a valid `#EXTM3U` playlist, proxies it directly
  ///    (starts in <1s).
  /// 2) Otherwise starts a live MPEG-TS -> HLS segmenter on `primaryTsUrl`
  ///    so raw `.ts` IPTV channels play natively on AVPlayer with full iOS PiP.
  Future<String> prepareStream({
    required String primaryTsUrl,
    required String hlsUrl,
    Map<String, String> headers = const {},
  }) async {
    await _ensureStarted();
    stopActiveSession();

    final sid = 's${++_sessionCounter}_${DateTime.now().millisecondsSinceEpoch}';
    _activeHeaders = Map<String, String>.from(headers);
    final port = _port!;

    // 1. Probe upstream HLS (.m3u8) first
    if (hlsUrl.trim().isNotEmpty) {
      final probe = await _fetchTextFollowingRedirects(
        hlsUrl,
        headers: _activeHeaders,
        timeout: const Duration(seconds: 5),
      );
      if (probe != null && probe.body.trimLeft().startsWith('#EXTM3U')) {
        _hlsSessionId = sid;
        _hlsMasterUrl = probe.finalUrl;
        return 'http://127.0.0.1:$port/hls/$sid/master.m3u8';
      }
    }

    // 2. Fallback to live MPEG-TS -> HLS segmenter on primary .ts URL
    final tsUrl = primaryTsUrl.trim().isNotEmpty ? primaryTsUrl : hlsUrl;
    final session = _TsLiveSession(
      id: sid,
      upstreamUrl: tsUrl,
      headers: _activeHeaders,
    );
    _tsSession = session;
    session.start();

    // Wait briefly for first segment so AVPlayer doesn't hit an empty playlist.
    await session.waitForFirstSegment(timeout: const Duration(seconds: 6));
    return 'http://127.0.0.1:$port/ts/$sid/index.m3u8';
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final segments = req.uri.pathSegments;
      if (segments.length >= 3 && segments[0] == 'hls') {
        await _handleHlsProxyRequest(req, segments);
        return;
      }
      if (segments.length >= 3 && segments[0] == 'ts') {
        await _handleTsSessionRequest(req, segments);
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> _handleHlsProxyRequest(
    HttpRequest req,
    List<String> segments,
  ) async {
    final sid = segments[1];
    final action = segments[2];
    if (sid != _hlsSessionId || _hlsMasterUrl == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    if (action == 'master.m3u8' || action == 'pl') {
      final targetUrl = action == 'master.m3u8'
          ? _hlsMasterUrl!
          : _decodeUrlParam(req.uri.queryParameters['u']);
      if (targetUrl == null) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }

      final fetched = await _fetchTextFollowingRedirects(
        targetUrl,
        headers: _activeHeaders,
        timeout: const Duration(seconds: 8),
      );
      if (fetched == null) {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }

      final rewritten = _rewritePlaylist(
        fetched.body,
        baseUri: Uri.parse(fetched.finalUrl),
        sessionId: sid,
        port: _port!,
      );
      final bytes = utf8.encode(rewritten);
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.response.headers.contentLength = bytes.length;
      req.response.add(bytes);
      await req.response.close();
      return;
    }

    if (action == 'seg') {
      final targetUrl = _decodeUrlParam(req.uri.queryParameters['u']);
      if (targetUrl == null) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      await _pipeUpstreamSegment(req, targetUrl, _activeHeaders);
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  Future<void> _handleTsSessionRequest(
    HttpRequest req,
    List<String> segments,
  ) async {
    final sid = segments[1];
    final file = segments[2];
    final session = _tsSession;
    if (session == null || session.id != sid) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    if (file == 'index.m3u8') {
      if (!session.hasSegments) {
        await session.waitForFirstSegment(timeout: const Duration(seconds: 4));
      }
      final playlist = session.buildPlaylist();
      if (playlist == null) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      final bytes = utf8.encode(playlist);
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.response.headers.contentLength = bytes.length;
      req.response.add(bytes);
      await req.response.close();
      return;
    }

    if (file.startsWith('seg_') && file.endsWith('.ts')) {
      final idStr = file.substring(4, file.length - 3);
      final seq = int.tryParse(idStr);
      final seg = seq == null ? null : session.getSegment(seq);
      if (seg == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
      req.response.headers.contentLength = seg.bytes.length;
      req.response.add(seg.bytes);
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  static String _encodeUrlParam(String url) =>
      base64Url.encode(utf8.encode(url));

  static String? _decodeUrlParam(String? encoded) {
    if (encoded == null || encoded.isEmpty) return null;
    try {
      return utf8.decode(base64Url.decode(encoded));
    } catch (_) {
      return null;
    }
  }

  static String _rewritePlaylist(
    String raw, {
    required Uri baseUri,
    required String sessionId,
    required int port,
  }) {
    final lines = const LineSplitter().convert(raw);
    final out = StringBuffer();
    final uriAttrRegex = RegExp(r'URI="([^"]+)"');

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.startsWith('#')) {
        if (trimmed.contains('URI="')) {
          final replaced = trimmed.replaceAllMapped(uriAttrRegex, (m) {
            final resolved = baseUri.resolve(m.group(1)!).toString();
            final isPl = resolved.toLowerCase().contains('.m3u8');
            final ep = isPl ? 'pl' : 'seg';
            return 'URI="http://127.0.0.1:$port/hls/$sessionId/$ep?u=${_encodeUrlParam(resolved)}"';
          });
          out.writeln(replaced);
        } else {
          out.writeln(trimmed);
        }
      } else {
        final resolved = baseUri.resolve(trimmed).toString();
        final lower = resolved.toLowerCase();
        final isPlaylist =
            lower.contains('.m3u8') || lower.contains('.m3u');
        final endpoint = isPlaylist ? 'pl' : 'seg';
        out.writeln(
          'http://127.0.0.1:$port/hls/$sessionId/$endpoint?u=${_encodeUrlParam(resolved)}',
        );
      }
    }
    return out.toString();
  }

  static HttpClient _createClient() {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 15)
      ..badCertificateCallback = (_, __, ___) => true;
    return client;
  }

  static Future<_TextFetchResult?> _fetchTextFollowingRedirects(
    String url, {
    required Map<String, String> headers,
    required Duration timeout,
  }) async {
    final client = _createClient();
    try {
      var currentUri = Uri.parse(url);
      for (var hop = 0; hop < 6; hop++) {
        final req = await client.getUrl(currentUri).timeout(timeout);
        req.followRedirects = false;
        headers.forEach((k, v) => req.headers.set(k, v));
        final res = await req.close().timeout(timeout);
        if (res.statusCode >= 300 && res.statusCode < 400) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>();
          if (loc == null || loc.isEmpty) return null;
          currentUri = currentUri.resolve(loc);
          continue;
        }
        if (res.statusCode != HttpStatus.ok) {
          await res.drain<void>();
          return null;
        }
        // Read up to 512 KB for playlist text (guards against accidentally
        // reading an infinite raw .ts stream if server ignores .m3u8).
        final builder = BytesBuilder(copy: false);
        await for (final chunk in res.timeout(timeout)) {
          builder.add(chunk);
          if (builder.length > 512 * 1024) {
            return null;
          }
        }
        final body = utf8.decode(builder.takeBytes(), allowMalformed: true);
        return _TextFetchResult(finalUrl: currentUri.toString(), body: body);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _pipeUpstreamSegment(
    HttpRequest localReq,
    String url,
    Map<String, String> headers,
  ) async {
    final client = _createClient();
    try {
      var currentUri = Uri.parse(url);
      HttpClientResponse? res;
      for (var hop = 0; hop < 6; hop++) {
        final req = await client
            .getUrl(currentUri)
            .timeout(const Duration(seconds: 8));
        req.followRedirects = false;
        headers.forEach((k, v) => req.headers.set(k, v));
        final candidate = await req.close().timeout(const Duration(seconds: 10));
        if (candidate.statusCode >= 300 && candidate.statusCode < 400) {
          final loc = candidate.headers.value(HttpHeaders.locationHeader);
          await candidate.drain<void>();
          if (loc == null || loc.isEmpty) break;
          currentUri = currentUri.resolve(loc);
          continue;
        }
        res = candidate;
        break;
      }

      if (res == null || res.statusCode != HttpStatus.ok) {
        localReq.response.statusCode = HttpStatus.badGateway;
        await localReq.response.close();
        return;
      }

      localReq.response.statusCode = HttpStatus.ok;
      final lower = currentUri.path.toLowerCase();
      final ct = lower.endsWith('.key')
          ? 'application/octet-stream'
          : lower.endsWith('.aac')
              ? 'audio/aac'
              : 'video/mp2t';
      localReq.response.headers.set(HttpHeaders.contentTypeHeader, ct);
      if (res.contentLength > 0) {
        localReq.response.headers.contentLength = res.contentLength;
      }
      await localReq.response.addStream(res);
      await localReq.response.close();
    } catch (_) {
      try {
        localReq.response.statusCode = HttpStatus.badGateway;
        await localReq.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }
}

class _TextFetchResult {
  const _TextFetchResult({required this.finalUrl, required this.body});
  final String finalUrl;
  final String body;
}

class _TsSegment {
  const _TsSegment({
    required this.sequence,
    required this.durationSec,
    required this.bytes,
  });
  final int sequence;
  final double durationSec;
  final Uint8List bytes;
}

/// Continuously reads a live MPEG-TS HTTP stream, aligns to 188-byte TS packets,
/// captures PAT/PMT tables, slices clean keyframe-aligned rolling segments in RAM,
/// and serves them as a standard Apple HLS live sliding window.
class _TsLiveSession {
  _TsLiveSession({
    required this.id,
    required this.upstreamUrl,
    required this.headers,
  });

  final String id;
  final String upstreamUrl;
  final Map<String, String> headers;

  static const int _packetSize = 188;
  static const int _maxWindowSegments = 6;
  static const int _minSegmentMs = 1500;
  static const int _maxSegmentMs = 3000;
  static const int _maxSegmentBytes = 2560 * 1024;

  HttpClient? _client;
  bool _disposed = false;
  int _nextSequence = 1;
  final List<_TsSegment> _segments = <_TsSegment>[];
  final Completer<void> _firstSegmentReady = Completer<void>();

  Uint8List? _patPacket;
  Uint8List? _pmtPacket;
  int _pmtPid = -1;

  final List<int> _pendingRemainder = <int>[];
  final BytesBuilder _currentSegment = BytesBuilder(copy: false);
  DateTime _segmentStart = DateTime.now();

  bool get hasSegments => _segments.isNotEmpty;

  void start() {
    unawaited(_pumpLoop());
  }

  Future<void> waitForFirstSegment({required Duration timeout}) async {
    if (_segments.isNotEmpty || _firstSegmentReady.isCompleted) return;
    try {
      await _firstSegmentReady.future.timeout(timeout);
    } catch (_) {}
  }

  _TsSegment? getSegment(int seq) {
    for (final s in _segments) {
      if (s.sequence == seq) return s;
    }
    return null;
  }

  String? buildPlaylist() {
    if (_segments.isEmpty) return null;
    final window = _segments.length > 4
        ? _segments.sublist(_segments.length - 4)
        : List<_TsSegment>.from(_segments);
    var maxDur = 3;
    for (final s in window) {
      final d = s.durationSec.ceil();
      if (d > maxDur) maxDur = d;
    }
    final buf = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:3')
      ..writeln('#EXT-X-TARGETDURATION:$maxDur')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:${window.first.sequence}');
    for (final s in window) {
      buf.writeln('#EXTINF:${s.durationSec.toStringAsFixed(3)},');
      buf.writeln('seg_${s.sequence}.ts');
    }
    return buf.toString();
  }

  Future<void> _pumpLoop() async {
    var attempts = 0;
    while (!_disposed && attempts < 4) {
      attempts++;
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        ..badCertificateCallback = (_, __, ___) => true;
      _client = client;

      try {
        var currentUri = Uri.parse(upstreamUrl);
        HttpClientResponse? res;
        for (var hop = 0; hop < 6; hop++) {
          if (_disposed) return;
          final req = await client
              .getUrl(currentUri)
              .timeout(const Duration(seconds: 8));
          req.followRedirects = false;
          headers.forEach((k, v) => req.headers.set(k, v));
          final candidate =
              await req.close().timeout(const Duration(seconds: 10));
          if (candidate.statusCode >= 300 && candidate.statusCode < 400) {
            final loc = candidate.headers.value(HttpHeaders.locationHeader);
            await candidate.drain<void>();
            if (loc == null || loc.isEmpty) break;
            currentUri = currentUri.resolve(loc);
            continue;
          }
          res = candidate;
          break;
        }

        if (res == null || res.statusCode != HttpStatus.ok) {
          client.close(force: true);
          await Future<void>.delayed(const Duration(milliseconds: 600));
          continue;
        }

        attempts = 0;
        _segmentStart = DateTime.now();

        await for (final chunk in res) {
          if (_disposed) break;
          _ingestChunk(chunk);
        }
      } catch (e) {
        debugPrint('TvLocalHlsProxy TS pump reconnect: $e');
      } finally {
        client.close(force: true);
        if (identical(_client, client)) _client = null;
      }

      if (!_disposed) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }

    if (!_firstSegmentReady.isCompleted) {
      _firstSegmentReady.complete();
    }
  }

  void _ingestChunk(List<int> chunk) {
    if (chunk.isEmpty) return;

    late final Uint8List data;
    if (_pendingRemainder.isEmpty) {
      data = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    } else {
      final combined = BytesBuilder(copy: false)
        ..add(_pendingRemainder)
        ..add(chunk);
      _pendingRemainder.clear();
      data = combined.takeBytes();
    }

    var offset = 0;
    final len = data.length;

    while (offset + _packetSize <= len) {
      if (data[offset] != 0x47) {
        // Resync to 0x47 MPEG-TS sync byte
        var found = -1;
        for (var i = offset + 1; i + _packetSize <= len; i++) {
          if (data[i] == 0x47 &&
              (i + _packetSize >= len || data[i + _packetSize] == 0x47)) {
            found = i;
            break;
          }
        }
        if (found < 0) {
          offset = len;
          break;
        }
        offset = found;
        if (offset + _packetSize > len) break;
      }

      final pid = ((data[offset + 1] & 0x1F) << 8) | data[offset + 2];
      final pusi = (data[offset + 1] & 0x40) != 0;
      final afc = (data[offset + 3] >> 4) & 0x03;

      var isRandomAccess = false;
      if ((afc == 2 || afc == 3) && data[offset + 4] > 0) {
        // Random Access Indicator bit (0x40) in adaptation field flags
        isRandomAccess = (data[offset + 5] & 0x40) != 0;
      }
      if (!isRandomAccess && pusi && pid != 0x0000 && pid != _pmtPid && (afc == 1 || afc == 3)) {
        isRandomAccess = _hasVideoKeyframeStart(data, offset, afc);
      }

      // Capture PAT (PID 0) and derive PMT PID
      if (pid == 0x0000) {
        _patPacket = Uint8List.fromList(data.sublist(offset, offset + _packetSize));
        _extractPmtPid(data, offset, pusi, afc);
      } else if (_pmtPid > 0 && pid == _pmtPid) {
        _pmtPacket = Uint8List.fromList(data.sublist(offset, offset + _packetSize));
      }

      final elapsedMs = DateTime.now().difference(_segmentStart).inMilliseconds;
      final segBytes = _currentSegment.length;
      final hasTables = _patPacket != null && (_pmtPacket != null || _pmtPid <= 0);
      final shouldCut = (hasTables &&
              segBytes > 64 * 1024 &&
              ((elapsedMs >= _minSegmentMs && isRandomAccess) ||
                  elapsedMs >= _maxSegmentMs ||
                  segBytes >= _maxSegmentBytes));

      if (shouldCut) {
        _flushSegment(elapsedMs);
      }

      if (_currentSegment.isEmpty) {
        if (_patPacket != null && pid != 0x0000) {
          _currentSegment.add(_patPacket!);
        }
        if (_pmtPacket != null && pid != _pmtPid) {
          _currentSegment.add(_pmtPacket!);
        }
      }

      _currentSegment.add(Uint8List.sublistView(data, offset, offset + _packetSize));
      offset += _packetSize;
    }

    if (offset < len) {
      _pendingRemainder.addAll(Uint8List.sublistView(data, offset, len));
    }
  }

  bool _hasVideoKeyframeStart(Uint8List data, int offset, int afc) {
    var pos = offset + 4;
    if (afc == 3) {
      pos += 1 + data[offset + 4];
    }
    final end = offset + _packetSize;
    if (pos + 9 >= end) return false;
    // Check PES start code 00 00 01 and video stream ID (0xE0..0xEF)
    if (data[pos] != 0x00 || data[pos + 1] != 0x00 || data[pos + 2] != 0x01) {
      return false;
    }
    final streamId = data[pos + 3];
    if (streamId < 0xE0 || streamId > 0xEF) return false;
    final pesHeaderLen = data[pos + 8];
    var p = pos + 9 + pesHeaderLen;
    while (p + 4 < end) {
      if (data[p] == 0x00 && data[p + 1] == 0x00) {
        int nalPos = -1;
        if (data[p + 2] == 0x01) {
          nalPos = p + 3;
        } else if (p + 4 < end && data[p + 2] == 0x00 && data[p + 3] == 0x01) {
          nalPos = p + 4;
        }
        if (nalPos > 0 && nalPos < end) {
          final b = data[nalPos];
          final h264Type = b & 0x1F;
          final hevcType = (b >> 1) & 0x3F;
          // H.264 IDR (5) or SPS (7), or HEVC IDR (19, 20) / CRA (21) / VPS (32) / SPS (33)
          if (h264Type == 5 ||
              h264Type == 7 ||
              hevcType == 19 ||
              hevcType == 20 ||
              hevcType == 21 ||
              hevcType == 32 ||
              hevcType == 33) {
            return true;
          }
          p = nalPos + 1;
          continue;
        }
      }
      p++;
    }
    return false;
  }

  void _extractPmtPid(Uint8List data, int offset, bool pusi, int afc) {
    if (!pusi || (afc != 1 && afc != 3)) return;
    var pos = offset + 4;
    if (afc == 3) {
      pos += 1 + data[offset + 4];
    }
    if (pos >= offset + _packetSize) return;
    // Pointer field
    pos += 1 + data[pos];
    // PAT header is 8 bytes; program loop starts at pos + 8
    final progStart = pos + 8;
    if (progStart + 4 > offset + _packetSize) return;
    final tableId = data[pos];
    if (tableId != 0x00) return;
    final sectionLength = ((data[pos + 1] & 0x0F) << 8) | data[pos + 2];
    final loopEnd = (pos + 3 + sectionLength - 4).clamp(progStart, offset + _packetSize);
    for (var p = progStart; p + 4 <= loopEnd; p += 4) {
      final progNum = (data[p] << 8) | data[p + 1];
      if (progNum != 0) {
        _pmtPid = ((data[p + 2] & 0x1F) << 8) | data[p + 3];
        return;
      }
    }
  }

  void _flushSegment(int elapsedMs) {
    final bytes = _currentSegment.takeBytes();
    if (bytes.length < _packetSize * 8) return;
    final dur = (elapsedMs / 1000.0).clamp(1.2, 4.0);
    _segments.add(
      _TsSegment(
        sequence: _nextSequence++,
        durationSec: dur,
        bytes: bytes,
      ),
    );
    while (_segments.length > _maxWindowSegments) {
      _segments.removeAt(0);
    }
    _segmentStart = DateTime.now();
    if (!_firstSegmentReady.isCompleted) {
      _firstSegmentReady.complete();
    }
  }

  void dispose() {
    _disposed = true;
    _client?.close(force: true);
    _client = null;
    _segments.clear();
    if (!_firstSegmentReady.isCompleted) {
      _firstSegmentReady.complete();
    }
  }
}
