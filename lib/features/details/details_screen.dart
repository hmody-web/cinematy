import 'dart:ui';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:cinematy/core/navigation/cinematy_page_route.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/content_details.dart';
import '../../data/models/content_source.dart';
import '../../data/models/episode.dart';
import '../../data/models/media_item.dart';
import '../../data/models/video_source.dart';
import '../../providers.dart';
import '../../data/services/cinemana_api.dart';
import '../../data/services/source_aware_api.dart';
import '../../widgets/app_notice.dart';
import '../../widgets/imdb_badge.dart';
import '../../widgets/media_card.dart';
import '../../widgets/network_image.dart';
import '../../widgets/section_header.dart';
import '../../widgets/shimmer.dart';
import '../player/player_screen.dart';
import '../watch_party/watch_party_launcher_sheet.dart';
import '../watch_party/watch_party_service.dart';
import 'actor_screen.dart';

class DetailsScreen extends ConsumerStatefulWidget {
  const DetailsScreen({super.key, required this.item});
  final MediaItem item;

  @override
  ConsumerState<DetailsScreen> createState() => _DetailsScreenState();
}

class _DetailsScreenState extends ConsumerState<DetailsScreen> {
  late final MediaItem _entryItem;
  late final int? _resumeSeason;
  late final int? _resumeEpisode;
  late final CinemanaApi _detailsApi;
  late Future<ContentDetails> _details;
  Future<List<SeasonGroup>>? _seasons;
  Future<List<MediaItem>>? _recommendations;
  bool _moreInfo = false;
  final ScrollController _detailsScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _entryItem = widget.item.seriesRootForResume;
    final resumingEpisode = _entryItem.id != widget.item.id;
    _resumeSeason = resumingEpisode ? widget.item.season : null;
    _resumeEpisode = resumingEpisode ? widget.item.episode : null;

