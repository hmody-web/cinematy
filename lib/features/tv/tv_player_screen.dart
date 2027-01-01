import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/theme/app_theme.dart';
import '../../widgets/network_image.dart';
import 'tv_ios_native_video.dart';
import 'tv_local_hls_proxy.dart';
import 'tv_models.dart';
import 'tv_pip_coordinator.dart';
import 'tv_preferences_store.dart';
import 'tv_runtime_state.dart';
import 'tv_system_pip.dart';
import 'xtream_tv_service.dart';

class TvPlayerScreen extends StatefulWidget {
  const TvPlayerScreen({
    super.key,
    required this.channel,
    required this.channels,
    required this.service,
    this.variants = const [],
    this.reattachActivePip = false,
    this.initialLocalProxyUrl,
  });

  final TvChannel channel;
  final List<TvChannel> channels;
  final XtreamTvService service;
  final List<TvChannel> variants;
  final bool reattachActivePip;
  final String? initialLocalProxyUrl;

  @override
  State<TvPlayerScreen> createState() => _TvPlayerScreenState();
}

class _TvPlayerScreenState extends State<TvPlayerScreen>
    with WidgetsBindingObserver {
  Player? _player;
  VideoController? _videoController;
  final TvIosNativeVideoController _iosController = TvIosNativeVideoController();
  final TextEditingController _searchController = TextEditingController();
  final TvPreferencesStore _tvPrefs = TvPreferencesStore.instance;

  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<String>? _mpvErrorSub;
  StreamSubscription<bool>? _pipSub;
  StreamSubscription<bool>? _iosBufferingSub;
  StreamSubscription<bool>? _iosPlayingSub;
  StreamSubscription<bool>? _iosPipSub;
  StreamSubscription<String?>? _iosErrorSub;
  StreamSubscription<void>? _iosAudioOnlySub;

  late TvChannel _current;
  bool _buffering = true;
  bool _playing = true;
  bool _pipMode = false;
  String? _streamError;
  bool _showControls = true;
  bool _showRail = false;
  Timer? _controlsTimer;
  Timer? _stallTimer;
  bool _lowEndLiveOptimization = false;
  int? _previousImageCacheMaximumSize;
  int? _previousImageCacheMaximumBytes;
  bool _searching = false;
  String _query = '';
  bool _userPaused = false;
  bool _openingStream = false;

  bool _useIosNativeVlcPlayer = !kIsWeb && Platform.isIOS;
  String? _iosLocalProxyUrl;
  bool _iosReattachMode = false;
  bool _poppingForPip = false;
  bool _keepingPipAlive = false;
  bool _triedTransmuxRetry = false;
  int _candidateIndex = 0;
  int _openGeneration = 0;

  bool get _isIOS => !kIsWeb && Platform.isIOS;
  bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  List<String> get _candidates => widget.service.streamCandidates(_current);
  String get _iosPrimaryUrl => widget.service.streamUrl(_current);
  String get _iosFallbackUrl => widget.service.hlsStreamUrl(_current);

  Future<void> _enterTrueFullscreen() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  Future<void> _restoreSystemUi() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    tvLivePlaybackActive.value = true;
    _enterTrueFullscreen();
    _current = widget.channel;
    _tvPrefs.addListener(_onPrefsChanged);
    unawaited(_tvPrefs.ensureLoaded());
    unawaited(_loadLowEndPreference());

    if (!_isIOS || !_useIosNativeVlcPlayer) {
      _initMpvPlayer();
    }

    if (!_isIOS) {
      TvSystemPip.setActive(true);
      _pipSub = TvSystemPip.state.listen((value) {
        if (!mounted) return;
        setState(() {
          _pipMode = value;
          if (value) {
            _showControls = false;
            _showRail = false;
          } else {
            _showControls = true;
          }
        });
        if (!value) {
          _enterTrueFullscreen();
          _scheduleControlsHide();
        }
      });
    } else {
      _iosBufferingSub = _iosController.bufferingStream.listen((value) {
        if (mounted && _useIosNativeVlcPlayer) {
          setState(() => _buffering = value);
        }
      });
      _iosPlayingSub = _iosController.playingStream.listen((value) {
        if (mounted && _useIosNativeVlcPlayer) {
          setState(() => _playing = value);
        }
      });
      _iosPipSub = _iosController.pipStream.listen((value) {
        if (!mounted) return;
        setState(() {
          _pipMode = value;
          if (value) {
            _showControls = false;
            _showRail = false;
          } else {
            _showControls = true;
          }
        });
        if (value && _poppingForPip) {
          _poppingForPip = false;
          _keepingPipAlive = true;
          // Exit TvPlayerScreen so the user can browse Cinematy freely while PiP floats.
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
          return;
        }
        if (!value) {
          _enterTrueFullscreen();
          _scheduleControlsHide();
        }
      });
      _iosErrorSub = _iosController.errorStream.listen((msg) {
        if (mounted && _useIosNativeVlcPlayer) {
          setState(() {
            _streamError = msg;
            if (msg != null) _buffering = false;
          });
        }
      });
      _iosAudioOnlySub = _iosController.audioOnlyFallbackStream.listen((_) {
        if (!mounted || !_useIosNativeVlcPlayer) return;
        // First retry via live TS -> fMP4 transmuxing (fixes unmarked HEVC channels)
        // before ever falling back to MPV.
        if (!_triedTransmuxRetry) {
          _triedTransmuxRetry = true;
          unawaited(_openCurrent(candidateIndex: 0, forceTransmuxTs: true));
        } else {
          unawaited(_toggleIosPlayerEngine());
        }
      });
    }

    if (_isIOS &&
        widget.reattachActivePip &&
        widget.initialLocalProxyUrl != null &&
        widget.initialLocalProxyUrl!.isNotEmpty) {
      _iosReattachMode = true;
      _iosLocalProxyUrl = widget.initialLocalProxyUrl;
      _buffering = false;
      _playing = true;
      _savePipSessionSnapshot(widget.initialLocalProxyUrl!);
    } else {
      // If a different PiP session was floating when opening a new channel, stop it first.
      if (_isIOS && TvPipCoordinator.instance.hasActiveSession) {
        unawaited(TvPipCoordinator.instance.stopActivePipIfAny());
      }
      _openCurrent();
    }
    _scheduleControlsHide();
  }

  void _savePipSessionSnapshot(String localProxyUrl) {
    if (!_isIOS) return;
    TvPipCoordinator.instance.setActiveSession(
      TvActivePipSession(
        channel: _current,
        channels: widget.channels,
        variants: widget.variants,
        service: widget.service,
        localProxyUrl: localProxyUrl,
      ),
    );
  }

  void _onPrefsChanged() {
    if (mounted) setState(() {});
  }

  void _initMpvPlayer() {
    if (_player != null) return;
    final player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 32 * 1024 * 1024,
      ),
    );
    _player = player;
    _videoController = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        hwdec: _isAndroid ? 'mediacodec' : 'auto-safe',
        enableHardwareAcceleration: true,
        androidAttachSurfaceAfterVideoParameters: true,
      ),
    );
    _bufferingSub = player.stream.buffering.listen((value) {
      if (!mounted || _useIosNativeVlcPlayer) return;
      if (!value) _stallTimer?.cancel();
      setState(() => _buffering = value);
    });
    _playingSub = player.stream.playing.listen((value) {
      if (!mounted || _useIosNativeVlcPlayer) return;
      if (value) _stallTimer?.cancel();
      setState(() => _playing = value);
    });
    _mpvErrorSub = player.stream.error.listen((message) {
      if (!mounted || _useIosNativeVlcPlayer) return;
      if (message.trim().isEmpty) return;
      unawaited(_tryNextCandidateOrFail(reason: message));
    });
  }

  Future<void> _loadLowEndPreference() async {
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool('cinematy_low_end_live_optimization') ?? false;
    if (!mounted || !enabled) return;
    _lowEndLiveOptimization = true;
    final cache = PaintingBinding.instance.imageCache;
    _previousImageCacheMaximumSize = cache.maximumSize;
    _previousImageCacheMaximumBytes = cache.maximumSizeBytes;
    if (cache.maximumSize > 80) cache.maximumSize = 80;
    const targetBytes = 24 * 1024 * 1024;
    if (cache.maximumSizeBytes > targetBytes) {
      cache.maximumSizeBytes = targetBytes;
    }
    cache.clearLiveImages();
    if (mounted) setState(() {});
  }

  void _restoreImageCacheLimits() {
    if (!_lowEndLiveOptimization) return;
    final cache = PaintingBinding.instance.imageCache;
    if (_previousImageCacheMaximumSize != null) {
      cache.maximumSize = _previousImageCacheMaximumSize!;
    }
    if (_previousImageCacheMaximumBytes != null) {
      cache.maximumSizeBytes = _previousImageCacheMaximumBytes!;
    }
  }

  void _scheduleControlsHide() {
    _controlsTimer?.cancel();
    if (_pipMode || !_showControls) return;
    _controlsTimer = Timer(
      _lowEndLiveOptimization
          ? const Duration(milliseconds: 2200)
          : const Duration(seconds: 5),
      () {
        if (!mounted || _pipMode) return;
        setState(() {
          _showControls = false;
          _showRail = false;
          _searching = false;
          _query = '';
          _searchController.clear();
        });
      },
    );
  }

  void _markInteraction() {
    if (_pipMode) return;
    if (!_showControls) {
      setState(() => _showControls = true);
    }
    _scheduleControlsHide();
  }

  void _toggleControls() {
    if (_pipMode) return;
    _controlsTimer?.cancel();
    setState(() {
      _showControls = !_showControls;
      if (!_showControls) {
        _showRail = false;
        _searching = false;
        _query = '';
        _searchController.clear();
      }
    });
    if (_showControls) _scheduleControlsHide();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_pipMode) {
      _enterTrueFullscreen();
    }
  }

  Future<void> _openCurrent({
    int candidateIndex = 0,
    bool forceTransmuxTs = false,
  }) async {
    _userPaused = false;
    _openingStream = true;
    _iosReattachMode = false;
    _candidateIndex = candidateIndex;
    if (!forceTransmuxTs) {
      _triedTransmuxRetry = false;
    }
    final gen = ++_openGeneration;
    _stallTimer?.cancel();

    if (mounted) {
      setState(() {
        _streamError = null;
        _buffering = true;
      });
    }

    if (_isIOS && _useIosNativeVlcPlayer) {
      try {
        final preferTransmux = forceTransmuxTs ||
            TvLocalHlsProxy.isLikelyHevcChannelName(_current.name);
        if (preferTransmux) {
          _triedTransmuxRetry = true;
        }
        final localUrl = await TvLocalHlsProxy.instance.prepareStream(
          primaryTsUrl: _iosPrimaryUrl,
          hlsUrl: _iosFallbackUrl,
          headers: XtreamTvService.streamHeaders,
          preferTransmuxTs: preferTransmux,
        );
        if (!mounted || gen != _openGeneration || !_useIosNativeVlcPlayer) {
          return;
        }
        _savePipSessionSnapshot(localUrl);
        final hadView = _iosLocalProxyUrl != null;
        setState(() {
          _iosLocalProxyUrl = localUrl;
          _playing = true;
        });
        if (hadView && _iosController.isAttached) {
          await _iosController.open(localUrl);
        }
      } catch (_) {
        if (mounted && gen == _openGeneration) {
          setState(() {
            _buffering = false;
            _streamError = 'تعذر تجهيز البث لوضع PiP. جرّب التبديل إلى MPV.';
          });
        }
      } finally {
        _openingStream = false;
      }
      return;
    }

    _initMpvPlayer();
    final urls = _candidates;
    final url = urls[candidateIndex.clamp(0, urls.length - 1)];

    try {
      await _player?.open(
        Media(
          url,
          httpHeaders: XtreamTvService.streamHeaders,
        ),
        play: true,
      );

      _stallTimer = Timer(const Duration(seconds: 6), () {
        if (!mounted || gen != _openGeneration || _useIosNativeVlcPlayer) {
          return;
        }
        final isPlaying = _player?.state.playing ?? false;
        final isBuffering = _player?.state.buffering ?? true;
        if (!isPlaying || isBuffering) {
          unawaited(_tryNextCandidateOrFail(reason: 'timeout'));
        }
      });
    } catch (e) {
      if (mounted && gen == _openGeneration) {
        await _tryNextCandidateOrFail(reason: '$e');
      }
    } finally {
      _openingStream = false;
    }
  }

  Future<void> _tryNextCandidateOrFail({String? reason}) async {
    _stallTimer?.cancel();
    if (_openingStream) return;
    final nextIndex = _candidateIndex + 1;
    if (nextIndex < _candidates.length) {
      await _openCurrent(candidateIndex: nextIndex);
      return;
    }
    if (mounted) {
      setState(() {
        _buffering = false;
        _streamError =
            'تعذر تشغيل هذه القناة حالياً. جرّب جودة أخرى أو إعادة المحاولة.';
      });
    }
  }

  Future<void> _switchChannel(TvChannel channel) async {
    if (channel.id == _current.id) return;
    setState(() {
      _current = channel;
      _buffering = true;
      _streamError = null;
      _showRail = false;
      _searching = false;
      _query = '';
      _searchController.clear();
    });
    _scheduleControlsHide();
    await _openCurrent(candidateIndex: 0);
  }

  Future<void> _togglePlay() async {
    if (_isIOS && _useIosNativeVlcPlayer) {
      if (_playing) {
        _userPaused = true;
        await _iosController.pause();
      } else {
        _userPaused = false;
        await _iosController.play();
      }
      if (mounted) setState(() => _playing = !_playing);
      return;
    }

    final player = _player;
    if (player == null) return;
    if (player.state.playing) {
      _userPaused = true;
      await player.pause();
    } else {
      _userPaused = false;
      await player.play();
    }
  }

  Future<void> _toggleCurrentFavorite() async {
    HapticFeedback.mediumImpact();
    final added = await _tvPrefs.toggleChannelFavorite(_current.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(milliseconds: 1600),
        behavior: SnackBarBehavior.floating,
        content: Text(
          added
              ? 'تمت إضافة "${_current.name}" للمفضلة وتثبيتها بالأعلى'
              : 'تمت إزالة "${_current.name}" من المفضلة',
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
      ),
    );
  }

  Future<void> _toggleIosPlayerEngine() async {
    if (!_isIOS) return;
    final enableVlc = !_useIosNativeVlcPlayer;
    if (enableVlc) {
      await _player?.pause();
      setState(() {
        _useIosNativeVlcPlayer = true;
        _iosLocalProxyUrl = null;
        _streamError = null;
        _buffering = true;
      });
      await _openCurrent(candidateIndex: 0);
    } else {
      await _iosController.stopPip();
      await _iosController.pause();
      TvPipCoordinator.instance.clearSession();
      TvLocalHlsProxy.instance.stopActiveSession();
      _initMpvPlayer();
      setState(() {
        _useIosNativeVlcPlayer = false;
        _iosLocalProxyUrl = null;
        _streamError = null;
        _buffering = true;
      });
      await _openCurrent(candidateIndex: 0);
    }
  }

  Future<void> _enterPip() async {
    if (_isIOS) {
      _poppingForPip = true;
      if (_iosLocalProxyUrl != null) {
        _savePipSessionSnapshot(_iosLocalProxyUrl!);
      }
      if (!_useIosNativeVlcPlayer) {
        await _toggleIosPlayerEngine();
        Future<void>.delayed(const Duration(milliseconds: 900), () {
          if (mounted && _useIosNativeVlcPlayer) {
            if (_iosLocalProxyUrl != null) {
              _savePipSessionSnapshot(_iosLocalProxyUrl!);
            }
            _iosController.startPip();
          }
        });
      } else {
        await _iosController.startPip();
      }
    } else {
      await TvSystemPip.enter();
    }
  }

  List<TvChannel> get _visibleChannels {
    final q = _query.trim().toLowerCase();
    final base = q.isEmpty
        ? widget.channels
        : widget.channels
            .where((item) => item.name.toLowerCase().contains(q))
            .toList(growable: false);
    final sorted = List<TvChannel>.from(base);
    sorted.sort((a, b) {
      final fa = _tvPrefs.isChannelFavorite(a.id);
      final fb = _tvPrefs.isChannelFavorite(b.id);
      if (fa != fb) return fa ? -1 : 1;
      if (fa && fb) {
        return _tvPrefs
            .channelFavoriteRank(a.id)
            .compareTo(_tvPrefs.channelFavoriteRank(b.id));
      }
      return 0;
    });
    return sorted;
  }

  @override
  void dispose() {
    _tvPrefs.removeListener(_onPrefsChanged);
    WidgetsBinding.instance.removeObserver(this);
    if (!_keepingPipAlive) {
      tvLivePlaybackActive.value = false;
      TvSystemPip.setActive(false);
      if (_isIOS) {
        _iosController.stopPip();
        TvPipCoordinator.instance.clearSession();
        TvLocalHlsProxy.instance.stopActiveSession();
      }
    }
    if (_isIOS) {
      _iosController.dispose();
    }
    _stallTimer?.cancel();
    _bufferingSub?.cancel();
    _playingSub?.cancel();
    _mpvErrorSub?.cancel();
    _pipSub?.cancel();
    _iosBufferingSub?.cancel();
    _iosPlayingSub?.cancel();
    _iosPipSub?.cancel();
    _iosErrorSub?.cancel();
    _iosAudioOnlySub?.cancel();
    _controlsTimer?.cancel();
    _searchController.dispose();
    _restoreImageCacheLimits();
    _player?.dispose();
    unawaited(_restoreSystemUi());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final railWidth = MediaQuery.sizeOf(context).width < 520 ? 116.0 : 148.0;
    final isFavorite = _tvPrefs.isChannelFavorite(_current.id);

    return PopScope(
      canPop: !_pipMode || _keepingPipAlive,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          top: false,
          bottom: false,
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) {
              if (_showControls && !_pipMode) {
                _scheduleControlsHide();
              }
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: _buildVideo(),
                ),
                if (!_pipMode)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _toggleControls,
                      child: const ColoredBox(color: Colors.transparent),
                    ),
                  ),
                if (!_pipMode && _showControls) ...[
                  _TopOverlay(
                    channel: _current,
                    isFavorite: isFavorite,
                    railVisible: _showRail,
                    engineLabel: _isIOS
                        ? (_useIosNativeVlcPlayer ? 'PiP' : 'MPV')
                        : null,
                    onEngineToggle: _isIOS
                        ? () {
                            _markInteraction();
                            _toggleIosPlayerEngine();
                          }
                        : null,
                    onFavoriteToggle: () {
                      _markInteraction();
                      unawaited(_toggleCurrentFavorite());
                    },
                    onBack: () {
                      _markInteraction();
                      Navigator.of(context).pop();
                    },
                    onPip: () {
                      _markInteraction();
                      _enterPip();
                    },
                    onRail: () {
                      _markInteraction();
                      setState(() {
                        _showRail = !_showRail;
                        if (!_showRail) {
                          _searching = false;
                          _query = '';
                          _searchController.clear();
                        }
                      });
                      _scheduleControlsHide();
                    },
                  ),
                  Positioned(
                    bottom: 22 + MediaQuery.paddingOf(context).bottom,
                    left: 12,
                    right: (_showRail ? railWidth : 0) + 12,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.variants.length > 1)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: widget.variants.map((variant) {
                                  final active = variant.id == _current.id;
                                  final label = _qualityLabel(variant.name);
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 4),
                                    child: ChoiceChip(
                                      label: Text(
                                        label,
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w800,
                                          color: active
                                              ? Colors.white
                                              : Colors.white70,
                                        ),
                                      ),
                                      selected: active,
                                      selectedColor:
                                          AppColors.redBright.withOpacity(.75),
                                      backgroundColor:
                                          Colors.black.withOpacity(.6),
                                      side: BorderSide(
                                        color: active
                                            ? AppColors.redBright
                                            : Colors.white.withOpacity(.18),
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      onSelected: (_) {
                                        _markInteraction();
                                        _switchChannel(variant);
                                      },
                                    ),
                                  );
                                }).toList(growable: false),
                              ),
                            ),
                          ),
                        _PlaybackButton(
                          playing: _playing,
                          onTap: () {
                            _markInteraction();
                            _togglePlay();
                          },
                        ),
                      ],
                    ),
                  ),
                  if (_showRail)
                    Positioned(
                      right: 0,
                      top: 0,
                      bottom: 0,
                      width: railWidth,
                      child: _ChannelRail(
                        channels: _visibleChannels,
                        selected: _current,
                        favoriteIds: _tvPrefs.favoriteChannelIds.toSet(),
                        searching: _searching,
                        searchController: _searchController,
                        onSearchToggle: () {
                          _markInteraction();
                          setState(() {
                            _searching = !_searching;
                            if (!_searching) {
                              _query = '';
                              _searchController.clear();
                            }
                          });
                          _scheduleControlsHide();
                        },
                        onSearch: (value) {
                          _markInteraction();
                          setState(() => _query = value);
                        },
                        lowEndMode: _lowEndLiveOptimization,
                        onSelect: (channel) {
                          _markInteraction();
                          _switchChannel(channel);
                        },
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _qualityLabel(String name) {
    final upper = name.toUpperCase();
    for (final tag in const [
      '4K',
      'UHD',
      'FHD',
      '1080',
      'HEVC',
      'H265',
      'HD',
      '720',
      'SD'
    ]) {
      if (upper.contains(tag)) return tag;
    }
    return name;
  }

  Widget _buildVideo() {
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_isIOS && _useIosNativeVlcPlayer && _iosLocalProxyUrl != null)
            TvIosNativeVideo(
              url: _iosLocalProxyUrl!,
              reattach: _iosReattachMode,
              controller: _iosController,
            )
          else if (_videoController != null)
            Video(
              controller: _videoController!,
              fit: BoxFit.contain,
              controls: NoVideoControls,
            ),
          if (_buffering && _streamError == null)
            const Center(
              child: SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
            ),
          if (_streamError != null)
            Center(
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 28),
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(.82),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white.withOpacity(.1)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline_rounded,
                        color: AppColors.redBright, size: 34),
                    const SizedBox(height: 10),
                    Text(
                      _streamError!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => _openCurrent(candidateIndex: 0),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('إعادة المحاولة'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TopOverlay extends StatelessWidget {
  const _TopOverlay({
    required this.channel,
    required this.isFavorite,
    required this.railVisible,
    required this.onBack,
    required this.onFavoriteToggle,
    required this.onPip,
    required this.onRail,
    this.engineLabel,
    this.onEngineToggle,
  });

  final TvChannel channel;
  final bool isFavorite;
  final bool railVisible;
  final VoidCallback onBack;
  final VoidCallback onFavoriteToggle;
  final VoidCallback onPip;
  final VoidCallback onRail;
  final String? engineLabel;
  final VoidCallback? onEngineToggle;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Container(
        padding: EdgeInsets.fromLTRB(
          10,
          MediaQuery.paddingOf(context).top + 8,
          10,
          26,
        ),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xD9000000), Color(0x00000000)],
          ),
        ),
        child: Row(
          children: [
            _RoundButton(
                icon: Icons.arrow_back_ios_new_rounded, onTap: onBack),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    channel.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isFavorite ? 'مثبتة في المفضلة • بث مباشر' : 'بث مباشر',
                    style: TextStyle(
                      color: isFavorite
                          ? const Color(0xFFFBBF24)
                          : Colors.white.withOpacity(.58),
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            _RoundButton(
              icon:
                  isFavorite ? Icons.star_rounded : Icons.star_outline_rounded,
              iconColor: isFavorite ? const Color(0xFFFBBF24) : Colors.white,
              onTap: onFavoriteToggle,
            ),
            const SizedBox(width: 7),
            if (engineLabel != null && onEngineToggle != null) ...[
              Material(
                color: Colors.black.withOpacity(.52),
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onEngineToggle,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Text(
                      engineLabel!,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 7),
            ],
            _RoundButton(
                icon: Icons.picture_in_picture_alt_rounded, onTap: onPip),
            const SizedBox(width: 7),
            _RoundButton(
              icon: railVisible
                  ? Icons.view_sidebar_rounded
                  : Icons.view_stream_rounded,
              onTap: onRail,
            ),
          ],
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.onTap,
    this.iconColor = Colors.white,
  });
  final IconData icon;
  final VoidCallback onTap;
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withOpacity(.52),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(icon, size: 19, color: iconColor),
        ),
      ),
    );
  }
}

