import 'dart:typed_data';

/// Pure-Dart ISO BMFF (fMP4 / CMAF) muxer for HEVC (H.265 `hvc1`) + AAC (`mp4a`).
///
/// Apple's AVPlayer strictly rejects HEVC inside MPEG-TS (`.ts`) HLS segments
/// (playing audio only with a black video surface), and requires HEVC to be
/// packaged in fragmented MP4 (`init.mp4` + `.m4s`) with `#EXT-X-VERSION:7`
/// and `#EXT-X-MAP:URI="init.mp4"`.
class TvHevcFmp4Muxer {
  TvHevcFmp4Muxer();

  Uint8List? _vps;
  Uint8List? _sps;
  Uint8List? _pps;
  int _width = 1920;
  int _height = 1080;

  // HEVC profile/tier/level bytes extracted from SPS (defaults: Main 10 L5.1)
  int _profileSpace = 0;
  int _tierFlag = 0;
  int _profileIdc = 2;
  int _profileCompatibilityFlags = 0x20000000;
  final Uint8List _constraintIndicatorFlags =
      Uint8List.fromList([0xB0, 0x00, 0x00, 0x00, 0x00, 0x00]);
  int _levelIdc = 153;

  // AAC AudioSpecificConfig (2 bytes, default AAC-LC 48kHz stereo = 0x11 0x90)
  int _audioSampleRate = 48000;
  int _audioChannels = 2;
  Uint8List _audioSpecificConfig = Uint8List.fromList([0x11, 0x90]);
  bool _hasAudioConfig = false;

  Uint8List? _initSegment;

  bool get isReady => _vps != null && _sps != null && _pps != null;

  Uint8List? get initSegment {
    if (!isReady) return null;
    _initSegment ??= _buildInitSegment();
    return _initSegment;
  }

  /// Parses an Annex-B HEVC access unit, captures VPS/SPS/PPS, and returns
  /// length-prefixed HVCC sample bytes + whether this AU contains a keyframe.
  HevcSample? processVideoAccessUnit(Uint8List annexB, int pts90k, int dts90k) {
    final nalus = _splitAnnexBNalus(annexB);
    if (nalus.isEmpty) return null;

    final sampleBuilder = BytesBuilder(copy: false);
    var isKeyframe = false;
    var hasVcl = false;

    for (final nalu in nalus) {
      if (nalu.length < 2) continue;
      final nalType = (nalu[0] >> 1) & 0x3F;

      if (nalType == 32) {
        // VPS
        if (_vps == null) {
          _vps = Uint8List.fromList(nalu);
          _initSegment = null;
        }
        continue;
      }
      if (nalType == 33) {
        // SPS
        if (_sps == null) {
          _sps = Uint8List.fromList(nalu);
          _parseHevcSps(nalu);
          _initSegment = null;
        }
        continue;
      }
      if (nalType == 34) {
        // PPS
        if (_pps == null) {
          _pps = Uint8List.fromList(nalu);
          _initSegment = null;
        }
        continue;
      }
      if (nalType == 35 || nalType == 39 || nalType == 40) {
        // AUD / SEI — optional, skip AUD
        if (nalType == 35) continue;
      }

      // VCL NAL units: 0..31; IRAP keyframes: 16..21 (BLA/IDR/CRA)
      if (nalType <= 31) {
        hasVcl = true;
        if (nalType >= 16 && nalType <= 21) {
          isKeyframe = true;
        }
      }

      // Write 4-byte big-endian NALU length + NALU payload
      final len = nalu.length;
      sampleBuilder.addByte((len >> 24) & 0xFF);
      sampleBuilder.addByte((len >> 16) & 0xFF);
      sampleBuilder.addByte((len >> 8) & 0xFF);
      sampleBuilder.addByte(len & 0xFF);
      sampleBuilder.add(nalu);
    }

    if (!hasVcl || sampleBuilder.isEmpty) return null;
    return HevcSample(
      bytes: sampleBuilder.takeBytes(),
      pts90k: pts90k,
      dts90k: dts90k,
      isKeyframe: isKeyframe,
    );
  }