    _detailsApi = _apiForEntryItem();
    final detailId = _sourceUrlOf(_entryItem);
    _details = _detailsApi.details(detailId, refresh: true);
    _recommendations = _detailsApi.recommendations(detailId).catchError((_) => <MediaItem>[]);
    _prepareSeasons();
  }

  String _sourceUrlOf(MediaItem item) {
    final raw = (item.raw['_sourceUrl'] ?? '').toString().trim();
    return raw.isNotEmpty ? raw : item.id;
  }

  CinemanaApi _apiForEntryItem() {
    final sourceId = (_entryItem.raw['_source'] ?? '').toString().trim();
    if (sourceId.isNotEmpty && sourceId != 'cinemana') {
      final settings = ref.read(appSettingsProvider);
      ContentSourceDefinition? source;
      for (final candidate in settings.contentSources) {
        if (candidate.id == sourceId) {
          source = candidate;
          break;
        }
      }
      if (source == null) {
        for (final candidate in builtInContentSources) {
          if (candidate.id == sourceId) {
            source = candidate;
            break;
          }
        }
      }
      if (source == null && sourceId == 'alooytv') {
        source = const ContentSourceDefinition(
          id: 'alooytv',
          name: 'AlooYTV',
          baseUrl: 'https://scrptaty.com/pannel/cinematy_data/providers/alooytv.json',
          kind: ContentSourceKind.jsonApi,
        );
      }
      if (source != null) return SourceAwareApi(source: source);
    }
    return ref.read(apiProvider);
  }

  @override
  void dispose() {
    _detailsScrollController.dispose();
    super.dispose();
  }

  Future<void> _prepareSeasons() async {
    final api = _detailsApi;
    final entrySource = (_entryItem.raw['_source'] ?? '').toString().trim();

    // Akwam's series page already contains the full episode list. Fetch it
    // immediately from the original /series/... URL and do not gate it on the
    // separate details request. This also makes the episode failure visible in
    // the console instead of silently returning an empty list.
    if (entrySource == 'akwam') {
      _seasons = () async {
        try {
          final seasons = await api.seasonsFor(_entryItem);
          final episodeCount = seasons.fold<int>(
            0,
            (sum, season) => sum + season.episodes.length,
          );
          debugPrint(
            '[AKWAM] direct seasons: ${seasons.length} season(s), '
            '$episodeCount episode(s)',
          );
          return seasons;
        } catch (error, stack) {
          debugPrint('[AKWAM] direct seasons failed: $error');
          debugPrintStack(stackTrace: stack);
          return <SeasonGroup>[];
        }
      }();
      if (mounted) setState(() {});
      return;
    }

    _seasons = () async {
      try {
        final details = await _details;
        final media = details.media.id.isNotEmpty ? details.media : _entryItem;
        if (!_entryItem.isSeries && !media.isSeries) {
          return <SeasonGroup>[];
        }
        return api.seasonsFor(media, detailsRaw: media.raw);
      } catch (_) {
        if (_entryItem.isSeries) {
          return api.seasonsFor(_entryItem);
        }
        return <SeasonGroup>[];
      }
    }();
    if (mounted) setState(() {});
  }

  bool get _hasEpisodeResume =>
      _resumeSeason != null && _resumeEpisode != null && widget.item.id != _entryItem.id;

  MediaItem _primaryPlayTarget(MediaItem media) =>
      _hasEpisodeResume ? widget.item : media;

  String get _primaryPlayLabel => _hasEpisodeResume
      ? 'متابعة • الموسم $_resumeSeason • الحلقة $_resumeEpisode'
      : 'مشاهدة';

  MediaItem _displayMedia(ContentDetails? details) {
    final fetched = details?.media.id.isNotEmpty == true ? details!.media : _entryItem;
    final sourceId = (_entryItem.raw['_source'] ?? fetched.raw['_source'] ?? '').toString().trim();
    if (sourceId == 'alooytv') {
      final poster = _entryItem.posterUrl.isNotEmpty ? _entryItem.posterUrl : fetched.posterUrl;
      final backdrop = _entryItem.backdropUrl.isNotEmpty ? _entryItem.backdropUrl : poster;
      return MediaItem(
        id: _entryItem.id,
        title: fetched.title.isNotEmpty ? fetched.title : _entryItem.title,
        description: fetched.description.isNotEmpty ? fetched.description : _entryItem.description,
        posterUrl: poster,
        backdropUrl: backdrop,
        year: fetched.year != 0 ? fetched.year : _entryItem.year,
        rating: fetched.rating != 0 ? fetched.rating : _entryItem.rating,
        views: fetched.views != 0 ? fetched.views : _entryItem.views,
        isSeries: fetched.isSeries || _entryItem.isSeries,
        season: fetched.season,
        episode: fetched.episode,
        raw: <String, dynamic>{
          ...fetched.raw,
          ..._entryItem.raw,
          '_source': 'alooytv',
          '_sourceUrl': _sourceUrlOf(_entryItem),
          '_alooyEpisodes': fetched.raw['_alooyEpisodes'] ?? _entryItem.raw['_alooyEpisodes'],
          '_alooyStreamUrl': fetched.raw['_alooyStreamUrl'] ?? _entryItem.raw['_alooyStreamUrl'],
        },
      );
    }
    if (sourceId != 'akwam') return fetched;

    // Akwam may expose a wide og:image/detail artwork which is not the poster
    // shown on the listing card. Keep the exact listing artwork when opening
    // details so the cover never changes to an unrelated image.
    final poster = _entryItem.posterUrl.isNotEmpty ? _entryItem.posterUrl : fetched.posterUrl;
    final backdrop = _entryItem.backdropUrl.isNotEmpty
        ? _entryItem.backdropUrl
        : poster.isNotEmpty
            ? poster
            : fetched.backdropUrl;
    final raw = <String, dynamic>{
      ...fetched.raw,
      ..._entryItem.raw,
      '_source': 'akwam',
      '_sourceUrl': _sourceUrlOf(_entryItem),
      '_seriesPoster': poster,
      '_seriesBackdrop': backdrop,
    };
    return MediaItem(
      id: fetched.id.isNotEmpty ? fetched.id : _entryItem.id,
      title: fetched.title.isNotEmpty ? fetched.title : _entryItem.title,
      description: fetched.description.isNotEmpty ? fetched.description : _entryItem.description,
      posterUrl: poster,
      backdropUrl: backdrop,
      year: fetched.year != 0 ? fetched.year : _entryItem.year,
      rating: fetched.rating != 0 ? fetched.rating : _entryItem.rating,
      views: fetched.views != 0 ? fetched.views : _entryItem.views,
      isSeries: fetched.isSeries || _entryItem.isSeries,
      season: fetched.season,
      episode: fetched.episode,
      raw: raw,
    );
  }

  @override
  Widget build(BuildContext context) {
    final library = ref.watch(libraryProvider);
    final downloads = ref.watch(downloadProvider);

    return Scaffold(
      backgroundColor: AppColors.background,
      body: FutureBuilder<ContentDetails>(
        future: _details,
        builder: (context, snapshot) {
          final details = snapshot.data;
          final media = _displayMedia(details);
          final watchLater = library.isWatchLater(media.id);
          final favorite = library.isFavorite(media.id);
          final downloaded = downloads.isDownloaded(media.id);
          final downloading = downloads.isDownloading(media.id);
          final downloadProgress = downloads.progressOf(media.id);

          // Always anchor the episode rails to the most recently watched episode
          // of this series. This also updates immediately after returning from
          // the player because LibraryStore notifies this screen when progress is
          // persisted.
          int? listInitialSeason = _resumeSeason;
          int? listInitialEpisode = _resumeEpisode;
          if (media.isSeries) {
            for (final candidate in library.continueWatching()) {
              if (!candidate.isEpisodeResume) continue;
              if (candidate.seriesRootForResume.id != media.id) continue;
              listInitialSeason = candidate.season;
              listInitialEpisode = candidate.episode;
              break;
            }
          }
          // Cinemana's native app uses the full imgObjURL image for immersive
          // artwork. Prefer the full backdrop from videoInfo and only fall
          // back to thumbnails if no full image exists.
          final backdrop = media.backdropUrl.isNotEmpty
              ? media.backdropUrl
              : _entryItem.backdropUrl.isNotEmpty
                  ? _entryItem.backdropUrl
                  : media.posterUrl.isNotEmpty
                      ? media.posterUrl
                      : _entryItem.posterUrl;

          if (kIsWeb) {
            return _TvDetailsView(
              media: media,
              details: details,
              backdrop: backdrop,
              seasons: _seasons,
              recommendations: _recommendations,
              watchLater: watchLater,
              favorite: favorite,
              downloaded: downloaded,
              downloading: downloading,
              downloadProgress: downloadProgress,
              onBack: () => Navigator.maybePop(context),
              playLabel: _primaryPlayLabel,
              onPlay: () => _play(_primaryPlayTarget(media)),
              onWatchParty: () => _startWatchParty(media),
              onDownload: downloading || downloaded ? null : () => _showDownloadQuality(media),
              onWatchLater: () {
                ref.read(libraryProvider).toggleWatchLater(media);
                AppNotice.show(
                  context,
                  title: watchLater ? 'تمت الإزالة من المشاهدة لاحقاً' : 'تمت الإضافة للمشاهدة لاحقاً',
                  type: AppNoticeType.success,
                );
              },
              onFavorite: () {
                ref.read(libraryProvider).toggleFavorite(media);
                AppNotice.show(
                  context,
                  title: favorite ? 'تمت الإزالة من المحفوظات' : 'تم الحفظ في المفضلة',
                  type: AppNoticeType.success,
                );
              },
              onPlayEpisode: (episode) => _play(media, episode: episode),
              onWatchPartyEpisode: (episode) =>
                  _startWatchParty(_episodeMedia(media, episode)),
              onDownloadEpisode: (episode) => _downloadEpisode(media, episode),
              onDownloadSeason: (episodes) => _downloadSeason(media, episodes),
              initialSeason: listInitialSeason,
              initialEpisode: listInitialEpisode,
              onOpenActor: (person) => Navigator.of(context).push(
                CinematyPageRoute(builder: (_) => ActorScreen(person: person)),
              ),
              onOpenRecommendation: (item) => Navigator.of(context).push(
                CinematyPageRoute(builder: (_) => DetailsScreen(item: item)),
              ),
            );
          }

          return CustomScrollView(
            controller: _detailsScrollController,
            physics: const BouncingScrollPhysics(),
            slivers: [
              SliverToBoxAdapter(
                child: _ImmersiveHero(
                  media: media,
                  details: details,
                  backdrop: backdrop,
                  watchLater: watchLater,
                  favorite: favorite,
                  downloaded: downloaded,
                  downloading: downloading,
                  downloadProgress: downloadProgress,
                  onBack: () => Navigator.pop(context),
                  playLabel: _primaryPlayLabel,
                  onPlay: () => _play(_primaryPlayTarget(media)),
                  onWatchParty: () => _startWatchParty(media),
                  onDownload: downloading || downloaded ? null : () => _showDownloadQuality(media),
                  onWatchLater: () {
                    ref.read(libraryProvider).toggleWatchLater(media);
                    AppNotice.show(
                      context,
                      title: watchLater ? 'تمت الإزالة من المشاهدة لاحقاً' : 'تمت الإضافة للمشاهدة لاحقاً',
                      type: AppNoticeType.success,
                    );
                  },
                  onFavorite: () {
                    ref.read(libraryProvider).toggleFavorite(media);
                    AppNotice.show(
                      context,
                      title: favorite ? 'تمت الإزالة من المحفوظات' : 'تم الحفظ في المفضلة',
                      type: AppNoticeType.success,
                    );
                  },
                ),
              ),
              if (media.description.isNotEmpty) ...[
                const SliverToBoxAdapter(child: SectionHeader(title: 'القصة')),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: kIsWeb ? 36 : 18),
                    child: Text(media.description, style: TextStyle(color: Colors.white.withOpacity(.74), height: 1.72, fontSize: kIsWeb ? 18 : 14.5)),
                  ),
                ),
              ],
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(kIsWeb ? 36 : 18, kIsWeb ? 28 : 18, kIsWeb ? 36 : 18, 4),
                  child: InkWell(
                    onTap: () => setState(() => _moreInfo = !_moreInfo),
                    borderRadius: BorderRadius.circular(18),
                    child: Ink(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      decoration: BoxDecoration(color: Colors.white.withOpacity(.035), borderRadius: BorderRadius.circular(18), border: Border.all(color: Colors.white.withOpacity(.07))),
                      child: Row(children: [
                        const Icon(Icons.info_outline_rounded, size: 20),
                        const SizedBox(width: 10),
                        const Expanded(child: Text('مزيد من المعلومات', style: TextStyle(fontWeight: FontWeight.w900))),
                        AnimatedRotation(turns: _moreInfo ? .5 : 0, duration: const Duration(milliseconds: 220), child: const Icon(Icons.keyboard_arrow_down_rounded)),
                      ]),
                    ),
                  ),
                ),
              ),
              if (_moreInfo)
                SliverToBoxAdapter(child: _MoreInfo(details: details, media: media)),
              if (media.isSeries && _seasons != null) ...[
                const SliverToBoxAdapter(child: SectionHeader(title: 'المواسم والحلقات', subtitle: 'اختر الموسم ثم شغّل أو نزّل أي حلقة')),
                SliverToBoxAdapter(
                  child: _SeasonsView(
                    future: _seasons!,
                    media: media,
                    onPlay: (episode) => _play(media, episode: episode),
                    onWatchPartyEpisode: (episode) =>
                        _startWatchParty(_episodeMedia(media, episode)),
                    onDownloadEpisode: (episode) => _downloadEpisode(media, episode),
                    onDownloadSeason: (episodes) => _downloadSeason(media, episodes),
                    initialSeason: listInitialSeason,
                    initialEpisode: listInitialEpisode,
                    scrollController: _detailsScrollController,
                  ),
                ),
              ],
              if (details?.cast.isNotEmpty == true) ...[
                const SliverToBoxAdapter(child: SectionHeader(title: 'طاقم العمل', subtitle: 'اضغط على أي ممثل لمشاهدة أعماله')),
                SliverToBoxAdapter(
                  child: _CastRail(
                    people: details!.cast,
                    onOpen: (person) => Navigator.of(context).push(CinematyPageRoute(builder: (_) => ActorScreen(person: person))),
                  ),
                ),
              ],
              if (_recommendations != null) ...[
                const SliverToBoxAdapter(child: SectionHeader(title: 'قد يعجبك أيضاً')),
                SliverToBoxAdapter(
                  child: FutureBuilder<List<MediaItem>>(
                    future: _recommendations,
                    builder: (_, snap) {
                      final items = snap.data ?? const <MediaItem>[];
                      if (items.isEmpty) return const SizedBox(height: 20);
                      return SizedBox(
                        height: kIsWeb ? 350 : 270,
                        child: ListView.separated(
                          padding: EdgeInsets.symmetric(horizontal: kIsWeb ? 30 : 18),
                          scrollDirection: Axis.horizontal,
                          itemCount: items.take(16).length,
                          separatorBuilder: (_, __) => SizedBox(width: kIsWeb ? 18 : 12),
                          itemBuilder: (_, i) => MediaPosterCard(
                            item: items[i],
                            width: kIsWeb ? 188 : 142,
                            onTap: () => Navigator.of(context).push(CinematyPageRoute(builder: (_) => DetailsScreen(item: items[i]))),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SliverToBoxAdapter(child: SizedBox(height: 48)),
            ],
          );
        },
      ),
    );
  }

  Future<void> _startWatchParty(MediaItem media) async {
    if (FirebaseAuth.instance.currentUser == null) {
      AppNotice.show(
        context,
        title: 'سجّل الدخول أولاً',
        message: 'المشاهدة الجماعية مرتبطة بحسابك وأصدقائك ومجموعاتك.',
        type: AppNoticeType.info,
      );
      return;
    }
    try {
      final session = await WatchPartyLauncherSheet.show(
        context,
        media: media,
      );
      if (session == null || !mounted) return;
      Navigator.of(context).push(
        CinematyPageRoute(
          builder: (_) => PlayerScreen(
            media: session.media,
            watchPartySessionId: session.id,
          ),
        ),
      );
    } on WatchPartyException catch (error) {
      if (!mounted) return;
      AppNotice.show(
        context,
        title: 'تعذر بدء المشاهدة الجماعية',
        message: error.message,
        type: AppNoticeType.error,
      );
    }
  }

  bool _isExternalOfficial(MediaItem media) => media.raw['_externalOfficial'] == true;

  String _officialUrlOf(MediaItem media) =>
      media.raw['_officialUrl']?.toString().trim() ?? '';

  Future<void> _openOfficial(MediaItem media) async {
    final value = _officialUrlOf(media);
    final uri = Uri.tryParse(value);
    if (uri == null || value.isEmpty) {
      if (mounted) {
        AppNotice.show(
          context,
          title: 'تعذر فتح المصدر الرسمي',
          message: 'رابط المصدر الرسمي غير متوفر حالياً.',
          type: AppNoticeType.error,
        );
      }
      return;
    }

    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) {
      AppNotice.show(
        context,
        title: 'تعذر فتح المصدر الرسمي',
        message: 'لم يتمكن النظام من فتح الرابط.',
        type: AppNoticeType.error,
      );
    }
  }

  Future<void> _showDownloadQuality(MediaItem media) async {
    if (_isExternalOfficial(media)) {
      AppNotice.show(
        context,
        title: 'التنزيل من المصدر الرسمي',
        message: 'التنزيل لهذا العمل يتم من خلال تطبيق المصدر الرسمي عند توفره في اشتراكك.',
        type: AppNoticeType.info,
      );
      return;
    }
    try {
      final sources = await _detailsApi.videoSources(media.id);
      if (!mounted) return;
      if (sources.isEmpty) {
        AppNotice.show(context, title: 'لا توجد جودة للتنزيل', message: 'المصدر لم يرجع ملفاً قابلاً للتنزيل لهذا العمل.', type: AppNoticeType.error);
        return;
      }
      final selected = await showModalBottomSheet<VideoSource>(
        context: context,
        backgroundColor: Colors.transparent,
        builder: (_) => _QualitySheet(sources: sources),
      );
      if (selected == null || !mounted) return;
      AppNotice.show(context, title: 'بدأ التنزيل', message: '${media.title} • ${selected.quality}', type: AppNoticeType.download);
      List<SubtitleSource> subtitles = const <SubtitleSource>[];
      try {
        subtitles = await _detailsApi.subtitles(media.id);
      } catch (_) {}
      await ref.read(downloadProvider).download(
        media,
        selected,
        subtitles: subtitles,
      );
      if (mounted) {
        AppNotice.show(
          context,
          title: 'اكتمل التنزيل',
          message: subtitles.isEmpty
              ? media.title
              : '${media.title} • تم حفظ الترجمة أيضاً',
          type: AppNoticeType.success,
        );
      }
    } catch (_) {
      if (mounted) {
        AppNotice.show(
          context,
          title: 'تعذر التنزيل',
          message: 'تعذر بدء التنزيل حالياً. حاول مرة أخرى.',
          type: AppNoticeType.error,
        );
      }
    }
  }

  Future<void> _downloadEpisode(MediaItem series, Episode episode) async {
    final episodeMedia = _episodeMedia(series, episode);
    if (ref.read(downloadProvider).isDownloaded(episodeMedia.id)) {
      AppNotice.show(context, title: 'الحلقة محمّلة مسبقاً', type: AppNoticeType.info);
      return;
    }
    await _showDownloadQuality(episodeMedia);
  }

  Future<void> _downloadSeason(MediaItem series, List<Episode> episodes) async {
    if (episodes.isEmpty) return;
    try {
      final firstSources = await _detailsApi.videoSources(episodes.first.id);
      if (!mounted || firstSources.isEmpty) return;
      final selected = await showModalBottomSheet<VideoSource>(
        context: context,
        backgroundColor: Colors.transparent,
        builder: (_) => _QualitySheet(sources: firstSources, title: 'جودة تنزيل الموسم'),
      );
      if (selected == null || !mounted) return;
      AppNotice.show(context, title: 'بدأ تنزيل الموسم', message: '${episodes.length} حلقة • ${selected.quality}', type: AppNoticeType.download);
      for (final ep in episodes) {
        final media = _episodeMedia(series, ep);
        final store = ref.read(downloadProvider);
        if (store.isDownloaded(media.id) || store.isDownloading(media.id)) continue;
        try {
          final sources = await _detailsApi.videoSources(ep.id);
          if (sources.isEmpty) continue;
          var source = sources.first;
          for (final candidate in sources) {
            if (candidate.quality == selected.quality) {
              source = candidate;
              break;
            }
          }
          List<SubtitleSource> subtitles = const <SubtitleSource>[];
          try {
            subtitles = await _detailsApi.subtitles(ep.id);
          } catch (_) {}
          await store.download(media, source, subtitles: subtitles);
        } catch (_) {}
      }
      if (mounted) AppNotice.show(context, title: 'اكتمل تنزيل الموسم', type: AppNoticeType.success);
    } catch (_) {
      if (mounted) {
        AppNotice.show(
          context,
          title: 'تعذر تنزيل الموسم',
          message: 'لم يكتمل تنزيل الموسم. حاول مرة أخرى.',
          type: AppNoticeType.error,
        );
      }
    }
  }

  MediaItem _episodeMedia(MediaItem series, Episode episode) => MediaItem(
        id: episode.id,
        title: '${series.title} • ${episode.title}',
        description: episode.description,
        posterUrl: episode.posterUrl.isNotEmpty ? episode.posterUrl : series.posterUrl,
        backdropUrl: series.backdropUrl,
        isSeries: true,
        season: episode.seasonNumber,
        episode: episode.episodeNumber,
        raw: {
          ...series.raw,
          ...episode.raw,
          'rootSeries': series.id,
          'rootSeriesNb': series.id,
          '_seriesId': series.id,
          '_seriesTitle': series.title,
          '_seriesDescription': series.description,
          '_seriesPoster': series.posterUrl,
          '_seriesBackdrop': series.backdropUrl,
          '_seriesYear': series.year,
          '_seriesRating': series.rating,
        },
      );

  void _play(MediaItem media, {Episode? episode}) {
    final target = episode == null ? media : _episodeMedia(media, episode);
    if (_isExternalOfficial(target)) {
      _openOfficial(target);
      return;
    }
    Navigator.of(context).push(CinematyPageRoute(builder: (_) => PlayerScreen(media: target)));
  }
}


