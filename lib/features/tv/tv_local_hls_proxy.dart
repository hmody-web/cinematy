import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'tv_hevc_fmp4_muxer.dart';

/// Local loopback HTTP server (127.0.0.1) that bridges Xtream IPTV streams
/// (.m3u8 with redirects/custom User-Agent OR raw continuous .ts streams,
/// including HEVC/H.265 4K streams transmuxed on-the-fly into Apple-compliant
/// fMP4 `init.mp4` + `.m4s`) into clean HLS playlists for native iOS AVPlayer + PiP.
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

  // Active live MPEG-TS -> HLS (TS or fMP4 for HEVC) session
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

  /// Stops any currently active upstream TS stream.
  void stopActiveSession() {
    _tsSession?.dispose();
    _tsSession = null;
    _hlsSessionId = null;
    _hlsMasterUrl = null;
  }

  /// Returns true if a channel name hints at HEVC / H.265 / 4K streams, which
  /// Apple AVPlayer rejects inside MPEG-TS and requires packaged as fMP4.
  static bool isLikelyHevcChannelName(String name) {
    final upper = name.toUpperCase();
    return upper.contains('4K') ||
        upper.contains('UHD') ||
        upper.contains('HEVC') ||
        upper.contains('H265') ||
        upper.contains('H.265') ||
        upper.contains('(G)');
  }

  /// Prepares a local `http://127.0.0.1:<port>/...m3u8` URL for AVPlayer.
  ///
  /// When [preferTransmuxTs] is true (e.g. for 4K/HEVC channels or after an
  /// audio-only retry), bypasses raw `.m3u8` passthrough and feeds `primaryTsUrl`
  /// into `_TsLiveSession`, which detects HEVC (`stream_type == 0x24`) and
  /// transmuxes it live into Apple-compliant fMP4 (`init.mp4` + `.m4s`).
  Future<String> prepareStream({
    required String primaryTsUrl,
    required String hlsUrl,
    Map<String, String> headers = const {},
    bool preferTransmuxTs = false,
  }) async {
    await _ensureStarted();
    stopActiveSession();

    final sid = 's${++_sessionCounter}_${DateTime.now().millisecondsSinceEpoch}';
    _activeHeaders = Map<String, String>.from(headers);
    final port = _port!;

    // 1. Probe upstream HLS (.m3u8) first unless TS->fMP4 transmux is preferred
    if (!preferTransmuxTs && hlsUrl.trim().isNotEmpty) {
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

    // 2. Live MPEG-TS -> HLS segmenter (auto-switches to fMP4 on HEVC PMT 0x24)
    final tsUrl = primaryTsUrl.trim().isNotEmpty ? primaryTsUrl : hlsUrl;
    final session = _TsLiveSession(
      id: sid,
      upstreamUrl: tsUrl,
      headers: _activeHeaders,
    );
    _tsSession = session;
    session.start();

    await session.waitForFirstSegment(timeout: const Duration(seconds: 7));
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
        await session.waitForFirstSegment(timeout: const Duration(seconds: 5));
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

    if (file == 'init.mp4') {
      final initBytes = session.initSegment;
      if (initBytes == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
      req.response.headers.contentLength = initBytes.length;
      req.response.add(initBytes);
      await req.response.close();
      return;
    }

    if (file.startsWith('seg_') &&
        (file.endsWith('.ts') || file.endsWith('.m4s'))) {
      final isM4s = file.endsWith('.m4s');
      final idStr = file.substring(4, file.length - (isM4s ? 4 : 3));
      final seq = int.tryParse(idStr);
      final seg = seq == null ? null : session.getSegment(seq);
      if (seg == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        isM4s ? 'video/iso.segment' : 'video/mp2t',
      );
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
              : lower.endsWith('.m4s')
                  ? 'video/iso.segment'
                  : lower.endsWith('.mp4')
                      ? 'video/mp4'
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

class _LiveSegment {
  const _LiveSegment({
    required this.sequence,
    required this.durationSec,
    required this.bytes,
    required this.isFmp4,
  });
  final int sequence;
  final double durationSec;
  final Uint8List bytes;
  final bool isFmp4;
}

/// Continuously reads a live MPEG-TS HTTP stream:
/// - For H.264 streams: slices clean keyframe-aligned `.ts` HLS segments.
/// - For HEVC (H.265, PMT stream_type 0x24) streams (such as 4K / HEVC channels):
///   demuxes PES packets and transmuxes them live into Apple-compliant fMP4
///   (`init.mp4` + `.m4s` with `#EXT-X-VERSION:7`) so AVPlayer renders full
///   4K/HEVC video + audio natively with PiP!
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
  final List<_LiveSegment> _segments = <_LiveSegment>[];
  final Completer<void> _firstSegmentReady = Completer<void>();

  Uint8List? _patPacket;
  Uint8List? _pmtPacket;
  int _pmtPid = -1;

  // Codec detection from PMT
  bool _pmtParsed = false;
  bool _isHevc = false;
  int _hevcVideoPid = -1;
  int _aacAudioPid = -1;

  // Standard TS segmenter state
  final List<int> _pendingRemainder = <int>[];
  final BytesBuilder _currentSegment = BytesBuilder(copy: false);
  DateTime _segmentStart = DateTime.now();

  // HEVC -> fMP4 demuxer & muxer state
  final TvHevcFmp4Muxer _hevcMuxer = TvHevcFmp4Muxer();
  final BytesBuilder _videoPesBuffer = BytesBuilder(copy: false);
  final BytesBuilder _audioPesBuffer = BytesBuilder(copy: false);
  final List<HevcSample> _fmp4VideoSamples = <HevcSample>[];
  final List<AacSample> _fmp4AudioSamples = <AacSample>[];
  int _lastVideoPts90k = 0;
  int _lastAudioPts90k = 0;

  bool get hasSegments => _segments.isNotEmpty;
  Uint8List? get initSegment => _isHevc ? _hevcMuxer.initSegment : null;

  void start() {
    unawaited(_pumpLoop());
  }

  Future<void> waitForFirstSegment({required Duration timeout}) async {
    if (_segments.isNotEmpty || _firstSegmentReady.isCompleted) return;
    try {
      await _firstSegmentReady.future.timeout(timeout);
    } catch (_) {}
  }

  _LiveSegment? getSegment(int seq) {
    for (final s in _segments) {
      if (s.sequence == seq) return s;
    }
    return null;
  }

  String? buildPlaylist() {
    if (_segments.isEmpty) return null;
    final useFmp4 = _isHevc && _hevcMuxer.initSegment != null;
    final matching = _segments.where((s) => s.isFmp4 == useFmp4).toList();
    if (matching.isEmpty) return null;

    final window = matching.length > 4
        ? matching.sublist(matching.length - 4)
        : matching;
    var maxDur = 3;
    for (final s in window) {
      final d = s.durationSec.ceil();
      if (d > maxDur) maxDur = d;
    }

    final buf = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:${useFmp4 ? 7 : 3}')
      ..writeln('#EXT-X-TARGETDURATION:$maxDur')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:${window.first.sequence}');
    if (useFmp4) {
      buf.writeln('#EXT-X-MAP:URI="init.mp4"');
    }
    for (final s in window) {
      buf.writeln('#EXTINF:${s.durationSec.toStringAsFixed(3)},');
      buf.writeln('seg_${s.sequence}.${useFmp4 ? 'm4s' : 'ts'}');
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

      // Capture PAT (PID 0) and derive PMT PID
      if (pid == 0x0000) {
        _patPacket =
            Uint8List.fromList(data.sublist(offset, offset + _packetSize));
        _extractPmtPid(data, offset, pusi, afc);
      } else if (_pmtPid > 0 && pid == _pmtPid) {
        _pmtPacket =
            Uint8List.fromList(data.sublist(offset, offset + _packetSize));
        if (!_pmtParsed) {
          _parsePmtStreams(data, offset, pusi, afc);
        }
      }

      if (_isHevc) {
        _ingestHevcTsPacket(data, offset, pid, pusi, afc);
        offset += _packetSize;
        continue;
      }

      var isRandomAccess = false;
      if ((afc == 2 || afc == 3) && data[offset + 4] > 0) {
        isRandomAccess = (data[offset + 5] & 0x40) != 0;
      }
      if (!isRandomAccess &&
          pusi &&
          pid != 0x0000 &&
          pid != _pmtPid &&
          (afc == 1 || afc == 3)) {
        isRandomAccess = _hasVideoKeyframeStart(data, offset, afc);
      }

      final elapsedMs = DateTime.now().difference(_segmentStart).inMilliseconds;
      final segBytes = _currentSegment.length;
      final hasTables =
          _patPacket != null && (_pmtPacket != null || _pmtPid <= 0);
      final shouldCut = hasTables &&
          segBytes > 64 * 1024 &&
          ((elapsedMs >= _minSegmentMs && isRandomAccess) ||
              elapsedMs >= _maxSegmentMs ||
              segBytes >= _maxSegmentBytes);

      if (shouldCut) {
        _flushTsSegment(elapsedMs);
      }

      if (_currentSegment.isEmpty) {
        if (_patPacket != null && pid != 0x0000) {
          _currentSegment.add(_patPacket!);
        }
        if (_pmtPacket != null && pid != _pmtPid) {
          _currentSegment.add(_pmtPacket!);
        }
      }

      _currentSegment
          .add(Uint8List.sublistView(data, offset, offset + _packetSize));
      offset += _packetSize;
    }

    if (offset < len) {
      _pendingRemainder.addAll(Uint8List.sublistView(data, offset, len));
    }
  }

  /// Parses PMT elementary stream table to detect HEVC (0x24) and AAC (0x0F).
  void _parsePmtStreams(Uint8List data, int offset, bool pusi, int afc) {
    if (!pusi || (afc != 1 && afc != 3)) return;
    var pos = offset + 4;
    if (afc == 3) {
      pos += 1 + data[offset + 4];
    }
    final end = offset + _packetSize;
    if (pos >= end) return;
    pos += 1 + data[pos]; // pointer field
    if (pos + 12 > end) return;
    if (data[pos] != 0x02) return; // table_id 0x02 = PMT

    final sectionLength = ((data[pos + 1] & 0x0F) << 8) | data[pos + 2];
    final programInfoLen = ((data[pos + 10] & 0x0F) << 8) | data[pos + 11];
    final sectionEnd = (pos + 3 + sectionLength - 4).clamp(pos + 12, end);

    var p = pos + 12 + programInfoLen;
    while (p + 5 <= sectionEnd) {
      final streamType = data[p];
      final esPid = ((data[p + 1] & 0x1F) << 8) | data[p + 2];
      final esInfoLen = ((data[p + 3] & 0x0F) << 8) | data[p + 4];

      if (streamType == 0x24) {
        // ITU-T Rec. H.265 / HEVC
        _isHevc = true;
        _hevcVideoPid = esPid;
      } else if (streamType == 0x0F && _aacAudioPid < 0) {
        // ISO/IEC 13818-7 ADTS AAC
        _aacAudioPid = esPid;
      }
      p += 5 + esInfoLen;
    }

    _pmtParsed = true;
    if (_isHevc) {
      // Clear any partial raw TS buffer collected before PMT arrived
      _currentSegment.clear();
      _segments.clear();
      _segmentStart = DateTime.now();
    }
  }

  /// Demuxes HEVC video & AAC audio PES packets from MPEG-TS and muxes fMP4.
  void _ingestHevcTsPacket(
    Uint8List data,
    int offset,
    int pid,
    bool pusi,
    int afc,
  ) {
    if (pid != _hevcVideoPid && pid != _aacAudioPid) return;
    if (afc != 1 && afc != 3) return;

    var payloadStart = offset + 4;
    if (afc == 3) {
      payloadStart += 1 + data[offset + 4];
    }
    final end = offset + _packetSize;
    if (payloadStart >= end) return;

    final payloadSlice = Uint8List.sublistView(data, payloadStart, end);

    if (pid == _hevcVideoPid) {
      if (pusi && _videoPesBuffer.isNotEmpty) {
        _flushVideoPes();
      }
      _videoPesBuffer.add(payloadSlice);
    } else if (pid == _aacAudioPid) {
      if (pusi && _audioPesBuffer.isNotEmpty) {
        _flushAudioPes();
      }
      _audioPesBuffer.add(payloadSlice);
    }
  }

  void _flushVideoPes() {
    final pes = _videoPesBuffer.takeBytes();
    final parsed = _parsePesPacket(pes, fallbackPts90k: _lastVideoPts90k + 3600);
    if (parsed == null) return;
    _lastVideoPts90k = parsed.pts90k;

    final sample = _hevcMuxer.processVideoAccessUnit(
      parsed.payload,
      parsed.pts90k,
      parsed.dts90k,
    );
    if (sample == null) return;

    final elapsedMs = DateTime.now().difference(_segmentStart).inMilliseconds;
    final shouldCut = _hevcMuxer.isReady &&
        _fmp4VideoSamples.isNotEmpty &&
        ((sample.isKeyframe && elapsedMs >= _minSegmentMs) ||
            elapsedMs >= _maxSegmentMs);

    if (shouldCut) {
      _flushFmp4Segment(elapsedMs);
    }

    // Ensure the very first sample of a brand-new stream starts on a keyframe
    // once VPS/SPS/PPS are ready so AVPlayer decodes frame 0 cleanly.
    if (_segments.isEmpty && _fmp4VideoSamples.isEmpty && !sample.isKeyframe) {
      return;
    }

    _fmp4VideoSamples.add(sample);
  }

  void _flushAudioPes() {
    final pes = _audioPesBuffer.takeBytes();
    final parsed = _parsePesPacket(pes, fallbackPts90k: _lastAudioPts90k + 1920);
    if (parsed == null) return;
    _lastAudioPts90k = parsed.pts90k;

    final samples = _hevcMuxer.processAudioPayload(
      parsed.payload,
      parsed.pts90k,
    );
    if (samples.isNotEmpty && _fmp4VideoSamples.isNotEmpty) {
      _fmp4AudioSamples.addAll(samples);
    }
  }

  void _flushFmp4Segment(int elapsedMs) {
    if (!_hevcMuxer.isReady || _fmp4VideoSamples.isEmpty) return;

    final videoList = List<HevcSample>.from(_fmp4VideoSamples);
    final audioList = List<AacSample>.from(_fmp4AudioSamples);
    _fmp4VideoSamples.clear();
    _fmp4AudioSamples.clear();

    final seq = _nextSequence++;
    final bytes = _hevcMuxer.buildMediaSegment(
      sequenceNumber: seq,
      videoSamples: videoList,
      audioSamples: audioList,
    );

    double dur = elapsedMs / 1000.0;
    if (videoList.length >= 2) {
      final span90k = videoList.last.dts90k - videoList.first.dts90k;
      if (span90k > 9000 && span90k < 90000 * 10) {
        dur = span90k / 90000.0;
      }
    }
    dur = dur.clamp(1.0, 4.5);

    _segments.add(
      _LiveSegment(
        sequence: seq,
        durationSec: dur,
        bytes: bytes,
        isFmp4: true,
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

  static _ParsedPes? _parsePesPacket(
    Uint8List pes, {
    required int fallbackPts90k,
  }) {
    if (pes.length < 9) return null;
    if (pes[0] != 0x00 || pes[1] != 0x00 || pes[2] != 0x01) return null;
    final ptsDtsFlags = (pes[7] >> 6) & 0x03;
    final headerDataLen = pes[8];
    final payloadOffset = 9 + headerDataLen;
    if (payloadOffset >= pes.length) return null;

    var pts = fallbackPts90k;
    var dts = fallbackPts90k;

    if (ptsDtsFlags == 2 && pes.length >= 14) {
      pts = _readPts33(pes, 9);
      dts = pts;
    } else if (ptsDtsFlags == 3 && pes.length >= 19) {
      pts = _readPts33(pes, 9);
      dts = _readPts33(pes, 14);
    }

    return _ParsedPes(
      payload: Uint8List.sublistView(pes, payloadOffset),
      pts90k: pts,
      dts90k: dts,
    );
  }

  static int _readPts33(Uint8List b, int o) {
    final p0 = (b[o] & 0x0E) << 29;
    final p1 = b[o + 1] << 22;
    final p2 = (b[o + 2] & 0xFE) << 14;
    final p3 = b[o + 3] << 7;
    final p4 = (b[o + 4] >> 1) & 0x7F;
    return p0 | p1 | p2 | p3 | p4;
  }

  bool _hasVideoKeyframeStart(Uint8List data, int offset, int afc) {
    var pos = offset + 4;
    if (afc == 3) {
      pos += 1 + data[offset + 4];
    }
    final end = offset + _packetSize;
    if (pos + 9 >= end) return false;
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
        } else if (p + 4 < end &&
            data[p + 2] == 0x00 &&
            data[p + 3] == 0x01) {
          nalPos = p + 4;
        }
        if (nalPos > 0 && nalPos < end) {
          final b = data[nalPos];
          final h264Type = b & 0x1F;
          final hevcType = (b >> 1) & 0x3F;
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
    pos += 1 + data[pos];
    final progStart = pos + 8;
    if (progStart + 4 > offset + _packetSize) return;
    final tableId = data[pos];
    if (tableId != 0x00) return;
    final sectionLength = ((data[pos + 1] & 0x0F) << 8) | data[pos + 2];
    final loopEnd =
        (pos + 3 + sectionLength - 4).clamp(progStart, offset + _packetSize);
    for (var p = progStart; p + 4 <= loopEnd; p += 4) {
      final progNum = (data[p] << 8) | data[p + 1];
      if (progNum != 0) {
        _pmtPid = ((data[p + 2] & 0x1F) << 8) | data[p + 3];
        return;
      }
    }
  }

  void _flushTsSegment(int elapsedMs) {
    final bytes = _currentSegment.takeBytes();
    if (bytes.length < _packetSize * 8) return;
    final dur = (elapsedMs / 1000.0).clamp(1.2, 4.0);
    _segments.add(
      _LiveSegment(
        sequence: _nextSequence++,
        durationSec: dur,
        bytes: bytes,
        isFmp4: false,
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
    _videoPesBuffer.clear();
    _audioPesBuffer.clear();
    _fmp4VideoSamples.clear();
    _fmp4AudioSamples.clear();
    if (!_firstSegmentReady.isCompleted) {
      _firstSegmentReady.complete();
    }
  }
}

class _ParsedPes {
  const _ParsedPes({
    required this.payload,
    required this.pts90k,
    required this.dts90k,
  });
  final Uint8List payload;
  final int pts90k;
  final int dts90k;
}