  /// Parses ADTS-framed AAC payload into raw AAC access units with timestamps.
  List<AacSample> processAudioPayload(Uint8List payload, int basePts90k) {
    final samples = <AacSample>[];
    var pos = 0;
    final len = payload.length;
    var frameIndex = 0;

    while (pos + 7 <= len) {
      // ADTS syncword 0xFFF
      if (payload[pos] != 0xFF || (payload[pos + 1] & 0xF0) != 0xF0) {
        pos++;
        continue;
      }
      final protectionAbsent = (payload[pos + 1] & 0x01) != 0;
      final profile = ((payload[pos + 2] >> 6) & 0x03) + 1; // 2 = AAC-LC
      final freqIdx = (payload[pos + 2] >> 2) & 0x0F;
      final chanCfg =
          ((payload[pos + 2] & 0x01) << 2) | ((payload[pos + 3] >> 6) & 0x03);
      final frameLen = ((payload[pos + 3] & 0x03) << 11) |
          (payload[pos + 4] << 3) |
          ((payload[pos + 5] >> 5) & 0x07);

      final headerLen = protectionAbsent ? 7 : 9;
      if (frameLen <= headerLen || pos + frameLen > len) break;

      if (!_hasAudioConfig && freqIdx < _adtsSampleRates.length) {
        _hasAudioConfig = true;
        _audioSampleRate = _adtsSampleRates[freqIdx];
        _audioChannels = chanCfg > 0 ? chanCfg : 2;
        final b0 = ((profile & 0x1F) << 3) | ((freqIdx >> 1) & 0x07);
        final b1 = ((freqIdx & 0x01) << 7) | ((_audioChannels & 0x0F) << 3);
        _audioSpecificConfig = Uint8List.fromList([b0, b1]);
        _initSegment = null;
      }

      final frameDuration90k =
          (1024 * 90000 / _audioSampleRate).round();
      final rawAac =
          Uint8List.fromList(payload.sublist(pos + headerLen, pos + frameLen));
      samples.add(
        AacSample(
          bytes: rawAac,
          pts90k: basePts90k + (frameIndex * frameDuration90k),
          durationSamples: 1024,
        ),
      );
      frameIndex++;
      pos += frameLen;
    }

    return samples;
  }

  /// Builds a media fragment (`moof` + `mdat`, `.m4s`) for the given samples.
  Uint8List buildMediaSegment({
    required int sequenceNumber,
    required List<HevcSample> videoSamples,
    required List<AacSample> audioSamples,
  }) {
    final hasVideo = videoSamples.isNotEmpty;
    final hasAudio = audioSamples.isNotEmpty;

    final videoMdat = BytesBuilder(copy: false);
    for (final s in videoSamples) {
      videoMdat.add(s.bytes);
    }
    final videoBytes = videoMdat.takeBytes();

    final audioMdat = BytesBuilder(copy: false);
    for (final s in audioSamples) {
      audioMdat.add(s.bytes);
    }
    final audioBytes = audioMdat.takeBytes();

    // First pass with dummy offsets to compute exact moof size
    Uint8List buildMoof(int videoDataOffset, int audioDataOffset) {
      final children = <Uint8List>[
        _mfhd(sequenceNumber),
        if (hasVideo)
          _videoTraf(
            samples: videoSamples,
            dataOffset: videoDataOffset,
          ),
        if (hasAudio)
          _audioTraf(
            samples: audioSamples,
            dataOffset: audioDataOffset,
          ),
      ];
      return _box('moof', _concat(children));
    }

    final dummyMoof = buildMoof(0, 0);
    final mdatHeaderSize = 8;
    final videoOffset = dummyMoof.length + mdatHeaderSize;
    final audioOffset = videoOffset + videoBytes.length;

    final realMoof = buildMoof(videoOffset, audioOffset);
    final mdatPayload = _concat([videoBytes, audioBytes]);
    final mdat = _box('mdat', mdatPayload);

    return _concat([realMoof, mdat]);
  }

  Uint8List _buildInitSegment() {
    final ftyp = _box(
      'ftyp',
      _concat([
        _ascii('isom'),
        _u32(0x00000200),
        _ascii('isom'),
        _ascii('iso6'),
        _ascii('cmfc'),
        _ascii('mp41'),
      ]),
    );

    final mvhd = _fullBox(
      'mvhd',
      0,
      0,
      _concat([
        _u32(0), // creation_time
        _u32(0), // modification_time
        _u32(90000), // timescale
        _u32(0), // duration (live)
        _u32(0x00010000), // rate 1.0
        _u16(0x0100), // volume 1.0
        Uint8List(10), // reserved
        _identityMatrix(),
        Uint8List(24), // pre_defined
        _u32(3), // next_track_ID
      ]),
    );

    final videoTrak = _buildVideoTrak();
    final audioTrak = _buildAudioTrak();

    final mvex = _box(
      'mvex',
      _concat([
        _trex(1),
        _trex(2),
      ]),
    );

    final moov = _box('moov', _concat([mvhd, videoTrak, audioTrak, mvex]));
    return _concat([ftyp, moov]);
  }