class _TvDetailsView extends StatelessWidget {
  const _TvDetailsView({
    required this.media,
    required this.details,
    required this.backdrop,
    required this.seasons,
    required this.recommendations,
    required this.watchLater,
    required this.favorite,
    required this.downloaded,
    required this.downloading,
    required this.downloadProgress,
    required this.onBack,
    required this.playLabel,
    required this.onPlay,
    required this.onWatchParty,
    required this.onDownload,
    required this.onWatchLater,
    required this.onFavorite,
    required this.onPlayEpisode,
    required this.onWatchPartyEpisode,
    required this.onDownloadEpisode,
    required this.onDownloadSeason,
    required this.initialSeason,
    required this.initialEpisode,
    required this.onOpenActor,
    required this.onOpenRecommendation,
  });

  final MediaItem media;
  final ContentDetails? details;
  final String backdrop;
  final Future<List<SeasonGroup>>? seasons;
  final Future<List<MediaItem>>? recommendations;
  final bool watchLater, favorite, downloaded, downloading;
  final double downloadProgress;
  final String playLabel;
  final VoidCallback onBack, onPlay, onWatchParty, onWatchLater, onFavorite;
  final VoidCallback? onDownload;
  final ValueChanged<Episode> onPlayEpisode;
  final ValueChanged<Episode> onWatchPartyEpisode;
  final ValueChanged<Episode> onDownloadEpisode;
  final ValueChanged<List<Episode>> onDownloadSeason;
  final int? initialSeason;
  final int? initialEpisode;
  final ValueChanged<Person> onOpenActor;
  final ValueChanged<MediaItem> onOpenRecommendation;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final poster = media.posterUrl.isNotEmpty ? media.posterUrl : backdrop;
    final genres = details?.genres ?? const <String>[];

