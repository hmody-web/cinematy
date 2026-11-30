import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import 'package:cinematy/core/navigation/cinematy_page_route.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/formatters.dart';
import '../../data/models/download_item.dart';
import '../../data/models/content_source.dart';
import '../../data/models/episode.dart';
import '../../data/models/media_item.dart';
import '../../data/models/video_source.dart';
import '../../data/services/cinemana_api.dart';
import '../../data/services/source_aware_api.dart';
import '../../data/stores/library_store.dart';
import '../../providers.dart';
import '../../widgets/app_notice.dart';
import '../../widgets/network_image.dart';
import '../../widgets/shimmer.dart';
import '../library/subtitle_settings_screen.dart';
import '../watch_party/watch_party_models.dart';
import '../watch_party/watch_party_room_sheet.dart';
import '../watch_party/watch_party_service.dart';

class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({
    super.key,
    required this.media,
    this.localPath,
    this.watchPartySessionId,
  });

  final MediaItem media;
  final String? localPath;
  final String? watchPartySessionId;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen>
    with WidgetsBindingObserver {
  late final Player _player;
  Player? _previewPlayer;
  Player? _previewWarmupPlayer;
  VideoController? _previewController;
  VideoController? _previewWarmupController;
  late final VideoController _controller;
  late final CinemanaApi _api;
  late final LibraryStore _libraryStore;
  late final WatchPartyService _watchPartyService;

  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<WatchPartySession?>? _partySessionSub;
  StreamSubscription<WatchPartyPlaybackState?>? _partyPlaybackSub;
  StreamSubscription<List<WatchPartyPresence>>? _partyPresenceSub;
  StreamSubscription<bool>? _partyEndedSub;
  StreamSubscription<bool>? _partyConnectionSub;
  Timer? _hideTimer;
  Timer? _previewTimer;
  Timer? _progressTimer;
  Timer? _previewDisposeTimer;
  Timer? _seekFeedbackTimer;
  Timer? _partyHeartbeatTimer;
  Timer? _partyMessageTimer;
  Timer? _partyPresenceNoticeTimer;
  Timer? _partyDriftRestoreTimer;
  Timer? _partyResumeDebounceTimer;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _previewPosition = Duration.zero;
  bool _controls = true;
  bool _loading = true;
  bool _buffering = false;
  bool _scrubbing = false;
  bool _previewReady = false;
  bool _switchingSource = false;
  bool _initializingPlayback = true;
  Duration? _startupResumeTarget;
  Uint8List? _sourceSwitchFrame;
  bool _navigatingNext = false;
  String? _error;
  WatchPartySession? _watchPartySession;
  WatchPartyMember? _watchPartyMember;
  WatchPartyPresenceConnection? _watchPartyPresenceConnection;
  WatchPartyPlaybackState? _pendingPartyState;
  final Map<String, String> _partyPresenceStates = <String, String>{};
  final Map<String, bool> _partyPlayerReadyStates = <String, bool>{};
  final Map<String, bool> _partyBufferingStates = <String, bool>{};
  final Map<String, int> _partyMemberPositions = <String, int>{};
  bool _partyReady = false;
  bool _partyInitialSyncDone = false;
  bool _partyApplyingRemote = false;
  bool _partyDesiredPlaying = false;
  bool _partyPausedForBuffering = false;
  bool _publishingBufferPause = false;
  bool _partyAdaptiveQualitySwitching = false;
  final List<DateTime> _partyBufferIncidents = <DateTime>[];
  DateTime? _lastPartyAdaptiveQualityChange;
  bool _leavingParty = false;
  bool _partyHandoff = false;
  bool? _partyRealtimeConnected;
  bool _partyReconnectSyncing = false;
  String? _partyOverlayMessage;
  String? _partyPresenceNotice;
  bool _partyPresenceNoticeJoined = false;
  Uint8List? _previewBytes;
  Uint8List? _previewFallbackBytes;

  final LinkedHashMap<int, Uint8List> _previewCache =
      LinkedHashMap<int, Uint8List>();
  static const int _previewCacheLimit = 180;
  static const int _previewStepSeconds = 15;
  static const int _previewCoarseStepBuckets = 4; // لقطة كل دقيقة في المرور السريع الأول
  static const int _previewBackWindowSeconds = 5 * 60;
  static const int _previewForwardWindowSeconds = 10 * 60;
  int _previewGeneration = 0;
  bool _previewCaptureBusy = false;
  Duration? _pendingPreviewTarget;
  DateTime? _lastPreviewCaptureAt;

  Directory? _previewCacheDirectory;
  final Set<int> _previewDiskBuckets = <int>{};
  bool _previewWarmupRunning = false;
  bool _previewWarmupStopRequested = false;
  int _previewWarmupGeneration = 0;

  List<VideoSource> _sources = const <VideoSource>[];
  List<SubtitleSource> _subtitles = const <SubtitleSource>[];
  VideoSource? _selectedSource;
  SubtitleSource? _selectedSubtitle;
  String? _currentMediaUrl;
  Map<String, String> _currentMediaHeaders = const <String, String>{};

  BoxFit _videoFit = BoxFit.contain;
  double _playbackRate = 1.0;

  String? _seekFeedback;
  Alignment _seekFeedbackAlignment = Alignment.center;
  int _seekFeedbackSerial = 0;

  List<SeasonGroup> _seasons = const <SeasonGroup>[];
  bool _episodesLoading = false;
  bool _episodeHandoff = false;
  Episode? _nextEpisode;
  bool _nextEpisodeVisible = false;
  double _nextEpisodeProgress = 0;
  bool _nextEpisodeDismissed = false;

  bool get _isXtreamPlayback =>
      widget.media.raw['_source']?.toString() == 'xtream' ||
      widget.media.id.startsWith('xtream_episode|') ||
      (_currentMediaUrl?.contains('/series/') ?? false);

  bool get _inWatchParty =>
      widget.watchPartySessionId?.trim().isNotEmpty == true;

  bool get _isPartyHost =>
      _watchPartySession != null &&
      _watchPartyService.currentUid == _watchPartySession!.hostUid;

  bool get _allPartyMembersActive {
    final session = _watchPartySession;
    if (session == null || session.memberUids.isEmpty) return false;
    return session.memberUids.every(
      (uid) =>
          _partyPresenceStates[uid] == 'active' &&
          _partyPlayerReadyStates[uid] == true,
    );
  }

  bool get _allPartyMembersPlaybackReady {
    final session = _watchPartySession;
    if (session == null || session.memberUids.isEmpty) return false;
    return session.memberUids.every(
      (uid) =>
          _partyPresenceStates[uid] == 'active' &&
          _partyPlayerReadyStates[uid] == true &&
          _partyBufferingStates[uid] != true,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final sourceId = (widget.media.raw['_source'] ?? '').toString().trim();
    if (sourceId.isNotEmpty && sourceId != 'cinemana') {
      final settings = ref.read(appSettingsProvider);
      ContentSourceDefinition? mediaSource;
      for (final candidate in settings.contentSources) {
        if (candidate.id == sourceId) {
          mediaSource = candidate;
          break;
        }
      }
      if (mediaSource == null) {
        for (final candidate in builtInContentSources) {
          if (candidate.id == sourceId) {
            mediaSource = candidate;
            break;
          }
        }
      }
      if (mediaSource == null && sourceId == 'alooytv') {
        mediaSource = const ContentSourceDefinition(
          id: 'alooytv',
          name: 'AlooYTV',
          baseUrl: 'https://scrptaty.com/pannel/cinematy_data/providers/alooytv.json',
          kind: ContentSourceKind.jsonApi,
        );
      }
      _api = mediaSource == null
          ? ref.read(apiProvider)
          : SourceAwareApi(source: mediaSource);
    } else {
      _api = ref.read(apiProvider);
    }
    _libraryStore = ref.read(libraryProvider);
    _watchPartyService = WatchPartyService.instance;
    _player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 128 * 1024 * 1024,
      ),
    );
    _controller = VideoController(
      _player,
      configuration: const VideoControllerConfiguration(
        hwdec: 'auto-safe',
        enableHardwareAcceleration: true,
        androidAttachSurfaceAfterVideoParameters: true,
      ),
    );

    _positionSub = _player.stream.position.listen((value) {
      if (!mounted || _scrubbing || _switchingSource || _initializingPlayback) return;

      // Some streams briefly report 0 during buffering/reconnect. Never let that
      // transient value overwrite the last trusted position shown/saved by the
      // app. Explicit user seeks still update _position before the stream event.
      final currentMs = _position.inMilliseconds;
      final incomingMs = value.inMilliseconds;
      final suspiciousReset = currentMs >= 5000 && incomingMs <= 1200;
      if (suspiciousReset) {
        unawaited(_persistProgress());
        return;
      }

      setState(() => _position = value);
      _handleNearEnd(value);
    });

    _durationSub = _player.stream.duration.listen((value) {
      if (!mounted) return;
      setState(() => _duration = value);
      if (value.inSeconds > 0) {
        unawaited(_startPreviewWarmup());
      }
    });

    _bufferingSub = _player.stream.buffering.listen((value) {
      if (value) unawaited(_persistProgress());
      if (mounted) setState(() => _buffering = value);
      if (_inWatchParty) {
        unawaited(_handleLocalPartyBuffering(value));
      }
    });

    // Keep the resume point very fresh so a network stall, process pause or
    // abrupt close loses at most a couple of seconds.
    _progressTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _persistProgress(),
    );

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations(
      const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight],
    );

    if (widget.media.isSeries) _loadEpisodes();
    if (_inWatchParty) unawaited(_initWatchParty());
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _persistProgress();
    }
  }

  Future<void> _initWatchParty() async {
    final sessionId = widget.watchPartySessionId?.trim() ?? '';
    if (sessionId.isEmpty) return;
    try {
      final session = await _watchPartyService.loadSession(sessionId);
      if (session == null || session.ended) {
        _showPartyOverlay('انتهت جلسة المشاهدة أو لم تعد متاحة.', persistent: true);
        return;
      }
      final uid = _watchPartyService.currentUid;
      if (uid.isEmpty || !session.memberUids.contains(uid)) {
        _showPartyOverlay('هذا الحساب ليس ضمن أعضاء جلسة المشاهدة.', persistent: true);
        return;
      }
      final member = session.memberByUid(uid) ??
          await _watchPartyService.currentMember();
      if (!mounted) return;
      setState(() {
        _watchPartySession = session;
        _watchPartyMember = member;
        _partyReady = true;
      });

      _partySessionSub = _watchPartyService.watchSession(sessionId).listen(
        (updated) {
          if (!mounted || updated == null) return;
          if (updated.ended) {
            unawaited(_handlePartyEnded());
            return;
          }
          setState(() => _watchPartySession = updated);
        },
      );
      _partyPlaybackSub = _watchPartyService.watchPlayback(sessionId).listen(
        (state) {
          if (state != null) unawaited(_handleRemotePartyState(state));
        },
      );
      _partyPresenceSub = _watchPartyService.watchPresence(sessionId).listen(
        (presence) => unawaited(_handlePartyPresence(presence)),
      );
      _partyEndedSub = _watchPartyService.watchEnded(sessionId).listen(
        (ended) {
          if (ended) unawaited(_handlePartyEnded());
        },
      );
      _partyConnectionSub =
          _watchPartyService.watchRealtimeConnection().listen(
        (connected) => unawaited(_handlePartyRealtimeConnection(connected)),
      );

      _watchPartyPresenceConnection =
          await _watchPartyService.connectPresence(
        session: session,
        member: member,
      );

      _partyHeartbeatTimer?.cancel();
      _partyHeartbeatTimer = Timer.periodic(
        const Duration(milliseconds: 750),
        (_) => unawaited(_publishPartyHeartbeat()),
      );

      if (!_loading && !_initializingPlayback) {
        await _onPartyPlayerReady();
      }
    } catch (error) {
      debugPrint('[WatchParty] init failed: $error');
      _showPartyOverlay(
        error is WatchPartyException
            ? error.message
            : 'تعذر الاتصال بروم المشاهدة حالياً.',
        persistent: true,
      );
    }
  }

  Future<void> _onPartyPlayerReady() async {
    if (!_inWatchParty ||
        !_partyReady ||
        _partyInitialSyncDone ||
        _loading ||
        _initializingPlayback) {
      return;
    }
    final session = _watchPartySession;
    if (session == null || session.ended) return;

    try {
      await _watchPartyService.markPlayerReady(
        sessionId: session.id,
        mediaId: widget.media.id,
        position: _player.state.position,
      );
    } catch (_) {}

    // لا يبدأ الروم لأول مرة إلا بعد أن يكون جميع الأعضاء داخل المشغل فعلياً
    // وكل مشغل أنهى فتح المصدر وصار قابلاً للتشغيل.
    // بعد بدء الجلسة، أي انقطاع لاحق لأي عضو لا يوقف فيديو الآخرين إطلاقاً.
    if (!_allPartyMembersActive) {
      _showPartyOverlay(
        'بانتظار دخول جميع أعضاء الروم إلى المشاهدة…',
        persistent: true,
      );
      return;
    }

    if (_partyOverlayMessage?.contains('بانتظار دخول') == true) {
      _clearPartyOverlay();
    }
    _partyInitialSyncDone = true;

    if (_isPartyHost) {
      _partyDesiredPlaying = true;
      try {
        final now = await _watchPartyService.serverNowMs();
        final executeAt = now + 700;
        await _player.pause();
        await _watchPartyService.publishPlayback(
          sessionId: session.id,
          action: 'play',
          position: _player.state.position,
          playing: true,
          playbackRate: _playbackRate,
          media: widget.media,
          executeAtMs: executeAt,
        );
        await _executePartyPlayAt(executeAt, _player.state.position);
      } catch (error) {
        debugPrint('[WatchParty] initial host state failed: $error');
      }
      return;
    }

    final pending = _pendingPartyState ??
        await _watchPartyService.loadPlayback(session.id);
    if (pending != null) {
      await _applyRemotePartyState(pending, forceSync: true);
    }
  }

  Future<void> _publishPartyHeartbeat() async {
    final session = _watchPartySession;
    if (!_partyReady || session == null || _loading) return;
    try {
      await _watchPartyService.updateMemberPlayback(
        sessionId: session.id,
        mediaId: widget.media.id,
        position: _player.state.position,
        buffering: _buffering,
        playing: _player.state.playing,
        ready: !_loading && !_initializingPlayback,
      );
      // يبقى خط الزمن المرجعي للروم من المضيف فقط، أما حالة كل عضو
      // (buffering/position/ready) فتُنشر من جميع الأجهزة.
      if (_isPartyHost && !_partyPausedForBuffering) {
        await _watchPartyService.publishHeartbeat(
          sessionId: session.id,
          position: _player.state.position,
          playing: _partyDesiredPlaying,
          playbackRate: _playbackRate,
        );
      }
    } catch (_) {
      // Heartbeats are best-effort; interaction events still keep the room synced.
    }
  }

  Future<void> _handleLocalPartyBuffering(bool buffering) async {
    if (!_partyReady || _loading || _initializingPlayback) return;
    final session = _watchPartySession;
    if (session == null || session.ended) return;

    try {
      await _watchPartyService.updateMemberPlayback(
        sessionId: session.id,
        mediaId: widget.media.id,
        position: _player.state.position,
        buffering: buffering,
        playing: _player.state.playing,
      );
    } catch (_) {}

    if (buffering && _partyDesiredPlaying && !_publishingBufferPause) {
      _publishingBufferPause = true;
      _partyPausedForBuffering = true;
      try {
        // يتوقف الجهاز المتأثر فوراً قبل انتظار الشبكة، ثم يوقف الروم كله.
        if (_player.state.playing) await _player.pause();
        await _watchPartyService.publishSystemPause(
          sessionId: session.id,
          position: _player.state.position,
          playbackRate: _playbackRate,
          reason: 'buffering',
        );
      } catch (_) {
      } finally {
        _publishingBufferPause = false;
      }
      if (mounted) {
        _showPartyOverlay(
          'تم إيقاف المشاهدة مؤقتاً حتى يصبح جميع الأعضاء جاهزين…',
          persistent: true,
        );
      }
      if (!_isPartyHost) {
        unawaited(_tryAdaptivePartyQualityDowngrade());
      }
      return;
    }

    if (!buffering) {
      _schedulePartyResumeIfReady();
    }
  }

  int _partySourceScore(VideoSource source) {
    final q = '${source.quality} ${source.resolution}'.toLowerCase();
    for (final value in <int>[2160, 1440, 1080, 720, 480, 360, 320, 240]) {
      if (q.contains('$value')) return value;
    }
    return 1;
  }

  Future<void> _tryAdaptivePartyQualityDowngrade() async {
    if (_partyAdaptiveQualitySwitching ||
        _isPartyHost ||
        _sources.length < 2 ||
        _selectedSource == null) {
      return;
    }
    final now = DateTime.now();
    _partyBufferIncidents.add(now);
    _partyBufferIncidents.removeWhere(
      (item) => now.difference(item) > const Duration(seconds: 25),
    );
    if (_partyBufferIncidents.length < 2) return;
    if (_lastPartyAdaptiveQualityChange != null &&
        now.difference(_lastPartyAdaptiveQualityChange!) <
            const Duration(seconds: 90)) {
      return;
    }

    final currentScore = _partySourceScore(_selectedSource!);
    final lower = _sources
        .where((source) =>
            source.url != _selectedSource!.url &&
            _partySourceScore(source) < currentScore)
        .toList()
      ..sort(
        (a, b) => _partySourceScore(b).compareTo(_partySourceScore(a)),
      );
    if (lower.isEmpty) return;

    _partyAdaptiveQualitySwitching = true;
    try {
      final next = lower.first;
      final target = _player.state.position;
      await _openSource(
        next,
        preservePosition: true,
        forcePlay: false,
        explicitPosition: target,
      );
      _lastPartyAdaptiveQualityChange = now;
      _partyBufferIncidents.clear();
      final session = _watchPartySession;
      if (session != null) {
        await _watchPartyService.updateMemberPlayback(
          sessionId: session.id,
          mediaId: widget.media.id,
          position: _player.state.position,
          buffering: _buffering,
          playing: false,
        );
      }
      if (mounted) {
        AppNotice.show(
          context,
          title: 'تحسين سلاسة المشاهدة',
          message: 'تم تخفيض الجودة تلقائياً إلى ${next.quality} بسبب ضعف الاتصال.',
          type: AppNoticeType.info,
        );
      }
    } catch (error) {
      debugPrint('[WatchParty] adaptive quality downgrade failed: $error');
    } finally {
      _partyAdaptiveQualitySwitching = false;
    }
  }

  void _schedulePartyResumeIfReady() {
    if (!_isPartyHost || !_partyPausedForBuffering || !_partyDesiredPlaying) {
      return;
    }
    if (!_allPartyMembersPlaybackReady) return;
    _partyResumeDebounceTimer?.cancel();
    _partyResumeDebounceTimer = Timer(const Duration(milliseconds: 650), () {
      unawaited(_resumePartyAfterBuffering());
    });
  }

  Future<void> _resumePartyAfterBuffering() async {
    final session = _watchPartySession;
    if (!mounted ||
        session == null ||
        !_isPartyHost ||
        !_partyPausedForBuffering ||
        !_partyDesiredPlaying ||
        !_allPartyMembersPlaybackReady) {
      return;
    }
    try {
      // نأخذ أبطأ موضع بين الأعضاء حتى لا نقفز أمام الشخص الذي كان يحمل.
      final positions = session.memberUids
          .map((uid) => _partyMemberPositions[uid])
          .whereType<int>()
          .where((value) => value >= 0)
          .toList();
      var targetMs = _player.state.position.inMilliseconds;
      if (positions.isNotEmpty) {
        targetMs = positions.reduce((a, b) => a < b ? a : b);
      }
      if (_duration.inMilliseconds > 0) {
        targetMs = targetMs.clamp(0, _duration.inMilliseconds).toInt();
      }
      final target = Duration(milliseconds: targetMs);
      if ((_player.state.position - target).inMilliseconds.abs() > 120) {
        await _player.seek(target);
      }
      final now = await _watchPartyService.serverNowMs();
      final executeAt = now + 850;
      await _watchPartyService.publishPlayback(
        sessionId: session.id,
        action: 'play',
        position: target,
        playing: true,
        playbackRate: _playbackRate,
        executeAtMs: executeAt,
      );
      _partyPausedForBuffering = false;
      _clearPartyOverlay();
      await _executePartyPlayAt(executeAt, target);
    } catch (error) {
      debugPrint('[WatchParty] buffered resume failed: $error');
    }
  }

  Future<void> _executePartyPlayAt(int executeAtMs, Duration basePosition) async {
    if (executeAtMs <= 0) {
      await _player.play();
      return;
    }
    final now = await _watchPartyService.serverNowMs();
    final waitMs = executeAtMs - now;
    if (waitMs > 0) {
      await Future<void>.delayed(Duration(milliseconds: waitMs));
    }
    if (!_player.state.playing) await _player.play();
  }

  Future<void> _softCorrectPartyDrift(int targetMs) async {
    if (_switchingSource || _scrubbing || _buffering || _partyPausedForBuffering) {
      return;
    }
    final localMs = _player.state.position.inMilliseconds;
    final signedDrift = targetMs - localMs;
    final absDrift = signedDrift.abs();

    // أقل من ربع ثانية لا يستحق أي تدخل؛ كثرة التصحيح بحد ذاتها تسبب jitter.
    if (absDrift < 250) return;

    // للفروقات المتوسطة نصحح ببطء شديد على عدة ثوانٍ. الفرق في السرعة
    // أقل من 1% لذلك لا يسبب تقطيعاً أو تغيراً مسموعاً تقريباً.
    if (absDrift <= 1800 && _player.state.playing) {
      final factor = signedDrift > 0 ? 1.0075 : .9925;
      final correctionRate = (_playbackRate * factor).clamp(.5, 2.0).toDouble();
      await _player.setRate(correctionRate);
      _partyDriftRestoreTimer?.cancel();
      _partyDriftRestoreTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && !_switchingSource) {
          unawaited(_player.setRate(_playbackRate));
        }
      });
      return;
    }

    // لا نعمل seek قاسياً أثناء التشغيل لمجرد heartbeat. الانحراف الكبير
    // يُعالج عند توقف/إعادة جاهزية الروم حتى يبقى الفيديو سلساً.
  }

  Future<void> _handleRemotePartyState(WatchPartyPlaybackState state) async {
    _pendingPartyState = state;
    if (state.action != 'system_pause') {
      _partyDesiredPlaying = state.playing;
    } else {
      _partyPausedForBuffering = true;
    }
    if (!_partyReady || _loading || _initializingPlayback || !mounted) return;
    if (state.sourceUid == _watchPartyService.currentUid) return;

    await _applyRemotePartyState(state);
  }

  Future<void> _applyRemotePartyState(
    WatchPartyPlaybackState state, {
    bool forceSync = false,
  }) async {
    if (!mounted || _partyApplyingRemote || _switchingSource || _scrubbing) {
      _pendingPartyState = state;
      return;
    }

    final remoteMedia = state.media;
    if (remoteMedia != null &&
        remoteMedia.id.isNotEmpty &&
        remoteMedia.id != widget.media.id) {
      await _navigateToRemotePartyMedia(remoteMedia);
      return;
    }

    // أوامر المشغل وخط الزمن تبقى خفيفة، بينما حالة buffering لكل عضو
    // تُدار عبر presence حتى لا نسبب seek أو jitter مستمر داخل الفيديو.
    _partyApplyingRemote = true;
    try {
      final isSpeedEvent = state.action == 'speed';
      final isSeekEvent = state.action == 'seek';
      final isPlayPauseEvent = state.action == 'play' ||
          state.action == 'pause' ||
          state.action == 'system_pause';
      final isInitialSync = state.action == 'sync' || forceSync;

      if ((isSpeedEvent || isInitialSync || isPlayPauseEvent) &&
          (_playbackRate - state.playbackRate).abs() > .001) {
        await _player.setRate(state.playbackRate);
        if (mounted) setState(() => _playbackRate = state.playbackRate);
      }

      final now = await _watchPartyService.serverNowMs();
      final elapsedMs = state.playing && state.updatedAtMs > 0
          ? (now - state.updatedAtMs).clamp(0, 5000).toInt()
          : 0;
      var targetMs = state.positionMs +
          (elapsedMs * state.playbackRate).round();
      if (_duration.inMilliseconds > 0) {
        targetMs = targetMs.clamp(0, _duration.inMilliseconds).toInt();
      } else {
        targetMs = targetMs.clamp(0, 1 << 31).toInt();
      }

      final localMs = _player.state.position.inMilliseconds;
      final drift = (localMs - targetMs).abs();

      // seek حقيقي يحصل فقط عند أمر من المستخدم، عند الدخول الأول، أو بعد
      // عودة اتصال عضو. لا توجد تصحيحات دورية قد تسبب تقطيعاً للفيديو.
      final shouldSeek = forceSync || isInitialSync || isSeekEvent;
      if (shouldSeek && drift > (isSeekEvent || forceSync ? 90 : 350)) {
        await _player.seek(Duration(milliseconds: targetMs));
        if (mounted && !_scrubbing) {
          setState(() => _position = Duration(milliseconds: targetMs));
        }
      } else if (state.action == 'heartbeat' && state.playing) {
        await _softCorrectPartyDrift(targetMs);
      }

      if (isSpeedEvent) {
        _pendingPartyState = state;
        return;
      }

      if (state.action == 'play' ||
          state.action == 'pause' ||
          state.action == 'system_pause' ||
          state.action == 'seek' ||
          isInitialSync) {
        if (state.playing) {
          if (!_player.state.playing) {
            if (state.executeAtMs > 0) {
              await _executePartyPlayAt(state.executeAtMs, Duration(milliseconds: targetMs));
            } else {
              await _player.play();
            }
          }
        } else {
          if (_player.state.playing) await _player.pause();
        }
      }
      if (state.action == 'system_pause') {
        _partyPausedForBuffering = true;
        if (mounted) {
          _showPartyOverlay(
            'تم إيقاف المشاهدة مؤقتاً حتى يصبح جميع الأعضاء جاهزين…',
            persistent: true,
          );
        }
      } else if (state.action == 'play') {
        _partyPausedForBuffering = false;
        _clearPartyOverlay();
      }
      _pendingPartyState = state;
    } catch (error) {
      debugPrint('[WatchParty] remote control apply failed: $error');
    } finally {
      _partyApplyingRemote = false;
    }
  }

  Future<void> _navigateToRemotePartyMedia(MediaItem media) async {
    if (!mounted || _partyHandoff) return;
    _partyHandoff = true;
    await _persistProgress();
    final connection = _watchPartyPresenceConnection;
    _watchPartyPresenceConnection = null;
    if (connection != null) await connection.handoff();
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      CinematyPageRoute(
        builder: (_) => PlayerScreen(
          media: media,
          watchPartySessionId: widget.watchPartySessionId,
        ),
      ),
    );
  }

  Future<void> _handlePartyPresence(
    List<WatchPartyPresence> presence,
  ) async {
    if (!mounted || !_partyReady) return;
    final currentUid = _watchPartyService.currentUid;

    for (final item in presence) {
      final previous = _partyPresenceStates[item.uid];
      _partyPresenceStates[item.uid] = item.state;
      _partyPlayerReadyStates[item.uid] = item.ready;
      _partyBufferingStates[item.uid] = item.buffering;
      _partyMemberPositions[item.uid] = item.positionMs;
      if (item.uid == currentUid || previous == null) continue;

      if (previous == 'active' && item.state == 'left') {
        _showPartyPresenceNotice(
          'غادر ${item.displayName} الروم',
          joined: false,
        );
      } else if (previous == 'left' && item.state == 'active') {
        _showPartyPresenceNotice(
          'انضم ${item.displayName} إلى الروم',
          joined: true,
        );
      }
    }

    if (!_partyInitialSyncDone && !_loading && !_initializingPlayback) {
      if (_allPartyMembersActive) {
        await _onPartyPlayerReady();
      }
      return;
    }

    // بعد بدء الجلسة: أي buffering عند أي عضو يوقف الجميع، ولا يعاد
    // التشغيل إلا بعد أن تصبح حالة كل عضو active + ready + !buffering.
    final session = _watchPartySession;
    if (session == null) return;
    final presenceByUid = <String, WatchPartyPresence>{
      for (final item in presence) item.uid: item,
    };
    final anyBuffering = session.memberUids.any(
      (uid) => presenceByUid[uid]?.buffering == true,
    );
    final anyUnavailable = session.memberUids.any(
      (uid) => presenceByUid[uid]?.active != true,
    );
    if ((anyBuffering || anyUnavailable) &&
        _partyDesiredPlaying &&
        !_partyPausedForBuffering) {
      _partyPausedForBuffering = true;
      if (_player.state.playing) await _player.pause();
      // النظام يسمح لهذا الحدث من أي عضو، لذلك حتى لو المضيف هو صاحب
      // الاتصال الضعيف يستطيع الطرف الآخر إيقاف خط الزمن فوراً.
      unawaited(_watchPartyService.publishSystemPause(
        sessionId: session.id,
        position: _player.state.position,
        playbackRate: _playbackRate,
        reason: anyBuffering ? 'member_buffering' : 'member_unavailable',
      ));
      _showPartyOverlay(
        anyBuffering
            ? 'تم إيقاف المشاهدة مؤقتاً حتى يصبح جميع الأعضاء جاهزين…'
            : 'توقفت المشاهدة مؤقتاً بسبب انقطاع اتصال أحد أعضاء الروم…',
        persistent: true,
      );
    } else if (!anyBuffering && !anyUnavailable) {
      _schedulePartyResumeIfReady();
    }
  }

  Future<void> _handlePartyRealtimeConnection(bool connected) async {
    final previous = _partyRealtimeConnected;
    _partyRealtimeConnected = connected;
    if (!connected && _partyReady && _partyDesiredPlaying) {
      _partyPausedForBuffering = true;
      if (_player.state.playing) await _player.pause();
      _showPartyOverlay(
        'توقفت المشاهدة مؤقتاً بسبب ضعف الاتصال بالروم…',
        persistent: true,
      );
      return;
    }
    if (previous == false && connected) {
      await _resyncAfterPartyReconnect();
    }
  }

  Future<void> _resyncAfterPartyReconnect() async {
    if (_partyReconnectSyncing || !_partyReady || !mounted) return;
    final session = _watchPartySession;
    if (session == null || session.ended) return;
    _partyReconnectSyncing = true;
    try {
      // المضيف يبقى على فيديوه الحالي ويحدّث خط الزمن في Firebase فقط.
      if (_isPartyHost) {
        await _watchPartyService.updateMemberPlayback(
          sessionId: session.id,
          mediaId: widget.media.id,
          position: _player.state.position,
          buffering: _buffering,
          playing: _player.state.playing,
        );
        if (!_partyPausedForBuffering) {
          await _watchPartyService.publishHeartbeat(
            sessionId: session.id,
            position: _player.state.position,
            playing: _partyDesiredPlaying,
            playbackRate: _playbackRate,
          );
        }
        return;
      }

      // العضو العائد يُلحق مرة واحدة بآخر موضع للروم ثم يكمل فيديوه بشكل
      // مستقل. لا توجد أي متابعة دورية تعمل seek بعد ذلك.
      final state = await _watchPartyService.loadPlayback(session.id);
      if (state != null) {
        if (state.action != 'system_pause') {
          _partyDesiredPlaying = state.playing;
        }
        await _applyRemotePartyState(state, forceSync: true);
      }
      await _watchPartyService.updateMemberPlayback(
        sessionId: session.id,
        mediaId: widget.media.id,
        position: _player.state.position,
        buffering: _buffering,
        playing: _player.state.playing,
      );
    } catch (error) {
      debugPrint('[WatchParty] reconnect sync failed: $error');
    } finally {
      _partyReconnectSyncing = false;
    }
  }

  void _showPartyPresenceNotice(
    String message, {
    required bool joined,
  }) {
    _partyPresenceNoticeTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _partyPresenceNotice = message;
      _partyPresenceNoticeJoined = joined;
    });
    _partyPresenceNoticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _partyPresenceNotice = null);
    });
  }

  Future<void> _handlePartyEnded() async {
    if (!mounted || !_partyReady) return;
    _partyReady = false;
    _partyDesiredPlaying = false;
    try {
      await _player.pause();
    } catch (_) {}
    _showPartyOverlay(
      'انتهت جلسة المشاهدة لأن المضيف غادر الروم.',
      persistent: true,
    );
  }

  void _showPartyOverlay(String message, {bool persistent = false}) {
    _partyMessageTimer?.cancel();
    if (mounted) setState(() => _partyOverlayMessage = message);
    if (!persistent) {
      _partyMessageTimer = Timer(const Duration(seconds: 5), () {
        if (mounted) {
          setState(() => _partyOverlayMessage = null);
        }
      });
    }
  }

  void _clearPartyOverlay() {
    _partyMessageTimer?.cancel();
    if (mounted) setState(() => _partyOverlayMessage = null);
  }

  bool _partyCanPlayPause() {
    final session = _watchPartySession;
    return session == null || _watchPartyService.canPlayPause(session);
  }

  bool _partyCanSeek() {
    final session = _watchPartySession;
    return session == null || _watchPartyService.canSeek(session);
  }

  bool _partyCanChangeEpisode() {
    final session = _watchPartySession;
    return session == null || _watchPartyService.canChangeEpisode(session);
  }

  bool _partyCanChangeSpeed() {
    final session = _watchPartySession;
    return session == null || _watchPartyService.canChangeSpeed(session);
  }

  void _partyPermissionDenied(String action) {
    AppNotice.show(
      context,
      title: 'التحكم مقيّد',
      message: 'المضيف عطّل صلاحية $action لأعضاء الروم.',
      type: AppNoticeType.info,
    );
  }

  Future<void> _showWatchPartyRoom() async {
    final sessionId = widget.watchPartySessionId;
    if (sessionId == null || sessionId.isEmpty) return;
    final leave = await WatchPartyRoomSheet.show(
      context,
      sessionId: sessionId,
    );
    if (leave && mounted) await _exitPlayer();
  }

  Future<void> _preparePartyExit() async {
    if (!_inWatchParty || _leavingParty || _partyHandoff) return;
    _leavingParty = true;
    final session = _watchPartySession;
    try {
      if (session != null && _isPartyHost) {
        await _watchPartyService.endSession(session);
      }
    } catch (_) {}
    final connection = _watchPartyPresenceConnection;
    _watchPartyPresenceConnection = null;
    if (connection != null) {
      try {
        await connection.leave();
      } catch (_) {}
    }
  }

  Future<void> _exitPlayer() async {
    await _persistProgress();
    await _preparePartyExit();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _load() async {
    try {
      _initializingPlayback = true;

      // اقرأ موضع الاستكمال قبل فتح أي مصدر. بهذه الطريقة لا تستطيع إشعارات
      // position/duration المؤقتة أثناء open أن تمسح أو تغيّر الموضع المحفوظ.
      await _libraryStore.load();
      if (_inWatchParty) {
        // داخل الروم تكون حالة Firebase هي المصدر الوحيد لموضع التشغيل.
        _startupResumeTarget = null;
        _position = Duration.zero;
      } else {
        final progress = _libraryStore.watchProgress(widget.media.id);
        if (progress != null && progress.positionMs >= 5000) {
          _startupResumeTarget = Duration(milliseconds: progress.positionMs);
          _position = _startupResumeTarget!;
          if (progress.durationMs > 0) {
            _duration = Duration(milliseconds: progress.durationMs);
          }
        } else {
          _startupResumeTarget = null;
        }
      }

      if (widget.localPath?.isNotEmpty == true) {
        _currentMediaUrl = widget.localPath!;
        await _openRawMedia(
          widget.localPath!,
          target: _startupResumeTarget,
          playAfterOpen: !_inWatchParty,
        );
        await _preparePreview(widget.localPath!);

        final downloaded = ref.read(downloadProvider).itemFor(widget.media.id);
        _subtitles = _localSubtitleSources(downloaded);
        if (_subtitles.isEmpty) {
          try {
            _subtitles = await _api.subtitlesFor(widget.media);
          } catch (_) {}
        }
      } else {
        final values = await Future.wait<dynamic>([
          _api.videoSources(widget.media.id),
          _api.subtitlesFor(widget.media).catchError(
                (_) => <SubtitleSource>[],
              ),
        ]);
        _sources = values[0] as List<VideoSource>;
        _subtitles = values[1] as List<SubtitleSource>;
        if (_sources.isEmpty) {
          throw Exception('لم يرجع المصدر رابط تشغيل صالح');
        }
        _selectedSource = _bestSource(_sources);
        await _openSource(
          _selectedSource!,
          preservePosition: false,
          forcePlay: !_inWatchParty,
          explicitPosition: _startupResumeTarget,
        );
      }

      await _selectArabicByDefault();
      await _player.setRate(_playbackRate);

      // تحقق نهائي بعد تجهيز الترجمة ومعدل التشغيل، لأن بعض روابط HLS
      // تعيد الموضع إلى الصفر بعد أول frame أو بعد اكتمال الـ manifest.
      if (_startupResumeTarget != null) {
        await _stabilizePlaybackPosition(
          _startupResumeTarget!,
          shouldPlay: !_inWatchParty,
        );
        _position = _player.state.position.inMilliseconds > 0
            ? _player.state.position
            : _startupResumeTarget!;
      }

      _initializingPlayback = false;
      _scheduleHide();
      if (mounted) {
        setState(() {
          _loading = false;
          _error = null;
        });
      }
      if (_inWatchParty) {
        unawaited(_onPartyPlayerReady());
      }
    } catch (e) {
      _initializingPlayback = false;
      if (mounted) {
        setState(() {
          _loading = false;
          _error = e.toString();
        });
      }
    }
  }

  List<SubtitleSource> _localSubtitleSources(DownloadItem? item) {
    if (kIsWeb || item == null || item.subtitles.isEmpty) return const <SubtitleSource>[];
    return item.subtitles
        .where((sub) => File(sub.localPath).existsSync())
        .map(
          (sub) => SubtitleSource(
            url: Uri.file(sub.localPath).toString(),
            language: sub.language,
            label: sub.label,
          ),
        )
        .toList();
  }

  Future<void> _loadEpisodes() async {
    if (_episodesLoading) return;
    _episodesLoading = true;
    if (mounted) setState(() {});
    try {
      final data = await _api.seasonsFor(
        widget.media,
        detailsRaw: widget.media.raw,
      );
      if (!mounted) return;
      setState(() {
        _seasons = data;
        _nextEpisode = _findNextEpisode(data);
      });
    } catch (_) {
      if (mounted) setState(() => _seasons = const <SeasonGroup>[]);
    } finally {
      _episodesLoading = false;
      if (mounted) setState(() {});
    }
  }

  Episode? _findNextEpisode(List<SeasonGroup> seasons) {
    final flat = seasons.expand((s) => s.episodes).toList();
    if (flat.isEmpty) return null;
    var index = flat.indexWhere((e) => e.id == widget.media.id);
    if (index < 0) {
      index = flat.indexWhere(
        (e) =>
            e.seasonNumber == (widget.media.season ?? -1) &&
            e.episodeNumber == (widget.media.episode ?? -1),
      );
    }
    if (index >= 0 && index + 1 < flat.length) return flat[index + 1];
    return null;
  }

  Future<void> _preparePreview(String url) async {
    _previewDisposeTimer?.cancel();
    _previewReady = false;
    _previewCache.clear();
    _previewGeneration++;
    _previewWarmupGeneration++;
    _previewWarmupStopRequested = true;
    _pendingPreviewTarget = null;
    _previewCaptureBusy = false;
    _lastPreviewCaptureAt = null;
    _previewBytes = null;
    _previewFallbackBytes = null;

    final old = _previewPlayer;
    _previewPlayer = null;
    _previewController = null;
    if (old != null) {
      try {
        await old.dispose();
      } catch (_) {}
    }

    final oldWarmup = _previewWarmupPlayer;
    _previewWarmupPlayer = null;
    _previewWarmupController = null;
    if (oldWarmup != null) {
      try {
        await oldWarmup.dispose();
      } catch (_) {}
    }

    await _openPreviewCacheDirectory();
    _previewWarmupStopRequested = false;

    // نجهز محرك المعاينة فور فتح الفيديو بدل انتظار أول لمسة من المستخدم.
    // هذا يلغي أغلب التأخير الذي كان يحصل عند أول سحب.
    unawaited(_primeInteractivePreviewEngine());

    if (_duration.inSeconds > 0) {
      unawaited(_startPreviewWarmup());
    }
  }

  String get _previewCacheKey {
    final raw = widget.media.id.toString().trim();
    if (raw.isEmpty) return 'media';
    return raw.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  Future<void> _openPreviewCacheDirectory() async {
    if (kIsWeb) {
      _previewCacheDirectory = null;
      _previewDiskBuckets.clear();
      return;
    }
    try {
      final root = await getTemporaryDirectory();
      final dir = Directory(
        '${root.path}${Platform.pathSeparator}cinematy_previews'
        '${Platform.pathSeparator}$_previewCacheKey',
      );
      if (!await dir.exists()) await dir.create(recursive: true);
      _previewCacheDirectory = dir;
      _previewDiskBuckets.clear();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        final match = RegExp(r'^(\d+)\.jpg$').firstMatch(name);
        if (match != null) {
          final bucket = int.tryParse(match.group(1)!);
          if (bucket != null) _previewDiskBuckets.add(bucket);
        }
      }
    } catch (_) {
      _previewCacheDirectory = null;
      _previewDiskBuckets.clear();
    }
  }

  int _previewBucketFor(Duration position) {
    if (position.isNegative) return 0;
    return position.inSeconds ~/ _previewStepSeconds;
  }

  Duration _previewTimeForBucket(int bucket) {
    final seconds = bucket * _previewStepSeconds;
    final maxSeconds = _duration.inSeconds > 0 ? _duration.inSeconds : seconds;
    return Duration(seconds: seconds.clamp(0, maxSeconds).toInt());
  }

  File? _previewFileForBucket(int bucket) {
    if (kIsWeb) return null;
    final dir = _previewCacheDirectory;
    if (dir == null) return null;
    return File('${dir.path}${Platform.pathSeparator}$bucket.jpg');
  }

  Future<Uint8List?> _readPreviewFromDisk(int bucket) async {
    if (!_previewDiskBuckets.contains(bucket)) return null;
    final file = _previewFileForBucket(bucket);
    if (file == null) return null;
    try {
      if (!await file.exists()) {
        _previewDiskBuckets.remove(bucket);
        return null;
      }
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      _rememberPreview(bucket, bytes);
      return bytes;
    } catch (_) {
      return null;
    }
  }

  void _rememberPreview(int bucket, Uint8List bytes) {
    _previewCache.remove(bucket);
    _previewCache[bucket] = bytes;
    while (_previewCache.length > _previewCacheLimit) {
      _previewCache.remove(_previewCache.keys.first);
    }
  }

  Future<void> _writePreviewToDisk(int bucket, Uint8List bytes) async {
    final file = _previewFileForBucket(bucket);
    if (file == null) return;
    try {
      await file.writeAsBytes(bytes, flush: false);
      _previewDiskBuckets.add(bucket);
    } catch (_) {}
  }

  Future<Player?> _ensurePreviewWarmupPlayer() async {
    if (_previewWarmupPlayer != null) return _previewWarmupPlayer;
    final url = _currentMediaUrl;
    if (url == null || url.isEmpty) return null;
    try {
      final player = Player();
      _previewWarmupPlayer = player;
      // media_kit لا يفك ترميز الفيديو للـ screenshot بدون VideoController مرتبط.
      _previewWarmupController = VideoController(player);
      await player.open(
        Media(
          url,
          httpHeaders: _currentMediaHeaders.isEmpty ? null : _currentMediaHeaders,
        ),
        play: false,
      );
      await player.setVolume(0);
      return player;
    } catch (_) {
      try {
        await _previewWarmupPlayer?.dispose();
      } catch (_) {}
      _previewWarmupPlayer = null;
      return null;
    }
  }

  Duration get _previewCenterPosition {
    // أثناء فتح المصدر أو استكمال المشاهدة قد تتأخر قيمة _position في الواجهة،
    // بينما Player نفسه يكون وصل فعلياً إلى موضع المستخدم. نعتمد الموضع الفعلي
    // حتى لا يبدأ تجهيز الـ thumbnails من الثانية صفر دائماً.
    final live = _player.state.position;
    if (live > Duration.zero) return live;
    if (_startupResumeTarget != null && _startupResumeTarget! > Duration.zero) {
      return _startupResumeTarget!;
    }
    return _position;
  }

  List<int> _previewWarmupOrder() {
    if (_duration.inSeconds <= 0) return const <int>[];
    final maxBucket = _previewBucketFor(_duration);
    final center = _previewBucketFor(_previewCenterPosition);
    final backBuckets = _previewBackWindowSeconds ~/ _previewStepSeconds;
    final forwardBuckets = _previewForwardWindowSeconds ~/ _previewStepSeconds;
    final nearStart = (center - backBuckets).clamp(0, maxBucket).toInt();
    final nearEnd = (center + forwardBuckets).clamp(0, maxBucket).toInt();
    final order = <int>[];
    final seen = <int>{};

    void add(int bucket) {
      if (bucket < 0 || bucket > maxBucket || !seen.add(bucket)) return;
      order.add(bucket);
    }

    // المرور الأول سريع وخشن: نغطي نافذة 5 دقائق للخلف و10 دقائق للأمام
    // بلقطة كل دقيقة. النتيجة: عند لمس أي مكان قريب يوجد غالباً Thumbnail جاهز فوراً.
    add(center);
    for (var d = _previewCoarseStepBuckets; ; d += _previewCoarseStepBuckets) {
      var added = false;
      if (center + d <= nearEnd) {
        add(center + d);
        added = true;
      }
      if (center - d >= nearStart) {
        add(center - d);
        added = true;
      }
      if (!added) break;
    }

    // المرور الثاني يملأ كل 15 ثانية داخل النافذة القريبة.
    for (var d = 1; ; d++) {
      var added = false;
      if (center + d <= nearEnd) {
        add(center + d);
        added = true;
      }
      if (center - d >= nearStart) {
        add(center - d);
        added = true;
      }
      if (!added) break;
    }

    // بعدها نكمل بقية الفيديو بالخلفية بدون تعطيل المستخدم.
    for (var bucket = nearEnd + 1; bucket <= maxBucket; bucket++) add(bucket);
    for (var bucket = nearStart - 1; bucket >= 0; bucket--) add(bucket);
    return order;
  }

  Future<void> _startPreviewWarmup() async {
    // Xtream series are single-origin progressive streams. Generating preview
    // thumbnails in a second hidden player competes with the main playback
    // connection and can cause short periodic stalls, so keep previews on-demand.
    if (_isXtreamPlayback) return;
    if (_previewWarmupRunning || _duration.inSeconds <= 0) return;
    final url = _currentMediaUrl;
    if (url == null || url.isEmpty) return;
    if (_previewCacheDirectory == null) {
      await _openPreviewCacheDirectory();
    }
    if (_previewWarmupRunning || _duration.inSeconds <= 0) return;

    _previewWarmupRunning = true;
    _previewWarmupStopRequested = false;
    final generation = ++_previewWarmupGeneration;
    try {
      final player = await _ensurePreviewWarmupPlayer();
      if (player == null) return;
      for (final bucket in _previewWarmupOrder()) {
        if (!mounted ||
            _previewWarmupStopRequested ||
            generation != _previewWarmupGeneration) {
          break;
        }
        if (_previewDiskBuckets.contains(bucket)) continue;

        // أثناء السحب نعطي الأولوية المطلقة لإصبع المستخدم ولا ننافسه على المعالج/الشبكة.
        while (_scrubbing &&
            mounted &&
            !_previewWarmupStopRequested &&
            generation == _previewWarmupGeneration) {
          await Future<void>.delayed(const Duration(milliseconds: 180));
        }
        if (!mounted ||
            _previewWarmupStopRequested ||
            generation != _previewWarmupGeneration) {
          break;
        }

        try {
          final bytes = await _capturePreviewFrame(
            player,
            _previewTimeForBucket(bucket),
          );
          if (_scrubbing) continue;
          if (bytes == null || bytes.isEmpty) continue;
          _rememberPreview(bucket, bytes);
          await _writePreviewToDisk(bucket, bytes);
        } catch (_) {
          // فشل لقطة واحدة لا يوقف تجهيز بقية الفيلم.
        }

        // استراحة صغيرة تمنع تجهيز الصور من التأثير على تشغيل الفيلم الأساسي.
        await Future<void>.delayed(const Duration(milliseconds: 45));
      }
    } finally {
      _previewWarmupRunning = false;
      if (mounted &&
          !_previewWarmupStopRequested &&
          generation != _previewWarmupGeneration &&
          _duration.inSeconds > 0) {
        unawaited(_startPreviewWarmup());
      }
    }
  }

  Future<void> _primeInteractivePreviewEngine() async {
    try {
      final player = await _ensurePreviewPlayer();
      if (player == null || !mounted) return;

      // ثبت المشغل المخفي حول مكان المشاهدة الحالي حتى أول seek يكون سريعاً.
      final target = _previewCenterPosition;
      if (target > Duration.zero) {
        await player.seek(target);
      }
      await player.play();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      await player.pause();

      // نخزن frame حقيقي من موضع المشاهدة الحالي كصورة فورية عند أول لمس،
      // ثم يتم استبدالها مباشرة بالـframe الدقيق المطلوب عند اكتماله.
      var bytes = await player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) {
        bytes = await player.screenshot(format: 'image/png');
      }
      if (bytes != null && bytes.isNotEmpty && mounted) {
        final bucket = _previewBucketFor(target);
        _rememberPreview(bucket, bytes);
        _previewFallbackBytes = bytes;
        unawaited(_writePreviewToDisk(bucket, bytes));
      }
    } catch (_) {
      // المعاينة لا يجب أن تؤثر على تشغيل الفيديو الأساسي.
    }
  }

  Uint8List? _nearestMemoryPreview(int bucket, {int maxDistance = 8}) {
    Uint8List? best;
    var bestDistance = maxDistance + 1;
    for (final entry in _previewCache.entries) {
      final distance = (entry.key - bucket).abs();
      if (distance < bestDistance) {
        bestDistance = distance;
        best = entry.value;
        if (distance == 0) break;
      }
    }
    return best ?? _previewFallbackBytes;
  }

  Future<Player?> _ensurePreviewPlayer() async {
    if (_previewPlayer != null && _previewReady) return _previewPlayer;
    final url = _currentMediaUrl;
    if (url == null || url.isEmpty) return null;
    try {
      final player = Player();
      _previewPlayer = player;
      // ربط VideoController ضروري حتى يبدأ libmpv بفك ترميز إطارات الفيديو.
      _previewController = VideoController(player);
      await player.open(
        Media(
          url,
          httpHeaders: _currentMediaHeaders.isEmpty ? null : _currentMediaHeaders,
        ),
        play: false,
      );
      await player.setVolume(0);
      _previewReady = true;
      return player;
    } catch (_) {
      _previewReady = false;
      try {
        await _previewPlayer?.dispose();
      } catch (_) {}
      _previewPlayer = null;
      return null;
    }
  }

  Future<void> _waitUntilSeekSettles(
    Player player,
    Duration target, {
    Duration timeout = const Duration(milliseconds: 1800),
  }) async {
    final toleranceMs = _duration.inSeconds > 0 ? 1800 : 2500;
    try {
      await player.stream.position.firstWhere((value) {
        return (value.inMilliseconds - target.inMilliseconds).abs() <=
            toleranceMs;
      }).timeout(timeout);
    } catch (_) {
      // بعض روابط HLS لا ترسل position فوراً بعد seek؛ نكمل بمحاولة تحقق ثانية.
    }
  }

  Future<void> _seekAndVerify(Player player, Duration target) async {
    if (target <= Duration.zero) return;
    await player.seek(target);
    await _waitUntilSeekSettles(player, target);

    // بعض المصادر تعيد الموضع بعد open/تغيير الجودة لحظة وصول أول frame.
    // نتحقق مرة ثانية ونثبت نفس الثانية المطلوبة إذا انحرف الموضع بوضوح.
    final actual = player.state.position;
    if ((actual.inMilliseconds - target.inMilliseconds).abs() > 2200) {
      await player.seek(target);
      await _waitUntilSeekSettles(
        player,
        target,
        timeout: const Duration(milliseconds: 1200),
      );
    }
  }

  Future<Uint8List?> _capturePreviewFrame(
    Player player,
    Duration target,
  ) async {
    try {
      // seek وحده لا يعني أن libmpv فك frame جديداً. إذا أخذنا screenshot مباشرة
      // يرجع غالباً آخر frame قديم (وفي حالتنا كان frame بداية الفيديو).
      await player.pause();
      await player.seek(target);

      // انتظر وصول الـ timeline فعلياً للموضع المطلوب. روابط HLS تحتاج keyframe
      // جديد قبل أن تتغير الصورة المعروضة.
      await _waitUntilSeekSettles(
        player,
        target,
        timeout: const Duration(milliseconds: 1500),
      );

      // شغّل بصمت مدة قصيرة حتى يتم فك أول frame حقيقي بعد الـ seek.
      await player.play();
      try {
        await player.stream.buffering
            .firstWhere((value) => value == false)
            .timeout(const Duration(milliseconds: 650));
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 110));
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 25));

      var bytes = await player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) {
        await player.play();
        await Future<void>.delayed(const Duration(milliseconds: 140));
        await player.pause();
        bytes = await player.screenshot(format: 'image/jpeg');
      }
      if (bytes == null || bytes.isEmpty) {
        bytes = await player.screenshot(format: 'image/png');
      }
      return bytes;
    } catch (_) {
      try {
        await player.pause();
      } catch (_) {}
      return null;
    }
  }

  Future<void> _selectArabicByDefault() async {
    if (_subtitles.isEmpty) return;
    SubtitleSource? arabic;
    for (final sub in _subtitles) {
      final label = '${sub.label} ${sub.language} ${sub.url}'.toLowerCase();
      if (label.contains('arab') ||
          label.contains('عرب') ||
          label.contains('_ar.') ||
          label.contains('/ar/') ||
          label.endsWith(' ar')) {
        arabic = sub;
        break;
      }
    }
    arabic ??= _subtitles.first;
    _selectedSubtitle = arabic;
    await _applySubtitle(arabic);
  }

  Future<void> _applySubtitle(SubtitleSource source) async {
    await _player.setSubtitleTrack(
      SubtitleTrack.uri(
        source.url,
        title: _subtitleLabel(source, _subtitles.indexOf(source)),
        language: source.language,
      ),
    );
  }

  VideoSource _bestSource(List<VideoSource> sources) {
    int score(VideoSource s) {
      final q = '${s.quality} ${s.resolution}'.toLowerCase();
      if (q.contains('2160')) return 2160;
      if (q.contains('1440')) return 1440;
      if (q.contains('1080')) return 1080;
      if (q.contains('720')) return 720;
      if (q.contains('480')) return 480;
      if (q.contains('360')) return 360;
      return 1;
    }

    final preferred = ref.read(appSettingsProvider).preferredVideoQuality;
    final exact = sources.where((s) => score(s) == preferred).toList();
    if (exact.isNotEmpty) return exact.first;

    // إذا الجودة المختارة غير متوفرة نأخذ أقرب جودة أقل منها لتجنب
    // تشغيل جودة أعلى من اختيار المستخدم واستهلاك إنترنت إضافي.
    final lower = sources.where((s) => score(s) < preferred).toList()
      ..sort((a, b) => score(b).compareTo(score(a)));
    if (lower.isNotEmpty) return lower.first;

    final higher = [...sources]..sort((a, b) => score(a).compareTo(score(b)));
    return higher.first;
  }

  Future<void> _waitForPlayableDuration({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (_player.state.duration > Duration.zero) return;
    try {
      await _player.stream.duration
          .firstWhere((value) => value > Duration.zero)
          .timeout(timeout);
    } catch (_) {}
  }

  Future<void> _stabilizePlaybackPosition(
    Duration target, {
    required bool shouldPlay,
  }) async {
    if (target <= Duration.zero) {
      if (shouldPlay) await _player.play();
      return;
    }

    await _waitForPlayableDuration();
    await _player.pause();

    // أكثر من محاولة مقصودة: بعض HLS يقبل seek أولاً ثم يعيده للصفر
    // عندما يصل أول keyframe أو يكتمل تحميل الـmanifest.
    const waits = <Duration>[
      Duration(milliseconds: 90),
      Duration(milliseconds: 220),
      Duration(milliseconds: 450),
      Duration(milliseconds: 850),
    ];

    for (var i = 0; i < waits.length; i++) {
      await _seekAndVerify(_player, target);
      if (shouldPlay) await _player.play();
      await Future<void>.delayed(waits[i]);

      final actual = _player.state.position;
      final tooFarBehind =
          actual.inMilliseconds < target.inMilliseconds - 1800;
      final unexpectedlyAhead =
          actual.inMilliseconds > target.inMilliseconds + 9000;
      if (!tooFarBehind && !unexpectedlyAhead) {
        return;
      }

      await _player.pause();
    }

    await _seekAndVerify(_player, target);
    if (shouldPlay) {
      await _player.play();
    } else {
      await _player.pause();
    }
  }

  Future<void> _openRawMedia(
    String url, {
    Duration? target,
    required bool playAfterOpen,
  }) async {
    _currentMediaHeaders = const <String, String>{};
    await _player.open(Media(url), play: false);
    await _waitForPlayableDuration();
    if (target != null && target > Duration.zero) {
      await _stabilizePlaybackPosition(
        target,
        shouldPlay: playAfterOpen,
      );
    } else if (playAfterOpen) {
      await _player.play();
    }
  }

  Future<Uint8List?> _captureCurrentFrameForSourceSwitch() async {
    try {
      var bytes = await _player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) {
        bytes = await _player.screenshot(format: 'image/png');
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> _openSource(
    VideoSource source, {
    required bool preservePosition,
    bool forcePlay = false,
    Duration? explicitPosition,
  }) async {
    // _position هو آخر موضع موثوق في الواجهة. state.position قد يرجع 0 مؤقتاً
    // أثناء فتح manifest جديد، لذلك لا نسمح له أن يمسح موضع المستخدم.
    final statePosition = _player.state.position;
    final oldPosition = explicitPosition ??
        (preservePosition
            ? (_position > Duration.zero
                ? _position
                : statePosition)
            : Duration.zero);
    final wasPlaying = forcePlay || _player.state.playing;
    final subtitle = _selectedSubtitle;

    if (preservePosition && oldPosition > Duration.zero) {
      await _libraryStore.saveProgress(widget.media, oldPosition, _duration);
      _sourceSwitchFrame = await _captureCurrentFrameForSourceSwitch();
    }

    _switchingSource = true;
    if (mounted) setState(() {});
    try {
      _currentMediaUrl = source.url;
      _currentMediaHeaders = source.headers;
      await _player.open(
        Media(
          source.url,
          httpHeaders: source.headers.isEmpty ? null : source.headers,
        ),
        play: false,
      );
      await _waitForPlayableDuration();

      if (oldPosition > Duration.zero) {
        await _stabilizePlaybackPosition(
          oldPosition,
          shouldPlay: false,
        );
      }

      await _player.setRate(_playbackRate);
      if (subtitle != null) {
        try {
          await _applySubtitle(subtitle);
        } catch (_) {}
      }

      // لا نبدأ التشغيل إلا بعد تثبيت نفس الثانية. ثم نراقب أول ثانية
      // لأن بعض الخوادم تعيد الموضع للصفر بعد بدء فك الترميز.
      if (oldPosition > Duration.zero) {
        await _stabilizePlaybackPosition(
          oldPosition,
          shouldPlay: wasPlaying,
        );
      } else if (wasPlaying) {
        await _player.play();
      } else {
        await _player.pause();
      }

      if (!wasPlaying) await _player.pause();

      await _preparePreview(source.url);

      if (mounted) {
        setState(() {
          final actual = _player.state.position;
          _position = oldPosition > Duration.zero
              ? (actual.inMilliseconds >= oldPosition.inMilliseconds - 1800
                  ? actual
                  : oldPosition)
              : actual;
          _duration = _player.state.duration > Duration.zero
              ? _player.state.duration
              : _duration;
          _selectedSource = source;
        });
      }
    } finally {
      _switchingSource = false;
      _sourceSwitchFrame = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _persistProgress() async {
    if (_initializingPlayback || _switchingSource) return;
    if (_duration.inMilliseconds <= 0 || _position.inMilliseconds <= 0) return;
    // Never erase the last position just because playback reached the end.
    // Re-opening the same movie/episode must still restore the last watched
    // second instead of silently starting from zero.
    await _libraryStore.saveProgress(widget.media, _position, _duration);
  }

  void _toggleControls() {
    if (!mounted) return;
    setState(() => _controls = !_controls);
    if (_controls) _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted &&
          _player.state.playing &&
          !_scrubbing &&
          !_nextEpisodeVisible) {
        setState(() => _controls = false);
      }
    });
  }

  Future<void> _togglePlayback() async {
    if (_inWatchParty && !_partyCanPlayPause()) {
      _partyPermissionDenied('التشغيل والإيقاف');
      return;
    }
    final shouldPlay = _inWatchParty
        ? !_partyDesiredPlaying
        : !_player.state.playing;
    if (_inWatchParty && _partyReady && _watchPartySession != null) {
      _partyDesiredPlaying = shouldPlay;
      if (shouldPlay) {
        if (!_allPartyMembersPlaybackReady && _partyInitialSyncDone) {
          _partyPausedForBuffering = true;
          _showPartyOverlay(
            'بانتظار جاهزية جميع أعضاء الروم قبل التشغيل…',
            persistent: true,
          );
          _schedulePartyResumeIfReady();
          return;
        }
        try {
          final now = await _watchPartyService.serverNowMs();
          final executeAt = now + 220;
          unawaited(_watchPartyService.publishPlayback(
            sessionId: _watchPartySession!.id,
            action: 'play',
            position: _player.state.position,
            playing: true,
            playbackRate: _playbackRate,
            executeAtMs: executeAt,
          ));
          await _executePartyPlayAt(executeAt, _player.state.position);
        } catch (_) {
          await _player.play();
        }
      } else {
        // إيقاف المستخدم يلغي أي استئناف تلقائي متعلق بالـ buffering.
        _partyPausedForBuffering = false;
        _partyResumeDebounceTimer?.cancel();
        _clearPartyOverlay();
        // الإيقاف محلياً فوراً، وإرسال الحدث بالخلفية بدون انتظار الشبكة.
        await _player.pause();
        unawaited(_watchPartyService.publishPlayback(
          sessionId: _watchPartySession!.id,
          action: 'pause',
          position: _player.state.position,
          playing: false,
          playbackRate: _playbackRate,
        ));
      }
    } else {
      if (shouldPlay) {
        final trusted = _position;
        if (trusted.inMilliseconds >= 5000) {
          // Always anchor play/resume to our last trusted position. Some HLS
          // streams reset to zero exactly when play() is called after a stall
          // or end-of-buffer state, even though state.position looked correct
          // one line earlier.
          await _stabilizePlaybackPosition(trusted, shouldPlay: true);
        } else {
          await _player.play();
        }
      } else {
        await _persistProgress();
        await _player.pause();
      }
    }
    _scheduleHide();
  }

  Future<void> _setPlaybackRate(double speed) async {
    if (_inWatchParty && !_partyCanChangeSpeed()) {
      _partyPermissionDenied('سرعة التشغيل');
      return;
    }
    await _player.setRate(speed);
    if (mounted) setState(() => _playbackRate = speed);
    if (_inWatchParty && _partyReady && _watchPartySession != null) {
      try {
        await _watchPartyService.publishPlayback(
          sessionId: _watchPartySession!.id,
          action: 'speed',
          position: _player.state.position,
          playing: _partyDesiredPlaying,
          playbackRate: speed,
        );
      } catch (_) {}
    }
  }

  Future<void> _seekRelative(
    int seconds, {
    Alignment? feedbackAlignment,
  }) async {
    if (_inWatchParty && !_partyCanSeek()) {
      _partyPermissionDenied('التقديم والرجوع');
      return;
    }
    final max = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds
        : _position.inMilliseconds + 10000;
    final target = (_position.inMilliseconds + seconds * 1000)
        .clamp(0, max)
        .toInt();
    final targetDuration = Duration(milliseconds: target);
    await _player.seek(targetDuration);
    if (mounted) setState(() => _position = targetDuration);
    unawaited(_persistProgress());
    if (feedbackAlignment != null) {
      _showSeekFeedback(
        seconds > 0 ? '+${seconds.abs()} ثانية' : '-${seconds.abs()} ثانية',
        feedbackAlignment,
      );
    }
    if (_inWatchParty && _partyReady && _watchPartySession != null) {
      try {
        await _watchPartyService.publishPlayback(
          sessionId: _watchPartySession!.id,
          action: 'seek',
          position: targetDuration,
          playing: _partyDesiredPlaying,
          playbackRate: _playbackRate,
        );
      } catch (_) {}
    }
    _scheduleHide();
  }

  void _doubleTapAt(TapDownDetails details) {
    final width = MediaQuery.sizeOf(context).width;
    final isRight = details.localPosition.dx > width / 2;
    // نحافظ على السلوك المتعارف عليه في المشغلات: يمين = تقديم، يسار = رجوع
    // حتى لو كانت واجهة التطبيق RTL.
    final seconds = isRight ? 10 : -10;
    unawaited(
      _seekRelative(
        seconds,
        feedbackAlignment:
            isRight ? Alignment.centerRight : Alignment.centerLeft,
      ),
    );
  }

  void _showSeekFeedback(String text, Alignment alignment) {
    _seekFeedbackTimer?.cancel();
    setState(() {
      _seekFeedback = text;
      _seekFeedbackAlignment = alignment;
      _seekFeedbackSerial++;
      _controls = true;
    });
    _seekFeedbackTimer = Timer(const Duration(milliseconds: 780), () {
      if (mounted) setState(() => _seekFeedback = null);
    });
  }

  void _previewAt(double value) {
    final maxMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds
        : value.toInt();
    final target = Duration(
      milliseconds: value.round().clamp(0, maxMs).toInt(),
    );
    if (mounted) {
      setState(() {
        _position = target;
        _previewPosition = target;
        _scrubbing = true;
        _controls = true;
      });
    }

    final bucket = _previewBucketFor(target);
    final cached = _previewCache.remove(bucket);
    if (cached != null) {
      _previewCache[bucket] = cached;
      if (mounted) setState(() => _previewBytes = cached);
    } else {
      // اعرض أقرب frame حقيقي متوفر فوراً بدل نافذة فارغة، ثم استبدله
      // بالـframe الدقيق المطلوب بمجرد وصوله من الكاش/المشغل المخفي.
      final nearest = _nearestMemoryPreview(bucket);
      if (mounted) setState(() => _previewBytes = nearest);
      unawaited(_loadDiskPreviewForCurrentTarget(bucket));
    }

    _pendingPreviewTarget = target;
    _schedulePreviewCapture();
  }

  Future<void> _loadDiskPreviewForCurrentTarget(int bucket) async {
    final bytes = await _readPreviewFromDisk(bucket);
    if (!mounted || !_scrubbing || bytes == null) return;
    if (_previewBucketFor(_previewPosition) != bucket) return;
    setState(() => _previewBytes = bytes);
  }

  void _schedulePreviewCapture() {
    if (!_scrubbing || _previewCaptureBusy || _previewTimer?.isActive == true) {
      return;
    }
    final now = DateTime.now();
    final sinceLast = _lastPreviewCaptureAt == null
        ? 999
        : now.difference(_lastPreviewCaptureAt!).inMilliseconds;
    final waitMs = (35 - sinceLast).clamp(0, 35).toInt();
    _previewTimer = Timer(Duration(milliseconds: waitMs), _drainPreviewCapture);
  }

  Future<void> _drainPreviewCapture() async {
    if (!_scrubbing || _previewCaptureBusy) return;
    final requestedTarget = _pendingPreviewTarget;
    if (requestedTarget == null) return;
    _pendingPreviewTarget = null;
    _previewCaptureBusy = true;
    final generation = _previewGeneration;
    final bucket = _previewBucketFor(requestedTarget);
    final target = _previewTimeForBucket(bucket);

    try {
      final cached = _previewCache.remove(bucket);
      if (cached != null) {
        _previewCache[bucket] = cached;
        if (mounted &&
            _scrubbing &&
            generation == _previewGeneration &&
            _previewBucketFor(_previewPosition) == bucket) {
          setState(() => _previewBytes = cached);
        }
        return;
      }

      final disk = await _readPreviewFromDisk(bucket);
      if (disk != null) {
        if (mounted &&
            _scrubbing &&
            generation == _previewGeneration &&
            _previewBucketFor(_previewPosition) == bucket) {
          setState(() => _previewBytes = disk);
        }
        return;
      }

      final previewPlayer = await _ensurePreviewPlayer();
      if (previewPlayer == null ||
          !_scrubbing ||
          generation != _previewGeneration) {
        return;
      }

      final bytes = await _capturePreviewFrame(previewPlayer, target);
      if (!_scrubbing || generation != _previewGeneration) return;
      if (bytes == null || bytes.isEmpty) return;

      _rememberPreview(bucket, bytes);
      unawaited(_writePreviewToDisk(bucket, bytes));
      if (mounted &&
          _scrubbing &&
          generation == _previewGeneration &&
          _previewBucketFor(_previewPosition) == bucket) {
        setState(() => _previewBytes = bytes);
      }
    } catch (_) {
      // المعاينة ميزة مساعدة ولا ينبغي أن تؤثر على التشغيل الأساسي.
    } finally {
      _previewCaptureBusy = false;
      _lastPreviewCaptureAt = DateTime.now();
      if (_scrubbing && _pendingPreviewTarget != null) {
        _schedulePreviewCapture();
      }
    }
  }

  Future<void> _finishScrub(double value) async {
    _previewTimer?.cancel();
    _previewGeneration++;
    _pendingPreviewTarget = null;
    if (_inWatchParty && !_partyCanSeek()) {
      if (mounted) {
        setState(() {
          _position = _player.state.position;
          _scrubbing = false;
          _previewBytes = null;
        });
      }
      _partyPermissionDenied('سحب شريط التقدم');
      return;
    }
    final target = Duration(milliseconds: value.toInt());
    await _player.seek(target);
    if (mounted) {
      setState(() {
        _position = target;
        _scrubbing = false;
        _previewBytes = null;
      });
    }
    if (_inWatchParty && _partyReady && _watchPartySession != null) {
      try {
        await _watchPartyService.publishPlayback(
          sessionId: _watchPartySession!.id,
          action: 'seek',
          position: target,
          playing: _partyDesiredPlaying,
          playbackRate: _playbackRate,
        );
      } catch (_) {}
    }
    _previewDisposeTimer?.cancel();
    // نبقي مشغل المعاينة مجهزاً طوال جلسة المشاهدة. التخلص منه بعد 12 ثانية
    // كان يجعل أول Thumbnail بعد كل فترة انتظار بطيئاً جداً.
    unawaited(_startPreviewWarmup());
    _handleNearEnd(target);
    unawaited(_persistProgress());
    _scheduleHide();
  }

  void _handleNearEnd(Duration position) {
    final next = _nextEpisode;
    if (next == null || _duration.inMilliseconds <= 0) {
      _hideNextEpisodeCountdown();
      return;
    }

    final remainingMs = _duration.inMilliseconds - position.inMilliseconds;
    final shouldShow = position > Duration.zero &&
        remainingMs >= 0 &&
        remainingMs <= 10000;

    if (!shouldShow) {
      _nextEpisodeDismissed = false;
      _hideNextEpisodeCountdown();
      return;
    }
    if (_nextEpisodeDismissed) return;

    final progress = ((10000 - remainingMs) / 10000)
        .clamp(0.0, 1.0)
        .toDouble();
    if (!_nextEpisodeVisible) {
      setState(() {
        _nextEpisodeVisible = true;
        _nextEpisodeProgress = progress;
        _controls = true;
      });
    } else if ((_nextEpisodeProgress - progress).abs() >= .004) {
      setState(() => _nextEpisodeProgress = progress);
    }

    // التقدم مربوط بزمن الفيديو نفسه: يتوقف إذا توقف الفيديو أو حدث buffering،
    // ولا يسبق نهاية الحلقة بسبب مؤقت مستقل عن المشغل.
    if (progress >= .995 &&
        !_navigatingNext &&
        (!_inWatchParty || _isPartyHost)) {
      _goToNextEpisode();
    }
  }

  void _hideNextEpisodeCountdown() {
    if (mounted && (_nextEpisodeVisible || _nextEpisodeProgress != 0)) {
      setState(() {
        _nextEpisodeVisible = false;
        _nextEpisodeProgress = 0;
      });
    }
  }

  void _dismissNextEpisodeCountdown() {
    _nextEpisodeDismissed = true;
    _hideNextEpisodeCountdown();
  }

  Future<void> _goToNextEpisode() async {
    final next = _nextEpisode;
    if (next == null || _navigatingNext || !mounted) return;
    if (_inWatchParty && !_partyCanChangeEpisode()) {
      _partyPermissionDenied('تغيير الحلقة');
      return;
    }
    _navigatingNext = true;
    await _persistProgress();
    if (!mounted) return;
    await _goToEpisode(next);
  }

  Future<void> _goToEpisode(Episode episode) async {
    if (!mounted) return;
    await _persistProgress();
    if (!mounted) return;
    if (_inWatchParty && !_partyCanChangeEpisode()) {
      _partyPermissionDenied('تغيير الحلقة');
      return;
    }
    final media = _episodeMedia(episode);
    if (_inWatchParty && _partyReady && _watchPartySession != null) {
      _partyDesiredPlaying = true;
      try {
        await _watchPartyService.publishPlayback(
          sessionId: _watchPartySession!.id,
          action: 'media',
          position: Duration.zero,
          playing: true,
          playbackRate: _playbackRate,
          media: media,
        );
      } catch (_) {}
      final connection = _watchPartyPresenceConnection;
      _watchPartyPresenceConnection = null;
      _partyHandoff = true;
      if (connection != null) await connection.handoff();
    }
    if (!mounted) return;
    final downloaded = ref.read(downloadProvider).itemFor(episode.id);
    // Keep immersive fullscreen active while replacing one episode with another.
    // Otherwise dispose() of the old player restores edge-to-edge after the new
    // player already entered immersive mode, causing the notification/status bar
    // to flash or remain visible.
    _episodeHandoff = true;
    await SystemChrome.setPreferredOrientations(
      const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight],
    );
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      CinematyPageRoute(
        builder: (_) => PlayerScreen(
          media: media,
          localPath: _inWatchParty ? null : downloaded?.localPath,
          watchPartySessionId: widget.watchPartySessionId,
        ),
      ),
    );
  }

  MediaItem _episodeMedia(Episode episode) {
    final seriesTitle = (widget.media.raw['_seriesTitle'] ?? '')
        .toString()
        .trim();
    final fallbackSeriesTitle = widget.media.title.split('•').first.trim();
    final title = seriesTitle.isNotEmpty ? seriesTitle : fallbackSeriesTitle;
    final rawRootId = (widget.media.raw['_seriesId'] ??
            widget.media.raw['rootSeries'] ??
            widget.media.raw['rootSeriesNb'] ??
            '')
        .toString()
        .trim();
    final rootId = rawRootId.isNotEmpty ? rawRootId : widget.media.id;
    final seriesPoster = (widget.media.raw['_seriesPoster'] ?? '')
        .toString()
        .trim();
    final seriesBackdrop = (widget.media.raw['_seriesBackdrop'] ?? '')
        .toString()
        .trim();
    return MediaItem(
      id: episode.id,
      title: '$title • ${episode.title}',
      description: episode.description,
      posterUrl: episode.posterUrl.isNotEmpty
          ? episode.posterUrl
          : widget.media.posterUrl,
      backdropUrl: widget.media.backdropUrl,
      isSeries: true,
      season: episode.seasonNumber,
      episode: episode.episodeNumber,
      raw: {
        ...widget.media.raw,
        ...episode.raw,
        'rootSeries': rootId,
        'rootSeriesNb': rootId,
        '_seriesId': rootId,
        '_seriesTitle': title,
        '_seriesDescription': widget.media.raw['_seriesDescription'] ?? widget.media.description,
        '_seriesPoster': seriesPoster.isNotEmpty ? seriesPoster : widget.media.posterUrl,
        '_seriesBackdrop': seriesBackdrop.isNotEmpty ? seriesBackdrop : widget.media.backdropUrl,
        '_seriesYear': widget.media.raw['_seriesYear'] ?? widget.media.year,
        '_seriesRating': widget.media.raw['_seriesRating'] ?? widget.media.rating,
      },
    );
  }

  void _cycleFit() {
    setState(() {
      if (_videoFit == BoxFit.contain) {
        _videoFit = BoxFit.cover;
      } else if (_videoFit == BoxFit.cover) {
        _videoFit = BoxFit.fill;
      } else {
        _videoFit = BoxFit.contain;
      }
      _controls = true;
    });
    _scheduleHide();
  }

  String get _fitLabel {
    if (_videoFit == BoxFit.cover) return 'ملء وقص';
    if (_videoFit == BoxFit.fill) return 'تمديد';
    return 'احتواء';
  }

  IconData get _fitIcon {
    if (_videoFit == BoxFit.cover) return Icons.crop_16_9_rounded;
    if (_videoFit == BoxFit.fill) return Icons.aspect_ratio_rounded;
    return Icons.fit_screen_rounded;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hideTimer?.cancel();
    _previewTimer?.cancel();
    _progressTimer?.cancel();
    _previewDisposeTimer?.cancel();
    _seekFeedbackTimer?.cancel();
    _partyHeartbeatTimer?.cancel();
    _partyMessageTimer?.cancel();
    _partyPresenceNoticeTimer?.cancel();
    _partyDriftRestoreTimer?.cancel();
    _partyResumeDebounceTimer?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _bufferingSub?.cancel();
    _partySessionSub?.cancel();
    _partyPlaybackSub?.cancel();
    _partyPresenceSub?.cancel();
    _partyEndedSub?.cancel();
    _partyConnectionSub?.cancel();
    final partyConnection = _watchPartyPresenceConnection;
    _watchPartyPresenceConnection = null;
    if (partyConnection != null) {
      if (_partyHandoff) {
        unawaited(partyConnection.handoff());
      } else {
        unawaited(partyConnection.leave());
      }
    }
    if (_inWatchParty &&
        !_partyHandoff &&
        !_leavingParty &&
        _isPartyHost &&
        _watchPartySession != null) {
      unawaited(_watchPartyService.endSession(_watchPartySession!));
    }
    unawaited(_persistProgress());
    _previewWarmupStopRequested = true;
    _previewWarmupGeneration++;
    _previewController = null;
    _previewWarmupController = null;
    _previewPlayer?.dispose();
    _previewWarmupPlayer?.dispose();
    _player.dispose();
    if (!_episodeHandoff) {
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final subtitle = ref.watch(subtitleSettingsProvider);
    final shadowColor = subtitle.outlineColor.withOpacity(subtitle.outlineOpacity);
    final shadows = List<Shadow>.generate(
      subtitle.outlineWidth <= 0 ? 0 : 8,
      (i) {
        final a = i * 0.785398;
        final d = subtitle.outlineWidth;
        return Shadow(
          color: shadowColor,
          blurRadius: .45,
          offset: Offset(d * _cos(a), d * _sin(a)),
        );
      },
    );

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleControls,
        onDoubleTapDown: _doubleTapAt,
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 260),
              child: Video(
                key: ValueKey(_videoFit),
                controller: _controller,
                fit: _videoFit,
                controls: NoVideoControls,
                subtitleViewConfiguration: SubtitleViewConfiguration(
                  style: TextStyle(
                    fontFamily: subtitle.fontFamily,
                    fontSize: subtitle.fontSize,
                    color: subtitle.textColor,
                    height: 1.35,
                    shadows: shadows,
                    backgroundColor: subtitle.backgroundEnabled
                        ? subtitle.backgroundColor.withOpacity(
                            subtitle.backgroundOpacity,
                          )
                        : Colors.transparent,
                  ),
                  textAlign: TextAlign.center,
                  padding: const EdgeInsets.fromLTRB(32, 24, 32, 42),
                ),
              ),
            ),
            if (_switchingSource && _sourceSwitchFrame != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: Image.memory(
                    _sourceSwitchFrame!,
                    fit: _videoFit,
                    gaplessPlayback: true,
                  ),
                ),
              ),
            if (_loading)
              const _PlayerLoadingOverlay(label: 'جاري تجهيز المشاهدة…')
            else if (_switchingSource)
              const _QualitySwitchHint()
            else if (_buffering && _error == null)
              const _PlayerBufferingHint(),
            _DoubleTapFeedback(
              text: _seekFeedback,
              alignment: _seekFeedbackAlignment,
              serial: _seekFeedbackSerial,
            ),
            if (_inWatchParty && _partyOverlayMessage != null)
              SafeArea(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 66),
                    child: _WatchPartyStatusPill(
                      message: _partyOverlayMessage!,
                    ),
                  ),
                ),
              ),
            if (_inWatchParty && _partyPresenceNotice != null)
              SafeArea(
                child: Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 68, right: 18),
                    child: _WatchPartyPresenceNotice(
                      message: _partyPresenceNotice!,
                      joined: _partyPresenceNoticeJoined,
                    ),
                  ),
                ),
              ),
            AnimatedOpacity(
              duration: const Duration(milliseconds: 220),
              opacity: _controls ? 1 : 0,
              child: IgnorePointer(
                ignoring: !_controls,
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0xBC000000),
                        Color(0x08000000),
                        Color(0xBC000000),
                      ],
                      stops: [0, .48, 1],
                    ),
                  ),
                  child: SafeArea(
                    child: Column(
                      children: [
                        _buildTopControls(),
                        const Spacer(),
                        _buildCenterControls(),
                        const Spacer(),
                        _buildBottomControls(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_nextEpisodeVisible && _nextEpisode != null)
              SafeArea(
                child: Align(
                  alignment: Alignment.bottomRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 22, bottom: 74),
                    child: _NextEpisodeButton(
                      episode: _nextEpisode!,
                      progress: _nextEpisodeProgress,
                      onTap: _goToNextEpisode,
                      onCancel: _dismissNextEpisodeCountdown,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopControls() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Row(
            children: [
              _TinyPlayerAction(
                icon: Icons.arrow_forward_ios_rounded,
                tooltip: 'رجوع',
                onTap: () => unawaited(_exitPlayer()),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.media.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 16,
                      ),
                    ),
                    if (widget.media.isSeries &&
                        ((widget.media.season ?? 0) > 0 ||
                            (widget.media.episode ?? 0) > 0))
                      Text(
                        [
                          if ((widget.media.season ?? 0) > 0)
                            'الموسم ${widget.media.season}',
                          if ((widget.media.episode ?? 0) > 0)
                            'الحلقة ${widget.media.episode}',
                        ].join(' • '),
                        style: TextStyle(
                          color: Colors.white.withOpacity(.52),
                          fontSize: 11,
                        ),
                      ),
                  ],
                ),
              ),
              if (_inWatchParty)
                _TinyPlayerAction(
                  icon: Icons.groups_2_rounded,
                  tooltip: 'إدارة الروم',
                  onTap: () => unawaited(_showWatchPartyRoom()),
                ),
              if (widget.media.isSeries)
                _TinyPlayerAction(
                  icon: Icons.video_library_rounded,
                  tooltip: 'الحلقات والمواسم',
                  onTap: _showEpisodes,
                ),
              _TinyPlayerAction(
                icon: Icons.subtitles_rounded,
                tooltip: 'الترجمة',
                onTap: _showSubtitles,
              ),
              _TinyPlayerAction(
                icon: Icons.text_fields_rounded,
                tooltip: 'شكل الترجمة',
                onTap: () => Navigator.push(
                  context,
                  CinematyPageRoute(
                    builder: (_) => const SubtitleSettingsScreen(),
                  ),
                ),
              ),
              _SpeedAction(
                rate: _playbackRate,
                onTap: _showSpeed,
              ),
              _TinyPlayerAction(
                icon: _fitIcon,
                tooltip: 'طريقة عرض الفيديو: $_fitLabel',
                onTap: _cycleFit,
              ),
              if (widget.localPath == null)
                _TinyPlayerAction(
                  icon: Icons.high_quality_rounded,
                  tooltip: 'الجودة',
                  onTap: _showQuality,
                ),
            ],
          ),
        ),
      );

  Widget _buildCenterControls() => Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _RoundPlayerButton(
              icon: Icons.replay_10_rounded,
              size: 52,
              onTap: () => unawaited(
                _seekRelative(
                  -10,
                  feedbackAlignment: Alignment.centerLeft,
                ),
              ),
            ),
            const SizedBox(width: 28),
            StreamBuilder<bool>(
              stream: _player.stream.playing,
              initialData: _player.state.playing,
              builder: (_, snap) => _RoundPlayerButton(
                icon: snap.data == true
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
                size: 72,
                filled: true,
                onTap: () => unawaited(_togglePlayback()),
              ),
            ),
            const SizedBox(width: 28),
            _RoundPlayerButton(
              icon: Icons.forward_10_rounded,
              size: 52,
              onTap: () => unawaited(
                _seekRelative(
                  10,
                  feedbackAlignment: Alignment.centerRight,
                ),
              ),
            ),
          ],
        ),
      );

  Widget _buildBottomControls() => Padding(
        padding: const EdgeInsets.fromLTRB(22, 0, 22, 14),
        child: Column(
          children: [
            _ProgressScrubber(
              position: _position,
              duration: _duration,
              scrubbing: _scrubbing,
              previewBytes: _previewBytes,
              previewPosition: _previewPosition,
              onChanged: _previewAt,
              onChangeEnd: _finishScrub,
            ),
            const SizedBox(height: 3),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Row(
                children: [
                  Text(
                    '${formatDuration(_position)} / ${formatDuration(_duration)}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '${_playbackRate.toStringAsFixed(_playbackRate == _playbackRate.roundToDouble() ? 0 : 2)}x • $_fitLabel',
                    style: TextStyle(
                      color: Colors.white.withOpacity(.48),
                      fontSize: 10.5,
                    ),
                  ),
                  if (_selectedSource != null) ...[
                    const SizedBox(width: 10),
                    Text(
                      _selectedSource!.quality,
                      style: TextStyle(
                        color: Colors.white.withOpacity(.68),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      );

  double _sin(double x) {
    const v = [0.0, .7071, 1.0, .7071, 0.0, -.7071, -1.0, -.7071];
    return v[((x / .785398).round()) % 8];
  }

  double _cos(double x) {
    const v = [1.0, .7071, 0.0, -.7071, -1.0, -.7071, 0.0, .7071];
    return v[((x / .785398).round()) % 8];
  }

  void _showQuality() {
    if (_sources.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _QualitySheet(
        sources: _sources,
        selected: _selectedSource,
        onSelected: (source) async {
          Navigator.pop(context);
          if (source.url == _selectedSource?.url) return;
          await _openSource(source, preservePosition: true);
          if (_inWatchParty && _watchPartySession != null) {
            try {
              final roomState = await _watchPartyService.loadPlayback(_watchPartySession!.id);
              if (roomState != null) await _applyRemotePartyState(roomState, forceSync: true);
            } catch (_) {}
          }
        },
      ),
    );
  }

  void _showSubtitles() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _PlayerSheet(
        title: 'الترجمة',
        subtitle: 'اختر ملف الترجمة بدون إيقاف المشاهدة',
        children: [
          _SheetChoiceTile(
            icon: Icons.subtitles_off_rounded,
            title: 'بدون ترجمة',
            selected: _selectedSubtitle == null,
            onTap: () async {
              Navigator.pop(context);
              setState(() => _selectedSubtitle = null);
              await _player.setSubtitleTrack(SubtitleTrack.no());
            },
          ),
          ..._subtitles.asMap().entries.map((entry) {
            final sub = entry.value;
            final label = _subtitleLabel(sub, entry.key);
            return _SheetChoiceTile(
              icon: Icons.closed_caption_rounded,
              title: label,
              subtitle: sub.url.startsWith('file:')
                  ? 'محفوظة مع التنزيل'
                  : 'ملف ترجمة خارجي',
              selected: _selectedSubtitle?.url == sub.url,
              onTap: () async {
                Navigator.pop(context);
                setState(() => _selectedSubtitle = sub);
                await _applySubtitle(sub);
              },
            );
          }),
        ],
      ),
    );
  }

  void _showSpeed() {
    const speeds = <double>[.5, .75, 1, 1.25, 1.5, 1.75, 2];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => _PlayerSheet(
        title: 'سرعة التشغيل',
        subtitle: 'تتغير فوراً بدون إعادة الفيديو',
        children: speeds
            .map(
              (speed) => _SheetChoiceTile(
                icon: speed == 1
                    ? Icons.speed_rounded
                    : Icons.play_arrow_rounded,
                title: speed == 1 ? 'عادية • 1x' : '${speed}x',
                selected: _playbackRate == speed,
                onTap: () async {
                  Navigator.pop(context);
                  await _setPlaybackRate(speed);
                },
              ),
            )
            .toList(),
      ),
    );
  }

  Future<void> _showEpisodes() async {
    if (_seasons.isEmpty) {
      await _loadEpisodes();
    }
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _EpisodesSheet(
        seasons: _seasons,
        loading: false,
        currentMedia: widget.media,
        onEpisode: (episode) {
          Navigator.pop(context);
          unawaited(_goToEpisode(episode));
        },
      ),
    );
  }

  String _subtitleLabel(SubtitleSource sub, int index) {
    final raw = '${sub.label} ${sub.language} ${sub.url}'.trim();
    final lower = raw.toLowerCase();
    if (lower.contains('english') ||
        lower.contains('_en.') ||
        lower.contains('/en/') ||
        lower.endsWith(' en')) {
      return 'الإنجليزية';
    }
    if (lower.contains('arab') ||
        lower.contains('عرب') ||
        lower.contains('_ar.') ||
        lower.contains('/ar/') ||
        lower.endsWith(' ar')) {
      final arabicCount = _subtitles.where((s) {
        final x = '${s.label} ${s.language} ${s.url}'.toLowerCase();
        return x.contains('arab') ||
            x.contains('عرب') ||
            x.contains('_ar.') ||
            x.contains('/ar/');
      }).length;
      return arabicCount > 1 ? 'العربية ${index + 1}' : 'العربية';
    }
    return raw.isEmpty
        ? 'ترجمة ${index + 1}'
        : (sub.label.isNotEmpty ? sub.label : sub.language);
  }
}

class _WatchPartyPresenceNotice extends StatelessWidget {
  const _WatchPartyPresenceNotice({
    required this.message,
    required this.joined,
  });

  final String message;
  final bool joined;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          constraints: const BoxConstraints(maxWidth: 285),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0xE8171414),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: (joined ? AppColors.success : Colors.white)
                  .withOpacity(joined ? .24 : .1),
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x55000000),
                blurRadius: 18,
                offset: Offset(0, 7),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: (joined ? AppColors.success : Colors.white)
                      .withOpacity(.1),
                ),
                child: Icon(
                  joined ? Icons.login_rounded : Icons.logout_rounded,
                  size: 14,
                  color: joined ? AppColors.success : Colors.white70,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  message,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.8,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
}