  Uint8List _buildVideoTrak() {
    final tkhd = _fullBox(
      'tkhd',
      0,
      0x000003,
      _concat([
        _u32(0),
        _u32(0),
        _u32(1), // track_ID = 1
        _u32(0),
        _u32(0), // duration
        Uint8List(8),
        _u16(0),
        _u16(0),
        _u16(0),
        _u16(0),
        _identityMatrix(),
        _u32(_width << 16),
        _u32(_height << 16),
      ]),
    );

    final mdhd = _fullBox(
      'mdhd',
      0,
      0,
      _concat([
        _u32(0),
        _u32(0),
        _u32(90000), // timescale = 90kHz (matches MPEG-TS)
        _u32(0),
        _u16(0x55C4), // und
        _u16(0),
      ]),
    );

    final hdlr = _fullBox(
      'hdlr',
      0,
      0,
      _concat([
        _u32(0),
        _ascii('vide'),
        Uint8List(12),
        Uint8List.fromList([..._ascii('VideoHandler'), 0]),
      ]),
    );

    final vmhd = _fullBox('vmhd', 0, 1, Uint8List(8));
    final dinf = _dinf();

    final hvcC = _buildHvcC();
    final hvc1 = _box(
      'hvc1',
      _concat([
        Uint8List(6), // reserved
        _u16(1), // data_reference_index
        Uint8List(16), // pre_defined + reserved
        _u16(_width),
        _u16(_height),
        _u32(0x00480000), // horizresolution 72 dpi
        _u32(0x00480000), // vertresolution 72 dpi
        _u32(0),
        _u16(1), // frame_count
        Uint8List(32), // compressorname
        _u16(0x0018), // depth 24
        _u16(0xFFFF), // pre_defined = -1
        hvcC,
      ]),
    );

    final stsd = _fullBox('stsd', 0, 0, _concat([_u32(1), hvc1]));
    final stbl = _box(
      'stbl',
      _concat([
        stsd,
        _fullBox('stts', 0, 0, _u32(0)),
        _fullBox('stsc', 0, 0, _u32(0)),
        _fullBox('stsz', 0, 0, _concat([_u32(0), _u32(0)])),
        _fullBox('stco', 0, 0, _u32(0)),
      ]),
    );

    final minf = _box('minf', _concat([vmhd, dinf, stbl]));
    final mdia = _box('mdia', _concat([mdhd, hdlr, minf]));
    return _box('trak', _concat([tkhd, mdia]));
  }

  Uint8List _buildHvcC() {
    final vps = _vps!;
    final sps = _sps!;
    final pps = _pps!;

    final b = BytesBuilder(copy: false)
      ..addByte(1) // configurationVersion = 1
      ..addByte(
        ((_profileSpace & 0x03) << 6) |
            ((_tierFlag & 0x01) << 5) |
            (_profileIdc & 0x1F),
      )
      ..add(_u32(_profileCompatibilityFlags))
      ..add(_constraintIndicatorFlags)
      ..addByte(_levelIdc & 0xFF)
      ..add(_u16(0xF000)) // min_spatial_segmentation_idc
      ..addByte(0xFC) // parallelismType
      ..addByte(0xFD) // chromaFormat = 1 (4:2:0)
      ..addByte(0xF8) // bitDepthLumaMinus8 = 0
      ..addByte(0xF8) // bitDepthChromaMinus8 = 0
      ..add(_u16(0)) // avgFrameRate
      ..addByte(0x0F) // constantFrameRate=0, numTemporalLayers=1, temporalIdNested=1, lengthSizeMinusOne=3 (4 bytes)
      ..addByte(3); // numOfArrays = 3 (VPS, SPS, PPS)

    void addArray(int nalType, Uint8List nalu) {
      b
        ..addByte(0x80 | (nalType & 0x3F)) // array_completeness=1
        ..add(_u16(1))
        ..add(_u16(nalu.length))
        ..add(nalu);
    }

    addArray(32, vps);
    addArray(33, sps);
    addArray(34, pps);

    return _box('hvcC', b.takeBytes());
  }