    return FocusTraversalGroup(
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: AppColors.background),
          if (backdrop.isNotEmpty)
            Positioned.fill(
              child: Opacity(
                opacity: .30,
                child: CinematyNetworkImage(
                  url: backdrop,
                  fallbackPreviewUrl: poster.isNotEmpty ? poster : null,
                  fallbackMemCacheWidth: 320,
                  memCacheWidth: kIsWeb ? 1400 : 960,
                  fit: BoxFit.cover,
                ),
              ),
            ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0, .42, 1],
                  colors: [Color(0xA0070505), Color(0xE8070505), AppColors.background],
                ),
              ),
            ),
          ),
          SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(38, 26, 38, 70),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    _TvRoundIconButton(
                      icon: Icons.arrow_forward_ios_rounded,
                      tooltip: 'رجوع',
                      onTap: onBack,
                    ),
                    const Spacer(),
                    Text(
                      media.isSeries ? 'تفاصيل المسلسل' : 'تفاصيل الفيلم',
                      style: TextStyle(
                        color: Colors.white.withOpacity(.48),
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                SizedBox(
                  height: size.height.clamp(680.0, 860.0).toDouble(),
                  child: Row(
                    textDirection: TextDirection.rtl,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: (size.width * .30).clamp(390.0, 520.0).toDouble(),
                        child: _TvPosterHero(
                          media: media,
                          poster: poster,
                          watchLater: watchLater,
                          favorite: favorite,
                          downloaded: downloaded,
                          downloading: downloading,
                          downloadProgress: downloadProgress,
                          playLabel: playLabel,
                          onPlay: onPlay,
                          onWatchParty: onWatchParty,
                          onDownload: onDownload,
                          onWatchLater: onWatchLater,
                          onFavorite: onFavorite,
                        ),
                      ),
                      const SizedBox(width: 34),
                      Expanded(
                        child: _TvInfoPanel(
                          media: media,
                          details: details,
                          genres: genres,
                          onOpenActor: onOpenActor,
                        ),
                      ),
                    ],
                  ),
                ),
                if (media.isSeries && seasons != null) ...[
                  const SizedBox(height: 38),
                  const _TvSectionTitle(
                    title: 'المواسم والحلقات',
                    subtitle: 'تنقّل بالريموت واختر الحلقة مباشرة',
                  ),
                  const SizedBox(height: 16),
                  _TvSeasonsPanel(
                    future: seasons!,
                    media: media,
                    onPlay: onPlayEpisode,
                    onWatchPartyEpisode: onWatchPartyEpisode,
                    onDownloadEpisode: onDownloadEpisode,
                    onDownloadSeason: onDownloadSeason,
                    initialSeason: initialSeason,
                    initialEpisode: initialEpisode,
                  ),
                ],
                if (recommendations != null) ...[
                  const SizedBox(height: 42),
                  const _TvSectionTitle(title: 'قد يعجبك أيضاً'),
                  const SizedBox(height: 16),
                  FutureBuilder<List<MediaItem>>(
                    future: recommendations,
                    builder: (_, snap) {
                      final items = snap.data ?? const <MediaItem>[];
                      if (items.isEmpty) return const SizedBox.shrink();
                      return SizedBox(
                        height: 420,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: items.take(16).length,
                          separatorBuilder: (_, __) => const SizedBox(width: 20),
                          itemBuilder: (_, i) => MediaPosterCard(
                            item: items[i],
                            width: 228,
                            onTap: () => onOpenRecommendation(items[i]),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TvPosterHero extends StatelessWidget {
  const _TvPosterHero({
    required this.media,
    required this.poster,
    required this.watchLater,
    required this.favorite,
    required this.downloaded,
    required this.downloading,
    required this.downloadProgress,
    required this.playLabel,
    required this.onPlay,
    required this.onWatchParty,
    required this.onDownload,
    required this.onWatchLater,
    required this.onFavorite,
  });

  final MediaItem media;
  final String poster;
  final bool watchLater, favorite, downloaded, downloading;
  final double downloadProgress;
  final String playLabel;
  final VoidCallback onPlay, onWatchParty, onWatchLater, onFavorite;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(32),
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Color(0xFF111111)),
          CinematyNetworkImage(
            url: poster,
            fallbackPreviewUrl: media.posterUrl.isNotEmpty ? media.posterUrl : null,
            fallbackMemCacheWidth: 320,
            memCacheWidth: kIsWeb ? 900 : 640,
            fit: BoxFit.cover,
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [.30, .64, 1],
                colors: [Colors.transparent, Color(0x58000000), Color(0xF2070505)],
              ),
            ),
          ),
          Positioned(
            left: 22,
            right: 22,
            bottom: 22,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ImdbBadge(item: media),
                const SizedBox(height: 12),
                Text(
                  media.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 31,
                    height: 1.05,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                if (media.description.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    media.description,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white.withOpacity(.72),
                      fontSize: 14.5,
                      height: 1.55,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                _TvPrimaryButton(
                  autofocus: true,
                  icon: Icons.play_arrow_rounded,
                  label: playLabel,
                  onTap: onPlay,
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: _TvActionButton(
                        icon: Icons.groups_2_rounded,
                        label: 'جماعية',
                        onTap: onWatchParty,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _TvActionButton(
                        icon: downloaded ? Icons.download_done_rounded : Icons.download_rounded,
                        label: downloaded
                            ? 'تم التنزيل'
                            : downloading
                                ? '${(downloadProgress * 100).round()}٪'
                                : 'تنزيل',
                        onTap: onDownload,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _TvActionButton(
                        icon: watchLater ? Icons.watch_later_rounded : Icons.watch_later_outlined,
                        label: watchLater ? 'محفوظ' : 'لاحقاً',
                        onTap: onWatchLater,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _TvActionButton(
                        icon: favorite ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                        label: favorite ? 'بالمفضلة' : 'مفضلة',
                        onTap: onFavorite,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TvInfoPanel extends StatelessWidget {
  const _TvInfoPanel({
    required this.media,
    required this.details,
    required this.genres,
    required this.onOpenActor,
  });

  final MediaItem media;
  final ContentDetails? details;
  final List<String> genres;
  final ValueChanged<Person> onOpenActor;

  @override
  Widget build(BuildContext context) {
    final cast = details?.cast ?? const <Person>[];
    final directors = details?.directors ?? const <Person>[];
    final writers = details?.writers ?? const <Person>[];

    return Container(
      padding: const EdgeInsets.all(30),
      decoration: BoxDecoration(
        color: const Color(0xD9101010),
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: Colors.white.withOpacity(.08)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              media.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 43, height: 1.04, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 9,
              runSpacing: 9,
              children: [
                if (media.year > 0) _MetaPill(text: '${media.year}'),
                _MetaPill(text: media.isSeries ? 'مسلسل' : 'فيلم'),
                ...genres.take(5).map((e) => _MetaPill(text: e)),
                if ((details?.language ?? '').isNotEmpty)
                  _MetaPill(text: details!.language),
                if ((details?.parentalRating ?? '').isNotEmpty)
                  _MetaPill(text: details!.parentalRating),
              ],
            ),
            if (media.description.isNotEmpty) ...[
              const SizedBox(height: 24),
              Text(
                media.description,
                style: TextStyle(
                  color: Colors.white.withOpacity(.72),
                  fontSize: 18,
                  height: 1.75,
                ),
              ),
            ],
            if (directors.isNotEmpty || writers.isNotEmpty) ...[
              const SizedBox(height: 28),
              Wrap(
                spacing: 24,
                runSpacing: 12,
                children: [
                  if (directors.isNotEmpty)
                    _TvCreditLine(label: 'الإخراج', value: directors.map((e) => e.name).join('، ')),
                  if (writers.isNotEmpty)
                    _TvCreditLine(label: 'الكتابة', value: writers.map((e) => e.name).join('، ')),
                ],
              ),
            ],
            if (cast.isNotEmpty) ...[
              const SizedBox(height: 30),
              const _TvSectionTitle(title: 'طاقم العمل'),
              const SizedBox(height: 14),
              SizedBox(
                height: 150,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: cast.take(16).length,
                  separatorBuilder: (_, __) => const SizedBox(width: 14),
                  itemBuilder: (_, i) => _TvCastCard(
                    person: cast[i],
                    onTap: () => onOpenActor(cast[i]),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TvCreditLine extends StatelessWidget {
  const _TvCreditLine({required this.label, required this.value});
  final String label, value;

  @override
  Widget build(BuildContext context) => Container(
        constraints: const BoxConstraints(maxWidth: 520),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(.035),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withOpacity(.06)),
        ),
        child: RichText(
          text: TextSpan(
            style: const TextStyle(fontSize: 14.5, height: 1.4),
            children: [
              TextSpan(text: '$label  ', style: TextStyle(color: Colors.white.withOpacity(.42), fontWeight: FontWeight.w800)),
              TextSpan(text: value, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            ],
          ),
        ),
      );
}

class _TvCastCard extends StatefulWidget {
  const _TvCastCard({required this.person, required this.onTap});
  final Person person;
  final VoidCallback onTap;

  @override
  State<_TvCastCard> createState() => _TvCastCardState();
}

class _TvCastCardState extends State<_TvCastCard> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: _focused ? 1.07 : 1,
        duration: const Duration(milliseconds: 140),
        child: SizedBox(
          width: 112,
          child: InkWell(
            onFocusChange: (v) => setState(() => _focused = v),
            onTap: widget.onTap,
            borderRadius: BorderRadius.circular(20),
            child: Column(
              children: [
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: _focused ? Colors.white : Colors.white12,
                      width: _focused ? 2.4 : 1,
                    ),
                    boxShadow: _focused
                        ? [BoxShadow(color: AppColors.redBright.withOpacity(.32), blurRadius: 20)]
                        : null,
                  ),
                  child: ClipOval(child: CinematyNetworkImage(url: widget.person.imageUrl)),
                ),
                const SizedBox(height: 8),
                Text(
                  widget.person.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                ),
              ],
            ),
          ),
        ),
      );
}

class _TvSectionTitle extends StatelessWidget {
  const _TvSectionTitle({required this.title, this.subtitle});
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900)),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(subtitle!, style: TextStyle(color: Colors.white.withOpacity(.43), fontSize: 14)),
          ],
        ],
      );
}

class _TvPrimaryButton extends StatefulWidget {
  const _TvPrimaryButton({required this.icon, required this.label, required this.onTap, this.autofocus = false});
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool autofocus;

  @override
  State<_TvPrimaryButton> createState() => _TvPrimaryButtonState();
}

class _TvPrimaryButtonState extends State<_TvPrimaryButton> {
  bool _focused = false;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode()..addListener(_handleFocus);
  }

  void _handleFocus() {
    if (mounted) setState(() => _focused = _focusNode.hasFocus);
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: _focused ? 1.035 : 1,
        duration: const Duration(milliseconds: 130),
        child: FilledButton.icon(
          autofocus: widget.autofocus,
          focusNode: _focusNode,
          onPressed: widget.onTap,
          style: FilledButton.styleFrom(
            backgroundColor: _focused ? Colors.white : const Color(0xFFF1F1F1),
            foregroundColor: AppColors.background,
            minimumSize: const Size(double.infinity, 62),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(17)),
            side: BorderSide(color: _focused ? AppColors.redBright : Colors.transparent, width: 3),
          ),
          icon: const Icon(Icons.play_arrow_rounded, size: 30),
          label: Text(widget.label, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900)),
        ),
      );
}

class _TvActionButton extends StatefulWidget {
  const _TvActionButton({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  State<_TvActionButton> createState() => _TvActionButtonState();
}

class _TvActionButtonState extends State<_TvActionButton> {
  bool _focused = false;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode()..addListener(_handleFocus);
  }

  void _handleFocus() {
    if (mounted) setState(() => _focused = _focusNode.hasFocus);
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: _focused ? 1.045 : 1,
        duration: const Duration(milliseconds: 130),
        child: OutlinedButton.icon(
          focusNode: _focusNode,
          onPressed: widget.onTap,
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            minimumSize: const Size(0, 52),
            backgroundColor: _focused ? Colors.white.withOpacity(.12) : Colors.black.withOpacity(.30),
            side: BorderSide(
              color: _focused ? Colors.white : Colors.white.withOpacity(.13),
              width: _focused ? 2.2 : 1,
            ),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
          ),
          icon: Icon(widget.icon, size: 19),
          label: Text(widget.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w800)),
        ),
      );
}

class _TvRoundIconButton extends StatefulWidget {
  const _TvRoundIconButton({required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  State<_TvRoundIconButton> createState() => _TvRoundIconButtonState();
}

class _TvRoundIconButtonState extends State<_TvRoundIconButton> {
  bool _focused = false;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode()..addListener(_handleFocus);
  }

  void _handleFocus() {
    if (mounted) setState(() => _focused = _focusNode.hasFocus);
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: _focused ? 1.10 : 1,
        duration: const Duration(milliseconds: 120),
        child: IconButton.filledTonal(
          tooltip: widget.tooltip,
          focusNode: _focusNode,
          onPressed: widget.onTap,
          style: IconButton.styleFrom(
            minimumSize: const Size(54, 54),
            backgroundColor: _focused ? Colors.white.withOpacity(.16) : Colors.black.withOpacity(.30),
            side: BorderSide(color: _focused ? Colors.white : Colors.white12, width: _focused ? 2.2 : 1),
          ),
          icon: Icon(widget.icon, size: 22),
        ),
      );
}

class _TvSeasonsPanel extends ConsumerStatefulWidget {
  const _TvSeasonsPanel({
    required this.future,
    required this.media,
    required this.onPlay,
    required this.onWatchPartyEpisode,
    required this.onDownloadEpisode,
    required this.onDownloadSeason,
    this.initialSeason,
    this.initialEpisode,
  });
  final Future<List<SeasonGroup>> future;
  final MediaItem media;
  final ValueChanged<Episode> onPlay;
  final ValueChanged<Episode> onWatchPartyEpisode;
  final ValueChanged<Episode> onDownloadEpisode;
  final ValueChanged<List<Episode>> onDownloadSeason;
  final int? initialSeason;
  final int? initialEpisode;

  @override
  ConsumerState<_TvSeasonsPanel> createState() => _TvSeasonsPanelState();
}

class _TvSeasonsPanelState extends ConsumerState<_TvSeasonsPanel> {
  static const int _episodeBatchSize = 30;

  int _selected = 0;
  bool _didApplyInitial = false;
  bool _didScrollToInitialEpisode = false;
  int _visibleEpisodeCount = _episodeBatchSize;
  int? _visibleSeasonNumber;
  int _totalEpisodeCount = 0;
  final ScrollController _episodeController = ScrollController();

  @override
  void initState() {
    super.initState();
    _episodeController.addListener(_handleEpisodeScroll);
  }

  @override
  void didUpdateWidget(covariant _TvSeasonsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialSeason != widget.initialSeason ||
        oldWidget.initialEpisode != widget.initialEpisode) {
      _didApplyInitial = false;
      _didScrollToInitialEpisode = false;
      _visibleEpisodeCount = _episodeBatchSize;
      _visibleSeasonNumber = null;
    }
  }

  void _handleEpisodeScroll() {
    if (!_episodeController.hasClients) return;
    final position = _episodeController.position;
    if (position.extentAfter < 900 && _visibleEpisodeCount < _totalEpisodeCount) {
      setState(() {
        _visibleEpisodeCount = (_visibleEpisodeCount + _episodeBatchSize).clamp(0, _totalEpisodeCount).toInt();
      });
    }
  }

  void _resetVisibleEpisodes(int seasonNumber) {
    _visibleSeasonNumber = seasonNumber;
    _visibleEpisodeCount = _episodeBatchSize;
    if (_episodeController.hasClients) {
      _episodeController.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _episodeController.removeListener(_handleEpisodeScroll);
    _episodeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final downloads = ref.watch(downloadProvider);
    return FutureBuilder<List<SeasonGroup>>(
      future: widget.future,
      builder: (_, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const SkeletonBox(height: 300, radius: 28);
        }
        final seasons = snap.data ?? const <SeasonGroup>[];
        if (seasons.isEmpty) {
          return Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(color: Colors.white.withOpacity(.035), borderRadius: BorderRadius.circular(24)),
            child: const Text('لا توجد حلقات متاحة حالياً.'),
          );
        }
        if (!_didApplyInitial) {
          _didApplyInitial = true;
          final wantedSeason = widget.initialSeason;
          if (wantedSeason != null) {
            final index = seasons.indexWhere((season) => season.number == wantedSeason);
            if (index >= 0) _selected = index;
          }
        }
        if (_selected >= seasons.length) _selected = 0;
        final current = seasons[_selected];
        if (_visibleSeasonNumber != current.number) {
          _visibleSeasonNumber = current.number;
          _visibleEpisodeCount = _episodeBatchSize;
        }
        final orderedEpisodes = current.episodes;
        var resumeIndex = -1;
        if (widget.initialSeason == current.number && widget.initialEpisode != null) {
          resumeIndex = current.episodes.indexWhere(
            (episode) => episode.episodeNumber == widget.initialEpisode,
          );
          if (resumeIndex >= 0) {
            _visibleEpisodeCount = (_visibleEpisodeCount < resumeIndex + _episodeBatchSize
                    ? resumeIndex + _episodeBatchSize
                    : _visibleEpisodeCount)
                .clamp(0, orderedEpisodes.length)
                .toInt();
            if (!_didScrollToInitialEpisode) {
              _didScrollToInitialEpisode = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!_episodeController.hasClients) return;
                const cardExtent = 386.0; // 370 card + 16 spacing
                final target = (resumeIndex * cardExtent)
                    .clamp(0.0, _episodeController.position.maxScrollExtent)
                    .toDouble();
                _episodeController.jumpTo(target);
              });
            }
          }
        }
        _totalEpisodeCount = orderedEpisodes.length;
        final visibleEpisodes = orderedEpisodes.take(_visibleEpisodeCount).toList(growable: false);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: 58,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: seasons.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) => ChoiceChip(
                  selected: i == _selected,
                  label: Text('الموسم ${seasons[i].number}'),
                  onSelected: (_) => setState(() {
                    _selected = i;
                    _resetVisibleEpisodes(seasons[i].number);
                  }),
                  labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w900),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                ),
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => widget.onDownloadSeason(current.episodes),
              icon: const Icon(Icons.download_for_offline_outlined),
              label: Text('تنزيل الموسم ${current.number}'),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 260,
              child: ListView.separated(
                controller: _episodeController,
                scrollDirection: Axis.horizontal,
                itemCount: visibleEpisodes.length,
                separatorBuilder: (_, __) => const SizedBox(width: 16),
                itemBuilder: (_, i) {
                  final ep = visibleEpisodes[i];
                  return _TvEpisodeCard(
                    episode: ep,
                    fallbackImage: widget.media.backdropUrl,
                    downloaded: downloads.isDownloaded(ep.id),
                    downloading: downloads.isDownloading(ep.id),
                    progress: downloads.progressOf(ep.id),
                    current: widget.initialSeason == current.number &&
                        widget.initialEpisode == ep.episodeNumber,
                    onPlay: () => widget.onPlay(ep),
                    onWatchParty: () => widget.onWatchPartyEpisode(ep),
                    onDownload: () => widget.onDownloadEpisode(ep),
                    autofocus: false,
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TvEpisodeCard extends StatefulWidget {
  const _TvEpisodeCard({
    required this.episode,
    required this.fallbackImage,
    required this.downloaded,
    required this.downloading,
    required this.progress,
    required this.current,
    required this.onPlay,
    required this.onWatchParty,
    required this.onDownload,
    this.autofocus = false,
  });
  final Episode episode;
  final String fallbackImage;
  final bool downloaded, downloading;
  final double progress;
  final bool current;
  final VoidCallback onPlay, onWatchParty, onDownload;
  final bool autofocus;

  @override
  State<_TvEpisodeCard> createState() => _TvEpisodeCardState();
}

class _TvEpisodeCardState extends State<_TvEpisodeCard> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final image = widget.episode.posterUrl.isNotEmpty ? widget.episode.posterUrl : widget.fallbackImage;
    return AnimatedScale(
      scale: _focused ? 1.045 : 1,
      duration: const Duration(milliseconds: 140),
      child: SizedBox(
        width: 370,
        child: InkWell(
          autofocus: widget.autofocus,
          onFocusChange: (v) => setState(() => _focused = v),
          onTap: widget.onPlay,
          borderRadius: BorderRadius.circular(24),
          child: Ink(
            decoration: BoxDecoration(
              color: const Color(0xFF111111),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: widget.current
                    ? AppColors.redBright.withOpacity(.65)
                    : (_focused ? Colors.white : Colors.white10),
                width: _focused || widget.current ? 2.2 : 1,
              ),
              boxShadow: _focused ? [BoxShadow(color: AppColors.redBright.withOpacity(.28), blurRadius: 24)] : null,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CinematyNetworkImage(url: image, borderRadius: const BorderRadius.vertical(top: Radius.circular(23))),
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.vertical(top: Radius.circular(23)),
                          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Color(0xB0000000)]),
                        ),
                      ),
                      Center(
                        child: Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(color: Colors.black.withOpacity(.62), shape: BoxShape.circle, border: Border.all(color: Colors.white30)),
                          child: const Icon(Icons.play_arrow_rounded, size: 30),
                        ),
                      ),
                      Positioned(
                        right: 12,
                        bottom: 10,
                        child: Text(
                          'الحلقة ${widget.episode.episodeNumber}',
                          style: TextStyle(
                            color: widget.current ? AppColors.redBright : Colors.white,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(widget.episode.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w900)),
                      ),
                      if (widget.downloaded)
                        const Icon(Icons.download_done_rounded, color: AppColors.success, size: 20)
                      else if (widget.downloading)
                        SizedBox(width: 20, height: 20, child: CircularProgressIndicator(value: widget.progress.clamp(0.0, 1.0).toDouble(), strokeWidth: 2))
                      else
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: 'تنزيل',
                          onPressed: widget.onDownload,
                          icon: const Icon(Icons.download_rounded, size: 19),
                        ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: 'مشاهدة جماعية',
                        onPressed: widget.onWatchParty,
                        icon: const Icon(Icons.groups_2_rounded, size: 19),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ImmersiveHero extends StatelessWidget {
  const _ImmersiveHero({
    required this.media,
    required this.details,
    required this.backdrop,
    required this.watchLater,
    required this.favorite,
    required this.downloaded,
    required this.downloading,
    required this.downloadProgress,
    required this.onBack,
    required this.playLabel,
    required this.onPlay,
    required this.onWatchParty,
    required this.onDownload,
    required this.onWatchLater,
    required this.onFavorite,
  });

  final MediaItem media;
  final ContentDetails? details;
  final String backdrop;
  final bool watchLater, favorite, downloaded, downloading;
  final double downloadProgress;
  final String playLabel;
  final VoidCallback onBack, onPlay, onWatchParty, onWatchLater, onFavorite;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final h = kIsWeb
        ? MediaQuery.sizeOf(context).height.clamp(650.0, 900.0).toDouble()
        : MediaQuery.sizeOf(context).height.clamp(560.0, 820.0).toDouble();
    final genres = details?.genres.take(3).toList() ?? const <String>[];
    return SizedBox(
      height: h,
      child: Stack(fit: StackFit.expand, children: [
        CinematyNetworkImage(
          url: backdrop,
          fallbackPreviewUrl: media.posterUrl.isNotEmpty ? media.posterUrl : null,
          fallbackMemCacheWidth: 320,
          memCacheWidth: kIsWeb ? 1400 : 960,
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerRight,
              end: Alignment.centerLeft,
              stops: [0, .36, .72],
              colors: [Color(0xB3070505), Color(0x8F070505), Color(0x12070505)],
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, stops: [0, .65, 1], colors: [Color(0x55000000), Colors.transparent, AppColors.background]),
          ),
        ),
        Positioned(
          top: MediaQuery.paddingOf(context).top + 10,
          right: 12,
          child: _GlassIcon(icon: Icons.arrow_forward_ios_rounded, onTap: onBack),
        ),
        Positioned(
          right: kIsWeb ? 46 : 20,
          left: MediaQuery.sizeOf(context).width * (kIsWeb ? .42 : .36),
          bottom: kIsWeb ? 58 : 34,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(media.title, maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: kIsWeb ? 48 : 34, height: 1.05, fontWeight: FontWeight.w900, letterSpacing: -.3)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                ImdbBadge(item: media),
                if (media.year > 0) _MetaPill(text: '${media.year}'),
                ...genres.map((e) => _MetaPill(text: e)),
              ],
            ),
            if (media.description.isNotEmpty) ...[
              const SizedBox(height: 13),
              Text(media.description, maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.white.withOpacity(.72), fontSize: kIsWeb ? 18 : 13.5, height: 1.55)),
            ],
            const SizedBox(height: 18),
            Wrap(spacing: 9, runSpacing: 9, children: [
              FilledButton.icon(
                onPressed: onPlay,
                style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: AppColors.background, minimumSize: Size(kIsWeb ? 170 : 128, kIsWeb ? 62 : 50), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                icon: const Icon(Icons.play_arrow_rounded, size: 27),
                label: Text(playLabel, style: const TextStyle(fontWeight: FontWeight.w900)),
              ),
              _HeroAction(
                icon: Icons.groups_2_rounded,
                label: 'مشاهدة جماعية',
                onTap: onWatchParty,
              ),
              _HeroAction(
                icon: downloaded ? Icons.download_done_rounded : Icons.download_rounded,
                label: downloaded ? 'تم التنزيل' : downloading ? '${(downloadProgress * 100).round()}٪' : 'تنزيل',
                progress: downloading ? downloadProgress : null,
                onTap: onDownload,
              ),
              Directionality(
                textDirection: TextDirection.rtl,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _FavoriteSaveButton(
                      selected: favorite,
                      onTap: onFavorite,
                    ),
                    const SizedBox(width: 9),
                    _HeroAction(
                      icon: watchLater ? Icons.watch_later_rounded : Icons.watch_later_outlined,
                      label: watchLater ? 'محفوظ' : 'مشاهدة لاحقاً',
                      onTap: onWatchLater,
                    ),
                  ],
                ),
              ),
            ]),
          ]),
        ),
      ]),
    );
  }
}