class _WatchPartyStatusPill extends StatelessWidget {
  const _WatchPartyStatusPill({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 520),
          margin: const EdgeInsets.symmetric(horizontal: 18),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xE6191414),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white.withOpacity(.09)),
            boxShadow: const [
              BoxShadow(
                color: Color(0x66000000),
                blurRadius: 22,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.groups_2_rounded,
                size: 19,
                color: AppColors.redBright,
              ),
              const SizedBox(width: 9),
              Flexible(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
}

class _ProgressScrubber extends StatefulWidget {
  const _ProgressScrubber({
    required this.position,
    required this.duration,
    required this.scrubbing,
    required this.previewBytes,
    required this.previewPosition,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final Duration position;
  final Duration duration;
  final Duration previewPosition;
  final bool scrubbing;
  final Uint8List? previewBytes;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  @override
  State<_ProgressScrubber> createState() => _ProgressScrubberState();
}

class _ProgressScrubberState extends State<_ProgressScrubber> {
  double _lastDragValue = 0;
  bool _dragging = false;

  double _valueFromDx(double dx, double width) {
    if (width <= 0) return 0;
    final ratio = (dx / width).clamp(0.0, 1.0).toDouble();
    final maxMs = widget.duration.inMilliseconds > 0
        ? widget.duration.inMilliseconds.toDouble()
        : 1.0;
    return ratio * maxMs;
  }

  void _updateFromDx(double dx, double width) {
    final value = _valueFromDx(dx, width);
    _lastDragValue = value;
    widget.onChanged(value);
  }

  @override
  Widget build(BuildContext context) {
    final maxMs = widget.duration.inMilliseconds > 0
        ? widget.duration.inMilliseconds.toDouble()
        : 1.0;
    final value = widget.position.inMilliseconds
        .clamp(0, maxMs.toInt())
        .toDouble();
    final ratio = (value / maxMs).clamp(0.0, 1.0).toDouble();

    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
      height: widget.scrubbing ? 146 : 42,
      child: LayoutBuilder(
        builder: (context, constraints) {
          const previewWidth = 184.0;
          final thumbX = constraints.maxWidth * ratio;
          final maxLeft = (constraints.maxWidth - previewWidth)
              .clamp(0.0, double.infinity)
              .toDouble();
          final left = (thumbX - previewWidth / 2)
              .clamp(0.0, maxLeft)
              .toDouble();

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (details) {
              _dragging = true;
              _updateFromDx(details.localPosition.dx, constraints.maxWidth);
            },
            onTapUp: (details) {
              _updateFromDx(details.localPosition.dx, constraints.maxWidth);
              _dragging = false;
              widget.onChangeEnd(_lastDragValue);
            },
            onTapCancel: () => _dragging = false,
            onHorizontalDragStart: (details) {
              _dragging = true;
              _updateFromDx(details.localPosition.dx, constraints.maxWidth);
            },
            onHorizontalDragUpdate: (details) {
              // نعتمد موقع الإصبع مباشرة، وليس delta، لذلك لا يمكن للدائرة أن "تتجمد".
              _updateFromDx(details.localPosition.dx, constraints.maxWidth);
            },
            onHorizontalDragEnd: (_) {
              if (!_dragging) return;
              _dragging = false;
              widget.onChangeEnd(_lastDragValue);
            },
            onHorizontalDragCancel: () {
              if (!_dragging) return;
              _dragging = false;
              widget.onChangeEnd(_lastDragValue);
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (widget.scrubbing)
                  Positioned(
                    left: left,
                    top: 0,
                    child: _SeekPreview(
                      bytes: widget.previewBytes,
                      position: widget.previewPosition,
                    ),
                  ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 8,
                  height: 28,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      Positioned(
                        left: 0,
                        right: 0,
                        child: Container(
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(.24),
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 0,
                        width: constraints.maxWidth * ratio,
                        child: Container(
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                      Positioned(
                        left: (thumbX - (widget.scrubbing ? 8 : 6.5))
                            .clamp(
                              0.0,
                              (constraints.maxWidth -
                                      (widget.scrubbing ? 16 : 13))
                                  .clamp(0.0, double.infinity)
                                  .toDouble(),
                            )
                            .toDouble(),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 100),
                          width: widget.scrubbing ? 16 : 13,
                          height: widget.scrubbing ? 16 : 13,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            boxShadow: widget.scrubbing
                                ? const [
                                    BoxShadow(
                                      color: Colors.black45,
                                      blurRadius: 8,
                                    ),
                                  ]
                                : null,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SeekPreview extends StatelessWidget {
  const _SeekPreview({
    required this.bytes,
    required this.position,
  });

  final Uint8List? bytes;
  final Duration position;

  @override
  Widget build(BuildContext context) => Container(
        width: 184,
        height: 110,
        decoration: BoxDecoration(
          color: const Color(0xFF0C0C0C),
          borderRadius: BorderRadius.circular(15),
          border: Border.all(color: Colors.white.withOpacity(.22)),
          boxShadow: const [
            BoxShadow(color: Colors.black54, blurRadius: 18),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (bytes != null)
              Image.memory(bytes!, fit: BoxFit.cover, gaplessPlayback: true)
            else
              const CinematyShimmer(
                child: ColoredBox(color: Color(0xFF111111)),
              ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black54],
                ),
              ),
            ),
            Positioned(
              bottom: 7,
              right: 0,
              left: 0,
              child: Text(
                formatDuration(position),
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style: const TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
      );
}

class _RoundPlayerButton extends StatelessWidget {
  const _RoundPlayerButton({
    required this.icon,
    required this.size,
    required this.onTap,
    this.filled = false,
  });

  final IconData icon;
  final double size;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: IconButton(
              onPressed: onTap,
              style: IconButton.styleFrom(
                backgroundColor: filled
                    ? Colors.white
                    : Colors.white.withOpacity(.12),
                foregroundColor:
                    filled ? AppColors.background : Colors.white,
              ),
              icon: Icon(icon, size: filled ? 38 : 28),
            ),
          ),
        ),
      );
}

class _TinyPlayerAction extends StatelessWidget {
  const _TinyPlayerAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: IconButton(
          onPressed: onTap,
          style: IconButton.styleFrom(
            backgroundColor: Colors.white.withOpacity(.075),
            minimumSize: const Size(40, 40),
            padding: EdgeInsets.zero,
          ),
          icon: Icon(icon, size: 20),
        ),
      );
}

class _SpeedAction extends StatelessWidget {
  const _SpeedAction({required this.rate, required this.onTap});
  final double rate;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'سرعة التشغيل',
        child: TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            foregroundColor: Colors.white,
            backgroundColor: Colors.white.withOpacity(.075),
            minimumSize: const Size(44, 40),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
          ),
          child: Text(
            '${rate.toStringAsFixed(rate == rate.roundToDouble() ? 0 : 2)}x',
            style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900),
          ),
        ),
      );
}

class _DoubleTapFeedback extends StatelessWidget {
  const _DoubleTapFeedback({
    required this.text,
    required this.alignment,
    required this.serial,
  });

  final String? text;
  final Alignment alignment;
  final int serial;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          switchInCurve: Curves.easeOutBack,
          switchOutCurve: Curves.easeIn,
          child: text == null
              ? const SizedBox.shrink()
              : Align(
                  key: ValueKey(serial),
                  alignment: alignment,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 72),
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: .68, end: 1),
                      duration: const Duration(milliseconds: 360),
                      curve: Curves.elasticOut,
                      builder: (_, value, child) => Transform.scale(
                        scale: value,
                        child: child,
                      ),
                      child: Container(
                        width: 108,
                        height: 108,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.black.withOpacity(.42),
                          border: Border.all(color: Colors.white.withOpacity(.16)),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.touch_app_rounded, size: 27),
                            const SizedBox(height: 7),
                            Text(
                              text!,
                              textDirection: TextDirection.rtl,
                              style: const TextStyle(
                                fontWeight: FontWeight.w900,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      );
}

class _PlayerLoadingOverlay extends StatelessWidget {
  const _PlayerLoadingOverlay({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          width: 250,
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(.55),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Colors.white.withOpacity(.08)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.movie_filter_rounded, size: 30),
              const SizedBox(height: 12),
              Text(
                label,
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12),
              ),
              const SizedBox(height: 12),
              const SkeletonBox(height: 4, radius: 8),
            ],
          ),
        ),
      );
}

class _QualitySwitchHint extends StatelessWidget {
  const _QualitySwitchHint();

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomCenter,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 72),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(.48),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: Colors.white.withOpacity(.08)),
              ),
              child: const Text(
                'جاري تبديل الجودة • نفس موضع المشاهدة',
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ),
      );
}