  Uint8List _buildAudioTrak() {
    final tkhd = _fullBox(
      'tkhd',
      0,
      0x000003,
      _concat([
        _u32(0),
        _u32(0),
        _u32(2), // track_ID = 2
        _u32(0),
        _u32(0),
        Uint8List(8),
        _u16(0),
        _u16(0),
        _u16(0x0100), // volume = 1.0
        _u16(0),
        _identityMatrix(),
        _u32(0),
        _u32(0),
      ]),
    );

    final mdhd = _fullBox(
      'mdhd',
      0,
      0,
      _concat([
        _u32(0),
        _u32(0),
        _u32(_audioSampleRate),
        _u32(0),
        _u16(0x55C4),
        _u16(0),
      ]),
    );

    final hdlr = _fullBox(
      'hdlr',
      0,
      0,
      _concat([
        _u32(0),
        _ascii('soun'),
        Uint8List(12),
        Uint8List.fromList([..._ascii('SoundHandler'), 0]),
      ]),
    );

    final smhd = _fullBox('smhd', 0, 0, Uint8List(4));
    final dinf = _dinf();

    final asc = _audioSpecificConfig;
    final esdsPayload = BytesBuilder(copy: false)
      ..addByte(0x03) // ES_DescrTag
      ..addByte(23 + asc.length)
      ..add(_u16(2)) // ES_ID
      ..addByte(0x00)
      ..addByte(0x04) // DecoderConfigDescrTag
      ..addByte(15 + asc.length)
      ..addByte(0x40) // MPEG-4 Audio
      ..addByte(0x15) // AudioStream
      ..add(Uint8List.fromList([0x00, 0x00, 0x00])) // bufferSizeDB
      ..add(_u32(128000)) // maxBitrate
      ..add(_u32(128000)) // avgBitrate
      ..addByte(0x05) // DecSpecificInfoTag
      ..addByte(asc.length)
      ..add(asc)
      ..addByte(0x06) // SLConfigDescrTag
      ..addByte(1)
      ..addByte(0x02);

    final esds = _fullBox('esds', 0, 0, esdsPayload.takeBytes());
    final mp4a = _box(
      'mp4a',
      _concat([
        Uint8List(6),
        _u16(1),
        Uint8List(8),
        _u16(_audioChannels),
        _u16(16), // sampleSize
        _u16(0),
        _u16(0),
        _u32(_audioSampleRate << 16),
        esds,
      ]),
    );

    final stsd = _fullBox('stsd', 0, 0, _concat([_u32(1), mp4a]));
    final stbl = _box(
      'stbl',
      _concat([
        stsd,
        _fullBox('stts', 0, 0, _u32(0)),
        _fullBox('stsc', 0, 0, _u32(0)),
        _fullBox('stsz', 0, 0, _concat([_u32(0), _u32(0)])),
        _fullBox('stco', 0, 0, _u32(0)),
      ]),
    );

    final minf = _box('minf', _concat([smhd, dinf, stbl]));
    final mdia = _box('mdia', _concat([mdhd, hdlr, minf]));
    return _box('trak', _concat([tkhd, mdia]));
  }

  Uint8List _mfhd(int seq) => _fullBox('mfhd', 0, 0, _u32(seq));

  Uint8List _videoTraf({
    required List<HevcSample> samples,
    required int dataOffset,
  }) {
    final tfhd = _fullBox('tfhd', 0, 0x020000, _u32(1)); // default-base-is-moof
    final baseDecodeTime = samples.first.dts90k;
    final tfdt = _fullBox('tfdt', 1, 0, _u64(baseDecodeTime));

    // trun flags: 0x000F01 = data-offset + duration + size + flags + composition-time-offset
    final trunBody = BytesBuilder(copy: false)
      ..add(_u32(samples.length))
      ..add(_i32(dataOffset));

    for (var i = 0; i < samples.length; i++) {
      final s = samples[i];
      int dur;
      if (i + 1 < samples.length) {
        dur = (samples[i + 1].dts90k - s.dts90k).clamp(900, 9000);
      } else if (i > 0) {
        dur = (s.dts90k - samples[i - 1].dts90k).clamp(900, 9000);
      } else {
        dur = 1800; // 50fps default
      }
      final flags = s.isKeyframe ? 0x02000000 : 0x01010000;
      final cto = (s.pts90k - s.dts90k).clamp(-90000, 90000);
      trunBody
        ..add(_u32(dur))
        ..add(_u32(s.bytes.length))
        ..add(_u32(flags))
        ..add(_i32(cto));
    }

    final trun = _fullBox('trun', 1, 0x000F01, trunBody.takeBytes());
    return _box('traf', _concat([tfhd, tfdt, trun]));
  }