class _FavoriteSaveButton extends StatefulWidget {
  const _FavoriteSaveButton({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  State<_FavoriteSaveButton> createState() => _FavoriteSaveButtonState();
}

class _FavoriteSaveButtonState extends State<_FavoriteSaveButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
    _scale = TweenSequence<double>([
      TweenSequenceItem(tween: Tween<double>(begin: 1, end: 1.18).chain(CurveTween(curve: Curves.easeOutCubic)), weight: 42),
      TweenSequenceItem(tween: Tween<double>(begin: 1.18, end: .94).chain(CurveTween(curve: Curves.easeInOut)), weight: 20),
      TweenSequenceItem(tween: Tween<double>(begin: .94, end: 1).chain(CurveTween(curve: Curves.easeOutBack)), weight: 38),
    ]).animate(_controller);
  }

  @override
  void didUpdateWidget(covariant _FavoriteSaveButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected != widget.selected && widget.selected) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    const yellow = Color(0xFFFFC928);

    return Tooltip(
      message: selected ? 'إزالة من المحفوظات' : 'حفظ',
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () {
          HapticFeedback.selectionClick();
          widget.onTap();
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic,
          width: 50,
          height: 50,
          decoration: BoxDecoration(
            color: selected ? yellow.withOpacity(.16) : Colors.black.withOpacity(.34),
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? yellow.withOpacity(.55) : Colors.white.withOpacity(.13),
            ),
            boxShadow: selected
                ? [BoxShadow(color: yellow.withOpacity(.20), blurRadius: 18, spreadRadius: -4)]
                : const [],
          ),
          child: ScaleTransition(
            scale: _scale,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 260),
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: ScaleTransition(scale: animation, child: child),
              ),
              child: Icon(
                selected ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                key: ValueKey(selected),
                size: 24,
                color: selected ? yellow : Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeroAction extends StatelessWidget {
  const _HeroAction({required this.icon, required this.label, required this.onTap, this.progress});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final double? progress;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Ink(
          height: 50,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(color: Colors.black.withOpacity(.34), borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.white.withOpacity(.13))),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (progress != null)
              SizedBox(width: 22, height: 22, child: CircularProgressIndicator(value: progress!.clamp(0.0, 1.0).toDouble(), strokeWidth: 2.5, backgroundColor: Colors.white12))
            else
              Icon(icon, size: 20),
            const SizedBox(width: 8),
            Text(label, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12)),
          ]),
        ),
      );
}