class _PlayerBufferingHint extends StatelessWidget {
  const _PlayerBufferingHint();

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomCenter,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 65),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(.55),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 36,
                    child: SkeletonBox(height: 4, radius: 4),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'جاري تجهيز الصورة',
                    style: TextStyle(
                      color: Colors.white.withOpacity(.74),
                      fontSize: 10.5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}

class _NextEpisodeButton extends StatelessWidget {
  const _NextEpisodeButton({
    required this.episode,
    required this.progress,
    required this.onTap,
    required this.onCancel,
  });

  final Episode episode;
  final double progress;
  final VoidCallback onTap;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            onPressed: onCancel,
            style: IconButton.styleFrom(
              backgroundColor: Colors.black.withOpacity(.55),
            ),
            icon: const Icon(Icons.close_rounded, size: 18),
            tooltip: 'إلغاء الانتقال التلقائي',
          ),
          const SizedBox(width: 8),
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(18),
              child: Container(
                width: 225,
                height: 54,
                decoration: BoxDecoration(
                  color: const Color(0xE8181414),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white.withOpacity(.15)),
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: FractionallySizedBox(
                        widthFactor: progress.clamp(0.0, 1.0).toDouble(),
                        heightFactor: 1,
                        alignment: Alignment.centerRight,
                        child: ColoredBox(
                          color: AppColors.redBright.withOpacity(.28),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(
                        children: [
                          const Icon(Icons.skip_next_rounded, size: 25),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'الحلقة التالية',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w900,
                                    fontSize: 12.5,
                                  ),
                                ),
                                Text(
                                  'ح ${episode.episodeNumber} • الانتقال خلال ${(10 - progress * 10).ceil().clamp(0, 10)} ث',
                                  style: TextStyle(
                                    color: Colors.white.withOpacity(.58),
                                    fontSize: 9.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
}

class _QualitySheet extends StatelessWidget {
  const _QualitySheet({
    required this.sources,
    required this.selected,
    required this.onSelected,
  });

  final List<VideoSource> sources;
  final VideoSource? selected;
  final ValueChanged<VideoSource> onSelected;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          constraints: const BoxConstraints(maxHeight: 430),
          decoration: BoxDecoration(
            color: const Color(0xF2161212),
            borderRadius: BorderRadius.circular(30),
            border: Border.all(color: Colors.white.withOpacity(.10)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'جودة الفيديو',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'تتبدل الجودة ويستمر الفيلم من نفس الثانية',
                            style: TextStyle(
                              color: Colors.white.withOpacity(.46),
                              fontSize: 10.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: GridView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 16),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 190,
                    mainAxisExtent: 88,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                  ),
                  itemCount: sources.length,
                  itemBuilder: (_, i) {
                    final source = sources[i];
                    final isSelected = selected?.url == source.url;
                    final qualityNumber = int.tryParse(
                      source.quality.replaceAll(RegExp(r'[^0-9]'), ''),
                    );
                    return InkWell(
                      onTap: () => onSelected(source),
                      borderRadius: BorderRadius.circular(18),
                      child: Ink(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? AppColors.redBright.withOpacity(.13)
                              : Colors.white.withOpacity(.045),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: isSelected
                                ? AppColors.redBright.withOpacity(.60)
                                : Colors.white.withOpacity(.07),
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: Colors.white.withOpacity(.055),
                                borderRadius: BorderRadius.circular(13),
                              ),
                              child: Icon(
                                qualityNumber != null && qualityNumber >= 1080
                                    ? Icons.hd_rounded
                                    : Icons.high_quality_rounded,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    source.quality,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w900,
                                      fontSize: 14,
                                    ),
                                  ),
                                  if (source.container.isNotEmpty)
                                    Text(
                                      source.container.toUpperCase(),
                                      style: TextStyle(
                                        color: Colors.white.withOpacity(.42),
                                        fontSize: 9.5,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (isSelected)
                              const Icon(
                                Icons.check_circle_rounded,
                                color: AppColors.redBright,
                                size: 20,
                              ),
                          ],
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

class _PlayerSheet extends StatelessWidget {
  const _PlayerSheet({
    required this.title,
    required this.children,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          constraints: const BoxConstraints(maxHeight: 430),
          decoration: BoxDecoration(
            color: const Color(0xF2161212),
            borderRadius: BorderRadius.circular(30),
            border: Border.all(color: Colors.white.withOpacity(.10)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitle!,
                              style: TextStyle(
                                color: Colors.white.withOpacity(.46),
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 14),
                  children: children,
                ),
              ),
            ],
          ),
        ),
      );
}

class _SheetChoiceTile extends StatelessWidget {
  const _SheetChoiceTile({
    required this.icon,
    required this.title,
    required this.selected,
    required this.onTap,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Ink(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
            decoration: BoxDecoration(
              color: selected
                  ? AppColors.redBright.withOpacity(.12)
                  : Colors.white.withOpacity(.035),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: selected
                    ? AppColors.redBright.withOpacity(.48)
                    : Colors.white.withOpacity(.06),
              ),
            ),
            child: Row(
              children: [
                Icon(icon, size: 20),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      if (subtitle != null)
                        Text(
                          subtitle!,
                          style: TextStyle(
                            color: Colors.white.withOpacity(.42),
                            fontSize: 10,
                          ),
                        ),
                    ],
                  ),
                ),
                if (selected)
                  const Icon(
                    Icons.check_circle_rounded,
                    color: AppColors.redBright,
                    size: 20,
                  ),
              ],
            ),
          ),
        ),
      );
}

class _EpisodesSheet extends StatefulWidget {
  const _EpisodesSheet({
    required this.seasons,
    required this.loading,
    required this.currentMedia,
    required this.onEpisode,
  });

  final List<SeasonGroup> seasons;
  final bool loading;
  final MediaItem currentMedia;
  final ValueChanged<Episode> onEpisode;

  @override
  State<_EpisodesSheet> createState() => _EpisodesSheetState();
}

class _EpisodesSheetState extends State<_EpisodesSheet> {
  late int _seasonIndex;
  late final ScrollController _episodeController;
  bool _didScrollToCurrent = false;
  static const double _episodeExtent = 74.5;

  @override
  void initState() {
    super.initState();
    final currentSeason = widget.currentMedia.season;
    final found = currentSeason == null
        ? -1
        : widget.seasons.indexWhere((s) => s.number == currentSeason);
    _seasonIndex = found >= 0 ? found : 0;
    _episodeController = ScrollController();
  }

  @override
  void dispose() {
    _episodeController.dispose();
    super.dispose();
  }

  void _scrollCurrentIntoView(int currentIndex) {
    if (currentIndex < 0 || _didScrollToCurrent) return;
    _didScrollToCurrent = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_episodeController.hasClients) return;
      final target = (currentIndex * _episodeExtent)
          .clamp(0.0, _episodeController.position.maxScrollExtent)
          .toDouble();
      _episodeController.jumpTo(target);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.loading && widget.seasons.isEmpty) {
      return SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xF2161212),
            borderRadius: BorderRadius.circular(30),
          ),
          child: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SkeletonBox(height: 18, radius: 8),
              SizedBox(height: 14),
              SkeletonBox(height: 54, radius: 18),
              SizedBox(height: 10),
              SkeletonBox(height: 54, radius: 18),
            ],
          ),
        ),
      );
    }

    if (widget.seasons.isEmpty) {
      return _PlayerSheet(
        title: 'الحلقات والمواسم',
        subtitle: 'المصدر لم يرجع قائمة الحلقات حالياً',
        children: const [
          Padding(
            padding: EdgeInsets.all(18),
            child: Text('لا توجد حلقات متاحة من المصدر لهذه المادة.'),
          ),
        ],
      );
    }

    if (_seasonIndex >= widget.seasons.length) _seasonIndex = 0;
    final current = widget.seasons[_seasonIndex];
    final currentIndex = current.episodes.indexWhere(
      (episode) => episode.id == widget.currentMedia.id ||
          (episode.seasonNumber == widget.currentMedia.season &&
              episode.episodeNumber == widget.currentMedia.episode),
    );
    final displayedEpisodes = current.episodes;
    _scrollCurrentIntoView(currentIndex);

    return SafeArea(
      child: Container(
        margin: const EdgeInsets.all(12),
        constraints: const BoxConstraints(maxHeight: 470),
        decoration: BoxDecoration(
          color: const Color(0xF2161212),
          borderRadius: BorderRadius.circular(30),
          border: Border.all(color: Colors.white.withOpacity(.10)),
        ),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'الحلقات والمواسم',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        Text(
                          'أنت الآن في الموسم ${widget.currentMedia.season ?? current.number} • الحلقة ${widget.currentMedia.episode ?? '-'}',
                          style: TextStyle(
                            color: Colors.white.withOpacity(.46),
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: 44,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                scrollDirection: Axis.horizontal,
                itemCount: widget.seasons.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, i) => ChoiceChip(
                  selected: i == _seasonIndex,
                  label: Text('الموسم ${widget.seasons[i].number}'),
                  onSelected: (_) => setState(() {
                    _seasonIndex = i;
                    _didScrollToCurrent = false;
                    if (_episodeController.hasClients) _episodeController.jumpTo(0);
                  }),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                controller: _episodeController,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                itemExtent: _episodeExtent,
                itemCount: displayedEpisodes.length,
                itemBuilder: (_, i) {
                  final episode = displayedEpisodes[i];
                  final isCurrent = episode.id == widget.currentMedia.id ||
                      (episode.seasonNumber == widget.currentMedia.season &&
                          episode.episodeNumber == widget.currentMedia.episode);
                  return InkWell(
                    onTap: () => widget.onEpisode(episode),
                    borderRadius: BorderRadius.circular(18),
                    child: Ink(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: isCurrent
                            ? AppColors.redBright.withOpacity(.12)
                            : Colors.white.withOpacity(.035),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: isCurrent
                              ? AppColors.redBright.withOpacity(.45)
                              : Colors.white.withOpacity(.06),
                        ),
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 86,
                            child: AspectRatio(
                              aspectRatio: 16 / 9,
                              child: CinematyNetworkImage(
                                url: episode.posterUrl.isNotEmpty
                                    ? episode.posterUrl
                                    : widget.currentMedia.backdropUrl.isNotEmpty
                                        ? widget.currentMedia.backdropUrl
                                        : widget.currentMedia.posterUrl,
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                          const SizedBox(width: 11),
                          Container(
                            width: 30,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(.055),
                              shape: BoxShape.circle,
                            ),
                            child: Text(
                              '${episode.episodeNumber}',
                              textDirection: TextDirection.ltr,
                              style: TextStyle(
                                color: isCurrent ? AppColors.redBright : Colors.white,
                                fontWeight: FontWeight.w900,
                                fontSize: 11,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              episode.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight:
                                    isCurrent ? FontWeight.w900 : FontWeight.w700,
                              ),
                            ),
                          ),
                          if (isCurrent)
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 8),
                              child: Text(
                                'تشاهدها الآن',
                                style: TextStyle(
                                  color: AppColors.redBright,
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            )
                          else
                            const Icon(Icons.play_arrow_rounded, size: 22),
                        ],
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