  Uint8List _audioTraf({
    required List<AacSample> samples,
    required int dataOffset,
  }) {
    final tfhd = _fullBox('tfhd', 0, 0x020000, _u32(2));
    final baseDecodeTime =
        (samples.first.pts90k * _audioSampleRate / 90000).round();
    final tfdt = _fullBox('tfdt', 1, 0, _u64(baseDecodeTime));

    // trun flags: 0x000301 = data-offset + duration + size
    final trunBody = BytesBuilder(copy: false)
      ..add(_u32(samples.length))
      ..add(_i32(dataOffset));

    for (final s in samples) {
      trunBody
        ..add(_u32(s.durationSamples))
        ..add(_u32(s.bytes.length));
    }

    final trun = _fullBox('trun', 0, 0x000301, trunBody.takeBytes());
    return _box('traf', _concat([tfhd, tfdt, trun]));
  }

  void _parseHevcSps(Uint8List nalu) {
    // Strip 2-byte NAL header and emulation-prevention bytes (0x00 0x00 0x03)
    if (nalu.length < 16) return;
    final rbsp = <int>[];
    var zeros = 0;
    for (var i = 2; i < nalu.length; i++) {
      final b = nalu[i];
      if (zeros == 2 && b == 0x03) {
        zeros = 0;
        continue;
      }
      rbsp.add(b);
      zeros = (b == 0) ? zeros + 1 : 0;
    }
    if (rbsp.length < 14) return;
    final br = _BitReader(Uint8List.fromList(rbsp));
    try {
      br.readBits(4); // sps_video_parameter_set_id
      final maxSubLayersMinus1 = br.readBits(3);
      br.readBits(1); // sps_temporal_id_nesting_flag

      // profile_tier_level(1, maxSubLayersMinus1)
      _profileSpace = br.readBits(2);
      _tierFlag = br.readBits(1);
      _profileIdc = br.readBits(5);
      _profileCompatibilityFlags = br.readBits(32);
      for (var i = 0; i < 6; i++) {
        _constraintIndicatorFlags[i] = br.readBits(8);
      }
      _levelIdc = br.readBits(8);

      final subLayerProfilePresent = <bool>[];
      final subLayerLevelPresent = <bool>[];
      for (var i = 0; i < maxSubLayersMinus1; i++) {
        subLayerProfilePresent.add(br.readBits(1) == 1);
        subLayerLevelPresent.add(br.readBits(1) == 1);
      }
      if (maxSubLayersMinus1 > 0) {
        for (var i = maxSubLayersMinus1; i < 8; i++) {
          br.readBits(2);
        }
      }
      for (var i = 0; i < maxSubLayersMinus1; i++) {
        if (subLayerProfilePresent[i]) br.readBits(88);
        if (subLayerLevelPresent[i]) br.readBits(8);
      }

      br.readUE(); // sps_seq_parameter_set_id
      final chromaFormatIdc = br.readUE();
      if (chromaFormatIdc == 3) br.readBits(1);
      final w = br.readUE();
      final h = br.readUE();
      if (w >= 320 && w <= 7680 && h >= 180 && h <= 4320) {
        _width = w;
        _height = h;
      }
    } catch (_) {}
  }

  static List<Uint8List> _splitAnnexBNalus(Uint8List data) {
    final starts = <int>[];
    final len = data.length;
    var i = 0;
    while (i + 3 < len) {
      if (data[i] == 0x00 && data[i + 1] == 0x00) {
        if (data[i + 2] == 0x01) {
          starts.add(i + 3);
          i += 3;
          continue;
        } else if (i + 4 < len && data[i + 2] == 0x00 && data[i + 3] == 0x01) {
          starts.add(i + 4);
          i += 4;
          continue;
        }
      }
      i++;
    }
    final out = <Uint8List>[];
    for (var s = 0; s < starts.length; s++) {
      final start = starts[s];
      var end = (s + 1 < starts.length) ? starts[s + 1] - 3 : len;
      while (end > start && data[end - 1] == 0x00) {
        end--;
      }
      if (end > start) {
        out.add(Uint8List.sublistView(data, start, end));
      }
    }
    return out;
  }