class _MoreInfo extends StatelessWidget {
  const _MoreInfo({required this.details, required this.media});
  final ContentDetails? details;
  final MediaItem media;

  @override
  Widget build(BuildContext context) {
    final rows = <MapEntry<String, String>>[
      if (media.year > 0) MapEntry('سنة العرض', '${media.year}'),
      if (details?.language.isNotEmpty == true) MapEntry('اللغة', details!.language),
      if (details?.parentalRating.isNotEmpty == true) MapEntry('التصنيف العمري', details!.parentalRating),
      if (details?.directors.isNotEmpty == true) MapEntry('الإخراج', details!.directors.map((e) => e.name).join('، ')),
      if (details?.writers.isNotEmpty == true) MapEntry('الكتابة', details!.writers.map((e) => e.name).join('، ')),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 4),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: Colors.white.withOpacity(.028), borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.white.withOpacity(.06))),
        child: Column(children: rows.map((row) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 92, child: Text(row.key, style: TextStyle(color: Colors.white.withOpacity(.42), fontSize: 12))),
            Expanded(child: Text(row.value, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5))),
          ]),
        )).toList()),
      ),
    );
  }
}

class _GlassIcon extends StatelessWidget {
  const _GlassIcon({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ClipOval(
        child: KeyedSubtree(child: IconButton(style: IconButton.styleFrom(backgroundColor: Colors.black.withOpacity(.32)), onPressed: onTap, icon: Icon(icon, size: 20)),
        ),
      );
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(color: Colors.black.withOpacity(.32), borderRadius: BorderRadius.circular(30), border: Border.all(color: Colors.white.withOpacity(.10))),
        child: Text(text, style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800)),
      );
}