class _PlaybackButton extends StatelessWidget {
  const _PlaybackButton({required this.playing, required this.onTap});
  final bool playing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withOpacity(.58),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 54,
          height: 54,
          child: Icon(
            playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            size: 31,
          ),
        ),
      ),
    );
  }
}

/// Auto-centering channel rail: opens directly centered on the currently
/// playing channel (with channels above and below it) using a fixed itemExtent
/// for O(1) instant jump without scrolling jitter.
class _ChannelRail extends StatefulWidget {
  const _ChannelRail({
    required this.channels,
    required this.selected,
    required this.favoriteIds,
    required this.searching,
    required this.searchController,
    required this.onSearchToggle,
    required this.onSearch,
    required this.onSelect,
    required this.lowEndMode,
  });

  final List<TvChannel> channels;
  final TvChannel selected;
  final Set<int> favoriteIds;
  final bool searching;
  final TextEditingController searchController;
  final VoidCallback onSearchToggle;
  final ValueChanged<String> onSearch;
  final ValueChanged<TvChannel> onSelect;
  final bool lowEndMode;

  @override
  State<_ChannelRail> createState() => _ChannelRailState();
}

class _ChannelRailState extends State<_ChannelRail> {
  static const double _kItemExtent = 104.0;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollToSelectedCentered();
  }

  @override
  void didUpdateWidget(covariant _ChannelRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected.id != widget.selected.id ||
        (oldWidget.searching && !widget.searching)) {
      _scrollToSelectedCentered();
    }
  }

  void _scrollToSelectedCentered() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final idx =
          widget.channels.indexWhere((c) => c.id == widget.selected.id);
      if (idx < 0) return;
      final pos = _scrollController.position;
      final viewport = pos.viewportDimension;
      final target =
          (idx * _kItemExtent) - (viewport / 2.0) + (_kItemExtent / 2.0);
      final clamped = target.clamp(pos.minScrollExtent, pos.maxScrollExtent);
      _scrollController.jumpTo(clamped);
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xE3120E0E),
        border: Border(
          left: BorderSide(color: Colors.white.withOpacity(.07)),
        ),
      ),
      child: SafeArea(
        left: false,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.searching ? 'بحث' : 'القنوات',
                      maxLines: 1,
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w900),
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: widget.onSearchToggle,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                          widget.searching
                              ? Icons.close_rounded
                              : Icons.search_rounded,
                          size: 18),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(7, 5, 7, 6),
                child: SizedBox(
                  height: 34,
                  child: TextField(
                    controller: widget.searchController,
                    autofocus: true,
                    onChanged: widget.onSearch,
                    style: const TextStyle(
                        fontSize: 10, fontWeight: FontWeight.w700),
                    decoration: InputDecoration(
                      hintText: 'اسم القناة',
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 0),
                      filled: true,
                      fillColor: Colors.white.withOpacity(.06),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(11),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
            Divider(height: 1, color: Colors.white.withOpacity(.07)),
            Expanded(
              child: ListView.builder(
                controller: _scrollController,
                itemExtent: _kItemExtent,
                padding: const EdgeInsets.fromLTRB(6, 7, 6, 18),
                itemCount: widget.channels.length,
                itemBuilder: (context, index) {
                  final item = widget.channels[index];
                  final active = item.id == widget.selected.id;
                  final isFav = widget.favoriteIds.contains(item.id);
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Material(
                      color: active
                          ? AppColors.redBright.withOpacity(.22)
                          : Colors.white.withOpacity(.025),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                        side: active
                            ? const BorderSide(
                                color: AppColors.redBright,
                                width: 1.5,
                              )
                            : BorderSide.none,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => widget.onSelect(item),
                        child: Stack(
                          children: [
                            Padding(
                              padding: const EdgeInsets.all(5),
                              child: Column(
                                children: [
                                  Expanded(
                                    child: Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.all(3),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withOpacity(.32),
                                        borderRadius: BorderRadius.circular(9),
                                      ),
                                      child: widget.lowEndMode
                                          ? Icon(
                                              Icons.live_tv_rounded,
                                              size: 22,
                                              color: active
                                                  ? AppColors.redBright
                                                  : Colors.white54,
                                            )
                                          : CinematyNetworkImage(
                                              url: item.icon,
                                              fit: BoxFit.contain,
                                              memCacheWidth: 200,
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    item.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 8.5,
                                      height: 1.15,
                                      fontWeight: active
                                          ? FontWeight.w900
                                          : FontWeight.w700,
                                      color: active
                                          ? Colors.white
                                          : Colors.white.withOpacity(.7),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (isFav)
                              const Positioned(
                                top: 4,
                                right: 4,
                                child: Icon(
                                  Icons.star_rounded,
                                  size: 13,
                                  color: Color(0xFFFBBF24),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