  static Uint8List _trex(int trackId) => _fullBox(
        'trex',
        0,
        0,
        _concat([_u32(trackId), _u32(1), _u32(0), _u32(0), _u32(0)]),
      );

  static Uint8List _dinf() {
    final url = _fullBox('url ', 0, 1, Uint8List(0));
    final dref = _fullBox('dref', 0, 0, _concat([_u32(1), url]));
    return _box('dinf', dref);
  }

  static Uint8List _identityMatrix() => _concat([
        _u32(0x00010000),
        _u32(0),
        _u32(0),
        _u32(0),
        _u32(0x00010000),
        _u32(0),
        _u32(0),
        _u32(0),
        _u32(0x40000000),
      ]);

  static Uint8List _box(String type, Uint8List payload) {
    final size = 8 + payload.length;
    final out = Uint8List(size);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, size, Endian.big);
    for (var i = 0; i < 4; i++) {
      out[4 + i] = type.codeUnitAt(i);
    }
    out.setRange(8, size, payload);
    return out;
  }

  static Uint8List _fullBox(String type, int version, int flags, Uint8List payload) {
    final header = Uint8List(4);
    header[0] = version & 0xFF;
    header[1] = (flags >> 16) & 0xFF;
    header[2] = (flags >> 8) & 0xFF;
    header[3] = flags & 0xFF;
    return _box(type, _concat([header, payload]));
  }

  static Uint8List _ascii(String s) =>
      Uint8List.fromList(s.codeUnits.map((c) => c & 0xFF).toList());

  static Uint8List _u16(int v) {
    final b = Uint8List(2);
    ByteData.sublistView(b).setUint16(0, v & 0xFFFF, Endian.big);
    return b;
  }

  static Uint8List _u32(int v) {
    final b = Uint8List(4);
    ByteData.sublistView(b).setUint32(0, v & 0xFFFFFFFF, Endian.big);
    return b;
  }

  static Uint8List _i32(int v) {
    final b = Uint8List(4);
    ByteData.sublistView(b).setInt32(0, v, Endian.big);
    return b;
  }

  static Uint8List _u64(int v) {
    final b = Uint8List(8);
    final bd = ByteData.sublistView(b);
    bd.setUint32(0, (v >> 32) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(4, v & 0xFFFFFFFF, Endian.big);
    return b;
  }

  static Uint8List _concat(List<Uint8List> parts) {
    var total = 0;
    for (final p in parts) {
      total += p.length;
    }
    final out = Uint8List(total);
    var pos = 0;
    for (final p in parts) {
      out.setRange(pos, pos + p.length, p);
      pos += p.length;
    }
    return out;
  }

  static const List<int> _adtsSampleRates = [
    96000,
    88200,
    64000,
    48000,
    44100,
    32000,
    24000,
    22050,
    16000,
    12000,
    11025,
    8000,
    7350,
  ];
}

class HevcSample {
  const HevcSample({
    required this.bytes,
    required this.pts90k,
    required this.dts90k,
    required this.isKeyframe,
  });

  final Uint8List bytes;
  final int pts90k;
  final int dts90k;
  final bool isKeyframe;
}

class AacSample {
  const AacSample({
    required this.bytes,
    required this.pts90k,
    required this.durationSamples,
  });

  final Uint8List bytes;
  final int pts90k;
  final int durationSamples;
}

class _BitReader {
  _BitReader(this.data);
  final Uint8List data;
  int _bitPos = 0;

  int readBits(int count) {
    var val = 0;
    for (var i = 0; i < count; i++) {
      final byteIdx = _bitPos >> 3;
      if (byteIdx >= data.length) return val;
      final bitIdx = 7 - (_bitPos & 7);
      val = (val << 1) | ((data[byteIdx] >> bitIdx) & 1);
      _bitPos++;
    }
    return val;
  }

  int readUE() {
    var zeros = 0;
    while (readBits(1) == 0 && zeros < 32) {
      zeros++;
    }
    if (zeros == 0) return 0;
    return ((1 << zeros) - 1) + readBits(zeros);
  }
}