class _CastRail extends StatelessWidget {
  const _CastRail({required this.people, required this.onOpen});
  final List<Person> people;
  final ValueChanged<Person> onOpen;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 142,
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(horizontal: 18),
          scrollDirection: Axis.horizontal,
          itemCount: people.take(18).length,
          separatorBuilder: (_, __) => const SizedBox(width: 13),
          itemBuilder: (_, i) {
            final p = people[i];
            return SizedBox(
              width: 82,
              child: InkWell(
                onTap: () => onOpen(p),
                borderRadius: BorderRadius.circular(18),
                child: Column(children: [
                  SizedBox(width: 76, height: 76, child: CinematyNetworkImage(url: p.imageUrl, borderRadius: BorderRadius.circular(38))),
                  const SizedBox(height: 7),
                  Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800)),
                  if (p.role.isNotEmpty) Text(p.role, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: TextStyle(color: Colors.white.withOpacity(.38), fontSize: 9.5)),
                ]),
              ),
            );
          },
        ),
      );
}

class _SeasonsView extends ConsumerStatefulWidget {
  const _SeasonsView({
    required this.future,
    required this.media,
    required this.onPlay,
    required this.onWatchPartyEpisode,
    required this.onDownloadEpisode,
    required this.onDownloadSeason,
    this.initialSeason,
    this.initialEpisode,
    required this.scrollController,
  });
  final Future<List<SeasonGroup>> future;
  final MediaItem media;
  final ValueChanged<Episode> onPlay;
  final ValueChanged<Episode> onWatchPartyEpisode;
  final ValueChanged<Episode> onDownloadEpisode;
  final ValueChanged<List<Episode>> onDownloadSeason;
  final int? initialSeason;
  final int? initialEpisode;
  final ScrollController scrollController;

  @override
  ConsumerState<_SeasonsView> createState() => _SeasonsViewState();
}

class _SeasonsViewState extends ConsumerState<_SeasonsView> {
  static const int _episodeBatchSize = 30;

  int _selected = 0;
  bool _didApplyInitial = false;
  int _visibleEpisodeCount = _episodeBatchSize;
  int? _visibleSeasonNumber;
  int _totalEpisodeCount = 0;
  final GlobalKey _loadMoreKey = GlobalKey();
  final GlobalKey _currentEpisodeKey = GlobalKey();
  bool _didScrollToInitialEpisode = false;

  @override
  void initState() {
    super.initState();
    widget.scrollController.addListener(_handleParentScroll);
  }

  @override
  void didUpdateWidget(covariant _SeasonsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrollController != widget.scrollController) {
      oldWidget.scrollController.removeListener(_handleParentScroll);
      widget.scrollController.addListener(_handleParentScroll);
    }
    if (oldWidget.initialSeason != widget.initialSeason ||
        oldWidget.initialEpisode != widget.initialEpisode) {
      _didApplyInitial = false;
      _didScrollToInitialEpisode = false;
      _visibleEpisodeCount = _episodeBatchSize;
      _visibleSeasonNumber = null;
    }
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_handleParentScroll);
    super.dispose();
  }

  void _handleParentScroll() {
    if (!mounted || _loadMoreKey.currentContext == null) return;
    final renderObject = _loadMoreKey.currentContext!.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    final dy = renderObject.localToGlobal(Offset.zero).dy;
    final viewportHeight = MediaQuery.sizeOf(context).height;
    if (dy <= viewportHeight + 420) {
      _loadNextEpisodeBatch();
    }
  }

  void _loadNextEpisodeBatch() {
    if (_visibleEpisodeCount >= _totalEpisodeCount) return;
    setState(() {
      _visibleEpisodeCount = (_visibleEpisodeCount + _episodeBatchSize).clamp(0, _totalEpisodeCount).toInt();
    });
  }

  void _resetVisibleEpisodes(int seasonNumber) {
    _visibleSeasonNumber = seasonNumber;
    _visibleEpisodeCount = _episodeBatchSize;
  }

  @override
  Widget build(BuildContext context) {
    final downloads = ref.watch(downloadProvider);
    return FutureBuilder<List<SeasonGroup>>(
      future: widget.future,
      builder: (_, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.fromLTRB(18, 8, 18, 12),
            child: Column(
              children: [
                SkeletonBox(height: 44, radius: 16),
                SizedBox(height: 10),
                SkeletonBox(height: 92, radius: 18),
                SizedBox(height: 10),
                SkeletonBox(height: 92, radius: 18),
              ],
            ),
          );
        }
        final seasons = snap.data ?? const <SeasonGroup>[];
        if (seasons.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(color: Colors.white.withOpacity(.03), borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.white.withOpacity(.06))),
              child: const Row(children: [Icon(Icons.info_outline_rounded), SizedBox(width: 10), Expanded(child: Text('المصدر لم يرجع قائمة المواسم والحلقات لهذا المسلسل حالياً.'))]),
            ),
          );
        }
        if (!_didApplyInitial) {
          _didApplyInitial = true;
          final wantedSeason = widget.initialSeason;
          if (wantedSeason != null) {
            final index = seasons.indexWhere((season) => season.number == wantedSeason);
            if (index >= 0) _selected = index;
          }
        }
        if (_selected >= seasons.length) _selected = 0;
        final current = seasons[_selected];
        if (_visibleSeasonNumber != current.number) {
          _resetVisibleEpisodes(current.number);
        }
        final orderedEpisodes = current.episodes;
        var resumeIndex = -1;
        if (widget.initialSeason == current.number && widget.initialEpisode != null) {
          resumeIndex = current.episodes.indexWhere(
            (episode) => episode.episodeNumber == widget.initialEpisode,
          );
          if (resumeIndex >= 0) {
            _visibleEpisodeCount = (_visibleEpisodeCount < resumeIndex + _episodeBatchSize
                    ? resumeIndex + _episodeBatchSize
                    : _visibleEpisodeCount)
                .clamp(0, orderedEpisodes.length)
                .toInt();
          }
        }
        _totalEpisodeCount = orderedEpisodes.length;
        final visibleEpisodes = orderedEpisodes.take(_visibleEpisodeCount).toList(growable: false);
        final hasMoreEpisodes = visibleEpisodes.length < orderedEpisodes.length;
        if (resumeIndex >= 0 && !_didScrollToInitialEpisode) {
          _didScrollToInitialEpisode = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final context = _currentEpisodeKey.currentContext;
            if (context == null) return;
            Scrollable.ensureVisible(
              context,
              alignment: .06,
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
            );
          });
        }

        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            height: 44,
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              scrollDirection: Axis.horizontal,
              itemCount: seasons.length,
              itemBuilder: (_, i) => Padding(
                padding: const EdgeInsets.only(left: 8),
                child: ChoiceChip(
                  selected: i == _selected,
                  label: Text('الموسم ${seasons[i].number}'),
                  onSelected: (_) => setState(() {
                    _selected = i;
                    _resetVisibleEpisodes(seasons[i].number);
                  }),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 18, 8),
            child: OutlinedButton.icon(
              onPressed: () => widget.onDownloadSeason(current.episodes),
              icon: const Icon(Icons.download_for_offline_outlined),
              label: Text(seasons.length == 1 ? 'تنزيل كل الحلقات' : 'تنزيل كل حلقات الموسم ${current.number}'),
            ),
          ),
          ...visibleEpisodes.map((episode) {
            final downloaded = downloads.isDownloaded(episode.id);
            final downloading = downloads.isDownloading(episode.id);
            final progress = downloads.progressOf(episode.id);
            final isCurrent = widget.initialSeason == current.number &&
                widget.initialEpisode == episode.episodeNumber;
            return InkWell(
              key: isCurrent ? _currentEpisodeKey : null,
              autofocus: false,
              onTap: () => widget.onPlay(episode),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                child: Row(children: [
                  SizedBox(
                    width: 132,
                    child: AspectRatio(
                      aspectRatio: 16 / 9,
                      child: Stack(fit: StackFit.expand, children: [
                        CinematyNetworkImage(url: episode.posterUrl.isNotEmpty ? episode.posterUrl : widget.media.backdropUrl, borderRadius: BorderRadius.circular(14)),
                        DecoratedBox(decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), gradient: const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Color(0x88000000)]))),
                        Positioned(
                          right: 8,
                          bottom: 7,
                          child: Container(
                            width: 31,
                            height: 31,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(color: Colors.black.withOpacity(.70), shape: BoxShape.circle, border: Border.all(color: Colors.white24)),
                            child: Text(
                              '${episode.episodeNumber}',
                              textDirection: TextDirection.ltr,
                              style: TextStyle(
                                color: isCurrent ? AppColors.redBright : Colors.white,
                                fontWeight: FontWeight.w900,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(episode.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w900)),
                    if (episode.duration.isNotEmpty) ...[const SizedBox(height: 4), Text(episode.duration, style: TextStyle(color: Colors.white.withOpacity(.42), fontSize: 11))],
                    if (episode.description.isNotEmpty) ...[const SizedBox(height: 5), Text(episode.description, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.white.withOpacity(.48), fontSize: 11.5))],
                  ])),
                  const SizedBox(width: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        onPressed: () => widget.onWatchPartyEpisode(episode),
                        icon: const Icon(Icons.groups_2_rounded),
                        tooltip: 'مشاهدة الحلقة جماعياً',
                      ),
                      if (downloaded)
                        const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.download_done_rounded, color: AppColors.success),
                            SizedBox(height: 2),
                            Text(
                              'تم تحميلها',
                              style: TextStyle(fontSize: 9.5, color: AppColors.success),
                            ),
                          ],
                        )
                      else if (downloading)
                        SizedBox(
                          width: 42,
                          height: 42,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              CircularProgressIndicator(
                                value: progress.clamp(0.0, 1.0).toDouble(),
                                strokeWidth: 2.5,
                              ),
                              Text(
                                '${(progress * 100).round()}',
                                style: const TextStyle(
                                  fontSize: 8,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        IconButton(
                          onPressed: () => widget.onDownloadEpisode(episode),
                          icon: const Icon(Icons.download_rounded),
                          tooltip: 'تنزيل الحلقة',
                        ),
                    ],
                  ),
                ]),
              ),
            );
          }),
          if (hasMoreEpisodes)
            Padding(
              key: _loadMoreKey,
              padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
              child: Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
              ),
            )
        ]);
      },
    );
  }
}

class _QualitySheet extends StatelessWidget {
  const _QualitySheet({required this.sources, this.title = 'اختيار جودة التنزيل'});
  final List<VideoSource> sources;
  final String title;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xF2151111), borderRadius: BorderRadius.circular(28), border: Border.all(color: Colors.white10)),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 8),
              child: Row(children: [
                Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900))),
                IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
              ]),
            ),
            ...sources.map((s) => ListTile(
                  leading: const Icon(Icons.download_for_offline_outlined),
                  title: Text(s.quality, style: const TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: s.container.isEmpty ? null : Text(s.container),
                  onTap: () => Navigator.pop(context, s),
                )),
            const SizedBox(height: 10),
          ]),
        ),
      );
}
