import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/navigation/cinematy_page_route.dart';
import '../../core/network/image_cache.dart';
import '../../core/theme/app_theme.dart';
import '../../data/stores/app_settings_store.dart';
import '../../providers.dart';
import '../../widgets/cinematy_top_bar.dart';
import '../../widgets/network_image.dart';
import '../../widgets/shimmer.dart';
import 'bein_channel_resolver.dart';
import 'football_match_models.dart';
import 'football_matches_service.dart';
import 'mobile_match_hero.dart';
import 'sports_match_hero_service.dart';
import 'tv_channel_group_screen.dart';
import 'tv_jiggle_widgets.dart';
import 'tv_models.dart';
import 'tv_player_screen.dart';
import 'tv_preferences_store.dart';
import 'tv_runtime_state.dart';
import 'tv_smart_organizer.dart';
import 'xtream_tv_service.dart';

class TvScreen extends ConsumerStatefulWidget {
  const TvScreen({super.key});

  @override
  ConsumerState<TvScreen> createState() => _TvScreenState();
}

class _TvScreenState extends ConsumerState<TvScreen>
    with AutomaticKeepAliveClientMixin {
  static const String _kFavoritesFilterId = '__cinematy_favorites__';
  static const int _kInitialVisibleCount = 36;
  static const int _kPageIncrement = 36;

  final XtreamTvService _service = XtreamTvService();
  final FootballMatchesService _matchesService = FootballMatchesService();
  final SportsMatchHeroService _heroService = SportsMatchHeroService();
  final TextEditingController _searchController = TextEditingController();
  final PageController _heroPageController = PageController();
  final ScrollController _scrollController = ScrollController();
  final TvPreferencesStore _tvPrefs = TvPreferencesStore.instance;

  Timer? _searchDebounce;
  Timer? _heroRefreshTimer;
  Timer? _heroEnrichDelay;
  Timer? _heroAutoPageTimer;

  List<TvCategory> _categories = const [];
  List<TvChannel> _channels = const [];
  List<TvChannel> _allChannels = const [];
  String? _selectedCategory;
  bool _loadingCategories = true;
  bool _loadingChannels = true;
  String? _error;
  String _query = '';
  int _requestSerial = 0;
  bool _editMode = false;
  int _prefsVersion = 0;
  int _visibleLimit = _kInitialVisibleCount;
  final Map<String, List<TvChannel>> _channelsByCategory = <String, List<TvChannel>>{};
  final Map<String, List<TvGridEntry>> _categoryEntriesCache = <String, List<TvGridEntry>>{};
  List<TvChannel>? _indexedAllChannelsRef;
  List<TvGridEntry>? _cachedGridEntries;
  List<TvChannel>? _cachedChannelsRef;
  List<TvCategory>? _cachedCategoriesRef;
  String? _cachedQuery;
  String? _cachedSelectedCategory;
  int _cachedPrefsVersion = -1;

  List<SportsMatchHeroData> _heroes = const [];
  final Set<String> _heroEnriching = <String>{};
  final Set<String> _heroEnriched = <String>{};
  int _heroIndex = 0;
  bool _heroLoading = true;
  bool _heroAutoForward = true;
  late final AppSettingsStore _settings;
  late String _lastTvProfileId;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _settings = ref.read(appSettingsProvider);
    _lastTvProfileId = _settings.activeTvProfileId;
    _settings.addListener(_onSettingsChanged);
    _scrollController.addListener(_onGridScroll);
    _tvPrefs.addListener(_onTvPrefsChanged);
    unawaited(_tvPrefs.ensureLoaded());
    tvLivePlaybackActive.addListener(_onPlaybackStateChanged);
    // Synchronously hydrate from RAM if background pre-warm already completed
    // so the TV grid appears immediately on frame 1 with zero spinner.
    final memCats = _service.peekMemoryCategories();
    final memChs = _service.peekMemoryChannels();
    if (memCats.isNotEmpty) {
      _categories = memCats;
      _loadingCategories = false;
    }
    if (memChs.isNotEmpty) {
      _allChannels = memChs;
      _channels = _filterChannelsForSelected(memChs);
      _loadingChannels = false;
    }
    _loadInitial();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_settings.hideTvScoreboard) {
        _loadHero();
        _startHeroRefreshTimer();
      } else {
        setState(() => _heroLoading = false);
      }
    });
  }

  void _onGridScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 650) {
      final total = _gridEntries.length;
      if (_visibleLimit < total) {
        setState(() {
          _visibleLimit = (_visibleLimit + _kPageIncrement).clamp(0, total);
        });
      }
    }
  }

  void _prefetchVisibleLogos(List<TvGridEntry> entries) {
    if (kIsWeb || entries.isEmpty) return;
    final urls = <String>[];
    for (final entry in entries.take(24)) {
      if (entry.isFolder) {
        for (final icon in entry.folder!.previewIcons.take(2)) {
          if (icon.trim().isNotEmpty) urls.add(icon.trim());
        }
      } else {
        final icon = entry.channel?.icon.trim() ?? '';
        if (icon.isNotEmpty) urls.add(icon);
      }
      if (urls.length >= 24) break;
    }
    for (final url in urls) {
      unawaited(
        CinematyImageCacheManager.instance
            .downloadFile(url)
            .then<void>((_) {}, onError: (_, __) {}),
      );
    }
  }

  void _onTvPrefsChanged() {
    _prefsVersion++;
    _cachedGridEntries = null;
    _categoryEntriesCache.clear();
    if (mounted) setState(() {});
  }

  Duration get _heroRefreshInterval => _settings.lowEndLiveOptimization
      ? const Duration(minutes: 15)
      : const Duration(minutes: 5);

  void _onSettingsChanged() {
    if (!mounted) return;
    if (_lastTvProfileId != _settings.activeTvProfileId) {
      _lastTvProfileId = _settings.activeTvProfileId;
      _selectedCategory = null;
      _channels = const [];
      _allChannels = const [];
      unawaited(_loadInitial());
    }
    if (_settings.hideTvScoreboard) {
      _heroRefreshTimer?.cancel();
      _heroAutoPageTimer?.cancel();
      _heroEnrichDelay?.cancel();
      if (_heroLoading) setState(() => _heroLoading = false);
      return;
    }
    _startHeroRefreshTimer();
    _scheduleHeroAutoAdvance();
    if (_heroes.isEmpty && !_heroLoading) unawaited(_loadHero());
    setState(() {});
  }

  void _onPlaybackStateChanged() {
    if (!mounted || !_settings.lowEndLiveOptimization) return;
    if (tvLivePlaybackActive.value) {
      _heroRefreshTimer?.cancel();
      _heroAutoPageTimer?.cancel();
      _heroEnrichDelay?.cancel();
      return;
    }
    if (!_settings.hideTvScoreboard) {
      _startHeroRefreshTimer();
      _scheduleHeroAutoAdvance();
    }
  }

  void _startHeroRefreshTimer() {
    _heroRefreshTimer?.cancel();
    if (_settings.hideTvScoreboard ||
        (_settings.lowEndLiveOptimization && tvLivePlaybackActive.value)) {
      return;
    }
    _heroRefreshTimer = Timer.periodic(
      _heroRefreshInterval,
      (_) => _loadHero(silent: true),
    );
  }

  @override
  void dispose() {
    _settings.removeListener(_onSettingsChanged);
    _tvPrefs.removeListener(_onTvPrefsChanged);
    tvLivePlaybackActive.removeListener(_onPlaybackStateChanged);
    _searchDebounce?.cancel();
    _heroRefreshTimer?.cancel();
    _heroEnrichDelay?.cancel();
    _heroAutoPageTimer?.cancel();
    _scrollController
      ..removeListener(_onGridScroll)
      ..dispose();
    _heroPageController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadHero({bool silent = false}) async {
    if (_settings.hideTvScoreboard) return;
    if (!silent && mounted) setState(() => _heroLoading = true);
    try {
      final matches = await _matchesService.getNext24HourMatches();
      if (!mounted) return;

      final hasRealInWindow = matches.any((match) {
        final home = _clubKey(match.homeName);
        final away = _clubKey(match.awayName);
        return home.contains('real madrid') ||
            away.contains('real madrid') ||
            home.contains('ريال مدريد') ||
            away.contains('ريال مدريد');
      });
      final hasBarcaInWindow = matches.any((match) {
        final home = _clubKey(match.homeName);
        final away = _clubKey(match.awayName);
        return home.contains('barcelona') ||
            away.contains('barcelona') ||
            home.contains('برشلونة') ||
            away.contains('برشلونة');
      });

      final featuredFuture = await _matchesService.getNextFeaturedClubMatches(
        needRealMadrid: !hasRealInWindow,
        needBarcelona: !hasBarcaInWindow,
      );
      if (!mounted) return;

      final byId = <String, FootballMatch>{
        for (final match in matches) match.id: match,
        for (final match in featuredFuture) match.id: match,
      };
      final ordered = byId.values.toList(growable: false)..sort(_compareHeroMatches);
      final previous = <String, SportsMatchHeroData>{
        for (final item in _heroes) item.match.id: item,
      };
      final next = ordered
          .map(
            (match) => previous[match.id]?.withMatch(match) ??
                SportsMatchHeroData(
                  match: match,
                  homeBadge: match.homeLogo,
                  awayBadge: match.awayLogo,
                  leagueBadge: match.leagueLogo,
                ),
          )
          .toList(growable: false);
      var nextIndex = _heroIndex;
      if (next.isEmpty) {
        nextIndex = 0;
      } else if (nextIndex >= next.length) {
        nextIndex = next.length - 1;
      }
      setState(() {
        _heroes = next;
        _heroIndex = nextIndex;
        _heroLoading = false;
      });
      if (next.isNotEmpty) {
        if (silent) _heroEnriched.remove(next[nextIndex].match.id);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_heroPageController.hasClients) return;
          final current = _heroPageController.page?.round();
          if (current != nextIndex) _heroPageController.jumpToPage(nextIndex);
        });
        _scheduleHeroEnrich(nextIndex);
        _scheduleHeroAutoAdvance();
      } else {
        _heroAutoPageTimer?.cancel();
      }
    } catch (_) {
      if (mounted) setState(() => _heroLoading = false);
    }
  }

  int _compareHeroMatches(FootballMatch a, FootballMatch b) {
    final pa = _featuredPriority(a);
    final pb = _featuredPriority(b);
    if (pa != pb) return pb.compareTo(pa);
    if (a.isLive != b.isLive) return a.isLive ? -1 : 1;
    final at = a.startsAt ?? DateTime(9999, 12, 31);
    final bt = b.startsAt ?? DateTime(9999, 12, 31);
    return at.compareTo(bt);
  }

  int _featuredPriority(FootballMatch match) {
    final home = _clubKey(match.homeName);
    final away = _clubKey(match.awayName);
    final real = home.contains('real madrid') || away.contains('real madrid') ||
        home.contains('ريال مدريد') || away.contains('ريال مدريد');
    final barca = home.contains('barcelona') || away.contains('barcelona') ||
        home.contains('برشلونة') || away.contains('برشلونة');
    if (real && barca) return 3;
    if (real || barca) return 2;
    return 0;
  }

  String _clubKey(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9؀-ۿ]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  void _scheduleHeroEnrich(int index) {
    _heroEnrichDelay?.cancel();
    _heroEnrichDelay = Timer(
      const Duration(milliseconds: 180),
      () => _enrichHeroAt(index),
    );
  }

  Future<void> _enrichHeroAt(int index) async {
    if (_settings.hideTvScoreboard || index < 0 || index >= _heroes.length) return;
    final match = _heroes[index].match;
    if (_heroEnriched.contains(match.id) || _heroEnriching.contains(match.id)) return;
    _heroEnriching.add(match.id);
    try {
      final enriched = await _heroService.enrich(match);
      if (!mounted) return;
      final current = _heroes.indexWhere((item) => item.match.id == match.id);
      if (current < 0) return;
      final updated = [..._heroes];
      updated[current] = enriched;
      setState(() => _heroes = updated);
      _heroEnriched.add(match.id);
    } catch (_) {
      // Base match card stays usable if artwork enrichment is unavailable.
    } finally {
      _heroEnriching.remove(match.id);
    }
  }

  void _onHeroPageChanged(int index) {
    if (_heroIndex != index) setState(() => _heroIndex = index);
    _scheduleHeroEnrich(index);
    _scheduleHeroAutoAdvance();
  }

  int _nextHeroIndex() {
    if (_heroes.length <= 1) return _heroIndex;
    if (_heroIndex >= _heroes.length - 1) {
      _heroAutoForward = false;
    } else if (_heroIndex <= 0) {
      _heroAutoForward = true;
    }
    return (_heroIndex + (_heroAutoForward ? 1 : -1))
        .clamp(0, _heroes.length - 1)
        .toInt();
  }

  void _scheduleHeroAutoAdvance() {
    _heroAutoPageTimer?.cancel();
    if (_settings.hideTvScoreboard ||
        _heroes.length <= 1 ||
        (_settings.lowEndLiveOptimization && tvLivePlaybackActive.value)) {
      return;
    }

    final warmIndex = _nextHeroIndex();
    if (warmIndex != _heroIndex) {
      unawaited(_enrichHeroAt(warmIndex));
    }

    _heroAutoPageTimer = Timer(const Duration(seconds: 10), () {
      if (!mounted || !_heroPageController.hasClients || _heroes.length <= 1) return;
      final next = _nextHeroIndex();
      if (next == _heroIndex) {
        _scheduleHeroAutoAdvance();
        return;
      }
      _heroPageController.animateToPage(
        next,
        duration: const Duration(milliseconds: 520),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _watchHero(SportsMatchHeroData data) async {
    final broadcast = data.broadcastName.trim();
    if (broadcast.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('لم تُعلن القناة الناقلة لهذه المباراة بعد.')),
      );
      return;
    }

    final channel = _bestBroadcastMatch(_allChannels, broadcast);
    if (!mounted) return;
    if (channel == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('القناة الناقلة: $broadcast — لم أجد قناة مطابقة ضمن مصادر التلفاز الحالية.')),
      );
      return;
    }

    final lowEnd = _settings.lowEndLiveOptimization;
    if (lowEnd) {
      _heroRefreshTimer?.cancel();
      _heroEnrichDelay?.cancel();
    }
    await Navigator.of(context).push(
      CinematyPageRoute(
        builder: (_) => TvPlayerScreen(
          channel: channel,
          channels: _allChannels,
          service: _service,
        ),
      ),
    );
    if (mounted && lowEnd && !_settings.hideTvScoreboard) {
      _startHeroRefreshTimer();
    }
  }

  TvChannel? _bestBroadcastMatch(List<TvChannel> channels, String broadcast) {
    if (channels.isEmpty || broadcast.trim().isEmpty) return null;

    final broadcastIsBein = BeinChannelResolver.isBeinLabel(broadcast);
    final realBein = BeinChannelResolver.resolve(
      channels: channels,
      categories: _categories,
      broadcast: broadcast,
      preferredVariant: _settings.lowEndLiveOptimization ? 'F' : 'N',
    );
    if (realBein != null) return realBein;
    if (broadcastIsBein) return null;

    final target = _channelIdentity(broadcast);
    final targetNumber = RegExp(r'(\d{1,2})').firstMatch(target)?.group(1);
    TvChannel? best;
    var bestScore = 0;

    for (final channel in channels) {
      final candidate = _channelIdentity(channel.name);
      if (candidate.isEmpty) continue;
      var score = 0;
      if (candidate == target) score = 100;
      if (candidate.contains(target) || target.contains(candidate)) score = 82;
      final targetTokens = target.split(' ').where((e) => e.length > 1).toSet();
      final candidateTokens = candidate.split(' ').where((e) => e.length > 1).toSet();
      score += targetTokens.intersection(candidateTokens).length * 12;
      final candidateNumber = RegExp(r'(\d{1,2})').firstMatch(candidate)?.group(1);
      if (targetNumber != null && candidateNumber != null) {
        score += targetNumber == candidateNumber ? 30 : -45;
      }
      if (score > bestScore) {
        bestScore = score;
        best = channel;
      }
    }
    return bestScore >= 44 ? best : null;
  }

  String _channelIdentity(String value) {
    var prepared = value
        .replaceAll('إ', 'ا')
        .replaceAll('أ', 'ا')
        .replaceAll('آ', 'ا')
        .replaceAll('ى', 'ي')
        .replaceAll('ؤ', 'و')
        .replaceAll('ئ', 'ي');
    prepared = normalizeTvChannelName(prepared);
    return prepared
        .replaceAll('mena', ' ')
        .replaceAll('qatar', ' ')
        .replaceAll('arabic', ' ')
        .replaceAll('english', ' ')
        .replaceAll('middle east', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  Future<void> _loadInitial({bool forceRefresh = false}) async {
    final serial = ++_requestSerial;

    if (!forceRefresh && _categories.isEmpty && _allChannels.isEmpty) {
      final cachedResults = await Future.wait([
        _service.readCachedCategories(),
        _service.readCachedChannels(),
      ]);
      if (!mounted || serial != _requestSerial) return;
      final cachedCats = cachedResults[0] as List<TvCategory>;
      final cachedChs = cachedResults[1] as List<TvChannel>;
      if (cachedCats.isNotEmpty || cachedChs.isNotEmpty) {
        setState(() {
          if (cachedCats.isNotEmpty) _categories = cachedCats;
          if (cachedChs.isNotEmpty) {
            _allChannels = cachedChs;
            _channels = _filterChannelsForSelected(cachedChs);
          }
          _loadingCategories = cachedCats.isEmpty;
          _loadingChannels = cachedChs.isEmpty;
          _error = null;
        });
      }
    }

    if (_categories.isEmpty && _allChannels.isEmpty) {
      setState(() {
        _loadingCategories = true;
        _loadingChannels = true;
        _error = null;
      });
    }

    try {
      // 1) Fetch categories + full channels in parallel, but render categories
      //    and a fast initial batch immediately instead of blocking on all 10k+.
      final catsFuture = _service.getCategories(forceRefresh: forceRefresh);
      final allFuture = _service.getChannels(forceRefresh: forceRefresh);

      final cats = await catsFuture;
      if (!mounted || serial != _requestSerial) return;
      if (cats.isNotEmpty) {
        setState(() {
          _categories = cats;
          _loadingCategories = false;
        });
      }

      // If "الكل" has no cached channels yet, fetch the top 4 categories in
      // parallel so the viewport AND below-the-fold fill immediately with
      // diverse folders & channels (not just 3 beIN folders), while the full
      // list finishes downloading in the background.
      if (_channels.isEmpty && cats.isNotEmpty) {
        unawaited(() async {
          try {
            final initialCats = cats.take(4).toList(growable: false);
            final batches = await Future.wait(
              initialCats.map(
                (c) => _service
                    .getChannels(categoryId: c.id)
                    .catchError((_) => const <TvChannel>[]),
              ),
            );
            if (!mounted || serial != _requestSerial) return;
            if (_allChannels.isEmpty) {
              final merged = <TvChannel>[];
              final seen = <int>{};
              for (final batch in batches) {
                for (final ch in batch) {
                  if (seen.add(ch.id)) merged.add(ch);
                }
              }
              if (merged.isNotEmpty) {
                setState(() {
                  _channels = merged;
                  _loadingChannels = false;
                  _error = null;
                });
                _prefetchVisibleLogos(_gridEntries);
              }
            }
          } catch (_) {}
        }());
      }

      final all = await allFuture;
      if (!mounted || serial != _requestSerial) return;
      setState(() {
        _categories = cats;
        _allChannels = all;
        _channels = _filterChannelsForSelected(all);
        _loadingCategories = false;
        _loadingChannels = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || serial != _requestSerial) return;
      setState(() {
        _loadingCategories = false;
        _loadingChannels = false;
        if (_allChannels.isEmpty) _error = _friendlyError(e);
      });
    }
  }

  void _ensureCategoryIndex(List<TvChannel> source) {
    if (identical(_indexedAllChannelsRef, source)) return;
    _indexedAllChannelsRef = source;
    _channelsByCategory.clear();
    _categoryEntriesCache.clear();
    for (final ch in source) {
      (_channelsByCategory[ch.categoryId] ??= <TvChannel>[]).add(ch);
    }
  }

  List<TvChannel> _filterChannelsForSelected(List<TvChannel> source) {
    _ensureCategoryIndex(source);
    if (_selectedCategory == null || _selectedCategory == _kFavoritesFilterId) {
      return source;
    }
    return _channelsByCategory[_selectedCategory!] ?? const <TvChannel>[];
  }

  Future<void> _selectCategory(String? id) async {
    if (_selectedCategory == id && !_loadingChannels) return;
    final serial = ++_requestSerial;
    if (_allChannels.isNotEmpty) {
      setState(() {
        _selectedCategory = id;
        _visibleLimit = _kInitialVisibleCount;
        _channels = _filterChannelsForSelected(_allChannels);
        _loadingChannels = false;
        _error = null;
      });
      return;
    }

    setState(() {
      _selectedCategory = id;
      _loadingChannels = true;
      _error = null;
    });
    try {
      final channels = await _service.getChannels(
        categoryId: id == _kFavoritesFilterId ? null : id,
      );
      if (!mounted || serial != _requestSerial) return;
      setState(() {
        _channels = channels;
        _loadingChannels = false;
      });
    } catch (e) {
      if (!mounted || serial != _requestSerial) return;
      setState(() {
        _loadingChannels = false;
        _error = _friendlyError(e);
      });
    }
  }

  void _onSearch(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 180), () {
      if (mounted) {
        setState(() {
          _query = value.trim().toLowerCase();
          _visibleLimit = _kInitialVisibleCount;
        });
      }
    });
  }

  List<TvGridEntry> get _gridEntries {
    if (_cachedGridEntries != null &&
        identical(_cachedChannelsRef, _channels) &&
        identical(_cachedCategoriesRef, _categories) &&
        _cachedQuery == _query &&
        _cachedSelectedCategory == _selectedCategory &&
        _cachedPrefsVersion == _prefsVersion) {
      return _cachedGridEntries!;
    }

    late final List<TvGridEntry> result;
    if (_query.isNotEmpty) {
      final matched = _channels
          .where((e) => e.name.toLowerCase().contains(_query))
          .toList(growable: false);
      result = TvSmartOrganizer.buildHomeEntries(
        channels: matched,
        categories: _categories,
        prefs: _tvPrefs,
        groupIntoFolders: false,
      );
    } else {
      final cacheKey = '${_selectedCategory ?? '__all__'}#$_prefsVersion#${_channels.length}';
      final memoized = _categoryEntriesCache[cacheKey];
      if (memoized != null) {
        result = memoized;
      } else {
        final entries = TvSmartOrganizer.buildHomeEntries(
          channels: _channels,
          categories: _categories,
          prefs: _tvPrefs,
          groupIntoFolders: true,
        );
        if (_selectedCategory == _kFavoritesFilterId) {
          result = entries.where((entry) {
            if (entry.isFolder) {
              return _tvPrefs.isFolderFavorite(entry.folder!.id);
            }
            return _tvPrefs.isChannelFavorite(entry.channel!.id);
          }).toList(growable: false);
        } else {
          result = entries;
        }
        _categoryEntriesCache[cacheKey] = result;
      }
    }

    _cachedChannelsRef = _channels;
    _cachedCategoriesRef = _categories;
    _cachedQuery = _query;
    _cachedSelectedCategory = _selectedCategory;
    _cachedPrefsVersion = _prefsVersion;
    _cachedGridEntries = result;
    return result;
  }

  Future<void> _handleHomeReorder(
    String draggedId,
    String targetId,
    List<TvGridEntry> visibleEntries,
  ) async {
    final ids = visibleEntries.map((e) => e.entryId).toList(growable: true);
    final fromIdx = ids.indexOf(draggedId);
    final toIdx = ids.indexOf(targetId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    final moved = ids.removeAt(fromIdx);
    ids.insert(toIdx, moved);
    await _tvPrefs.saveHomeOrder(ids);
  }

  void _openChannel(TvChannel channel) {
    final key = channel.groupKey;
    final variants = _allChannels
        .where((item) => item.groupKey == key)
        .toList(growable: false);
    final categoryById = <String, String>{
      for (final c in _categories) c.id: c.name,
    };
    final orderedForRail = TvSmartOrganizer.sortChannelList(
      channels: _channels.isNotEmpty ? _channels : _allChannels,
      categoryById: categoryById,
      prefs: _tvPrefs,
    );
    Navigator.of(context).push(
      CinematyPageRoute(
        builder: (_) => TvPlayerScreen(
          channel: channel,
          channels: orderedForRail,
          variants: variants.length > 1 ? variants : const [],
          service: _service,
        ),
      ),
    );
  }

  void _openFolder(TvSmartFolder folder) {
    Navigator.of(context).push(
      CinematyPageRoute(
        builder: (_) => TvChannelGroupScreen(
          folder: folder,
          allChannels: _allChannels,
          categories: _categories,
        ),
      ),
    );
  }

  String _friendlyError(Object error) {
    final text = '$error';
    if (text.contains('TV_SOURCE_NOT_CONFIGURED')) {
      return 'مصدر التلفاز غير مهيأ بعد. أضف بيانات اشتراك Xtream المصرح لك باستخدامها إلى إعدادات البناء.';
    }
    return 'تعذر تحميل القنوات. تحقق من اتصال الإنترنت ومصدر التلفاز ثم حاول مرة أخرى.';
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final entries = _gridEntries;
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    final heroHeight = landscape
        ? (size.height * .78).clamp(300.0, 520.0).toDouble()
        : (size.height * .64).clamp(430.0, 620.0).toDouble();
    final favCount =
        _tvPrefs.favoriteChannelIds.length + _tvPrefs.favoriteFolderIds.length;

    return Scaffold(
      appBar: const CinematyTopBar(section: 'التلفاز'),
      body: RefreshIndicator(
        onRefresh: () async {
          await _loadInitial(forceRefresh: true);
          if (!_settings.hideTvScoreboard) await _loadHero();
        },
        child: CustomScrollView(
          key: const PageStorageKey('tv-scroll'),
          controller: _scrollController,
          cacheExtent: 450,
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (!_settings.hideTvScoreboard && (_heroLoading || _heroes.isNotEmpty))
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    landscape ? 12 : 10,
                    landscape ? 8 : 10,
                    landscape ? 12 : 10,
                    landscape ? 12 : 14,
                  ),
                  child: SizedBox(
                    height: heroHeight,
                    child: _heroLoading && _heroes.isEmpty
                        ? _MobileHeroLoading(landscape: landscape)
                        : MobileMatchHeroCarousel(
                            items: _heroes,
                            controller: _heroPageController,
                            currentIndex: _heroIndex,
                            onPageChanged: _onHeroPageChanged,
                            onWatch: _watchHero,
                          ),
                  ),
                ),
              ),
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  kIsWeb ? 30 : 18,
                  kIsWeb ? 24 : 8,
                  kIsWeb ? 30 : 18,
                  12,
                ),
                child: _TvSearchField(
                  controller: _searchController,
                  onChanged: _onSearch,
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: SizedBox(
                height: 48,
                child: _loadingCategories
                    ? const _CategorySkeleton()
                    : ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        children: [
                          _CategoryChip(
                            title: 'الكل',
                            selected: _selectedCategory == null,
                            onTap: () => _selectCategory(null),
                          ),
                          _CategoryChip(
                            title: favCount > 0 ? '★ المفضلة ($favCount)' : '★ المفضلة',
                            selected: _selectedCategory == _kFavoritesFilterId,
                            onTap: () => _selectCategory(_kFavoritesFilterId),
                          ),
                          ..._categories.map(
                            (category) => _CategoryChip(
                              title: category.name,
                              selected: _selectedCategory == category.id,
                              onTap: () => _selectCategory(category.id),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 10)),
            if (_editMode)
              SliverToBoxAdapter(
                child: TvReorderBanner(
                  onDone: () => setState(() => _editMode = false),
                  onReset: _tvPrefs.hasCustomHomeOrder
                      ? () => unawaited(_tvPrefs.resetHomeOrder())
                      : null,
                ),
              ),
            if (_error != null)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _TvErrorState(message: _error!, onRetry: _loadInitial),
              )
            else if (_loadingChannels)
              const SliverPadding(
                padding: EdgeInsets.fromLTRB(18, 4, 18, 130),
                sliver: _ChannelSkeletonGrid(),
              )
            else if (entries.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(28, 20, 28, 130),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _selectedCategory == _kFavoritesFilterId
                              ? Icons.star_outline_rounded
                              : Icons.live_tv_rounded,
                          size: 48,
                          color: Colors.white.withOpacity(.18),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _selectedCategory == _kFavoritesFilterId
                              ? 'لا توجد قنوات أو مجلدات مفضلة بعد'
                              : 'لا توجد قنوات',
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w900),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _selectedCategory == _kFavoritesFilterId
                              ? 'اضغط على أيقونة النجمة داخل أي قناة أو مجلد لتثبيتها في الأعلى.'
                              : _query.isEmpty
                                  ? 'هذا التصنيف لا يحتوي على قنوات.'
                                  : 'لا توجد قناة مطابقة لبحثك.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white.withOpacity(.55)),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  kIsWeb ? 30 : 18,
                  4,
                  kIsWeb ? 30 : 18,
                  kIsWeb ? 48 : 130,
                ),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: kIsWeb ? 300 : 220,
                    mainAxisExtent: kIsWeb ? 204 : 162,
                    crossAxisSpacing: kIsWeb ? 18 : 12,
                    mainAxisSpacing: kIsWeb ? 18 : 12,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, index) {
                      final entry = entries[index];
                      final childCard = entry.isFolder
                          ? _SmartFolderCard(
                              folder: entry.folder!,
                              isFavorite:
                                  _tvPrefs.isFolderFavorite(entry.folder!.id),
                              editMode: _editMode,
                              onTap: _editMode
                                  ? null
                                  : () => _openFolder(entry.folder!),
                              onToggleFavorite: () {
                                HapticFeedback.mediumImpact();
                                unawaited(_tvPrefs
                                    .toggleFolderFavorite(entry.folder!.id));
                              },
                            )
                          : _ChannelCard(
                              channel: entry.channel!,
                              isFavorite:
                                  _tvPrefs.isChannelFavorite(entry.channel!.id),
                              editMode: _editMode,
                              onTap: _editMode
                                  ? null
                                  : () => _openChannel(entry.channel!),
                              onToggleFavorite: () {
                                HapticFeedback.mediumImpact();
                                unawaited(_tvPrefs
                                    .toggleChannelFavorite(entry.channel!.id));
                              },
                            );

                      return TvDraggableGridTile<String>(
                        key: ValueKey(entry.entryId),
                        itemId: entry.entryId,
                        index: index,
                        editMode: _editMode,
                        onEnterEditMode: () {
                          if (!_editMode) setState(() => _editMode = true);
                        },
                        onReorder: (draggedId, targetId) {
                          unawaited(
                              _handleHomeReorder(draggedId, targetId, entries));
                        },
                        child: childCard,
                      );
                    },
                    childCount: entries.length > _visibleLimit
                        ? _visibleLimit
                        : entries.length,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SmartFolderCard extends StatelessWidget {
  const _SmartFolderCard({
    required this.folder,
    required this.isFavorite,
    required this.editMode,
    required this.onTap,
    required this.onToggleFavorite,
  });

  final TvSmartFolder folder;
  final bool isFavorite;
  final bool editMode;
  final VoidCallback? onTap;
  final VoidCallback onToggleFavorite;

  @override
  Widget build(BuildContext context) {
    final icons = folder.previewIcons;
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [
                folder.accentColor.withOpacity(.22),
                AppColors.surface,
                AppColors.surface,
              ],
            ),
            border: Border.all(
              color: isFavorite
                  ? const Color(0xFFFBBF24).withOpacity(.55)
                  : folder.accentColor.withOpacity(.28),
              width: isFavorite ? 1.4 : 1.0,
            ),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 30, 12, 48),
                  child: icons.isNotEmpty
                      ? _FolderLogoMosaic(icons: icons)
                      : Center(
                          child: Icon(
                            folder.icon,
                            size: 40,
                            color: folder.accentColor.withOpacity(.85),
                          ),
                        ),
                ),
              ),
              Positioned(
                top: 8,
                left: 8,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                  decoration: BoxDecoration(
                    color: folder.accentColor.withOpacity(.92),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.folder_rounded,
                          size: 10, color: Colors.white),
                      const SizedBox(width: 4),
                      Text(
                        '${folder.channels.length}',
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w900,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: Material(
                  color: Colors.black.withOpacity(.48),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onToggleFavorite,
                    child: Padding(
                      padding: const EdgeInsets.all(5.5),
                      child: Icon(
                        isFavorite
                            ? Icons.star_rounded
                            : Icons.star_outline_rounded,
                        size: 16,
                        color: isFavorite
                            ? const Color(0xFFFBBF24)
                            : Colors.white70,
                      ),
                    ),
                  ),
                ),
              ),
              if (editMode)
                Positioned(
                  bottom: 46,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: AppColors.redBright.withOpacity(.85),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.drag_indicator_rounded,
                        size: 14, color: Colors.white),
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceHigh.withOpacity(.96),
                    border: Border(
                      top: BorderSide(color: Colors.white.withOpacity(.05)),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        folder.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w900),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        isFavorite
                            ? '★ مجلد مثبّت • ${folder.channels.length} قناة'
                            : 'مجلد • ${folder.channels.length} قناة',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: isFavorite
                              ? const Color(0xFFFBBF24)
                              : Colors.white.withOpacity(.54),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MobileHeroLoading extends StatelessWidget {
  const _MobileHeroLoading({required this.landscape});
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    return CinematyShimmer(
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(landscape ? 18 : 28),
          border: Border.all(color: Colors.white.withOpacity(.05)),
        ),
      ),
    );
  }
}

class _TvSearchField extends StatelessWidget {
  const _TvSearchField({required this.controller, required this.onChanged});
  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      onChanged: onChanged,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: 'ابحث عن قناة…',
        prefixIcon: const Icon(Icons.search_rounded),
        filled: true,
        fillColor: AppColors.surface,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: Colors.white.withOpacity(.06)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: Colors.white.withOpacity(.06)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: AppColors.redBright.withOpacity(.7)),
        ),
      ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.title,
    required this.selected,
    required this.onTap,
  });
  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: ChoiceChip(
        label: Text(title),
        selected: selected,
        onSelected: (_) => onTap(),
        selectedColor: AppColors.redBright.withOpacity(.18),
        backgroundColor: AppColors.surface,
        side: BorderSide(
          color: selected
              ? AppColors.redBright.withOpacity(.45)
              : Colors.white.withOpacity(.05),
        ),
        labelStyle: TextStyle(
          color: selected ? Colors.white : Colors.white.withOpacity(.68),
          fontWeight: FontWeight.w900,
          fontSize: 12,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      ),
    );
  }
}

class _ChannelCard extends StatelessWidget {
  const _ChannelCard({
    required this.channel,
    required this.isFavorite,
    required this.editMode,
    required this.onTap,
    required this.onToggleFavorite,
  });

  final TvChannel channel;
  final bool isFavorite;
  final bool editMode;
  final VoidCallback? onTap;
  final VoidCallback onToggleFavorite;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: isFavorite
                ? Border.all(
                    color: const Color(0xFFFBBF24).withOpacity(.55),
                    width: 1.4,
                  )
                : null,
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 42),
                  child: CinematyNetworkImage(
                    url: channel.icon,
                    fit: BoxFit.contain,
                    memCacheWidth: 420,
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              Positioned(
                top: 8,
                left: 8,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7.5, vertical: 3.5),
                  decoration: BoxDecoration(
                    color: Colors.red.withOpacity(.88),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.circle, size: 6, color: Colors.white),
                      SizedBox(width: 4),
                      Text(
                        'مباشر',
                        style: TextStyle(
                            fontSize: 8.5, fontWeight: FontWeight.w900),
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: Material(
                  color: Colors.black.withOpacity(.48),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onToggleFavorite,
                    child: Padding(
                      padding: const EdgeInsets.all(5.5),
                      child: Icon(
                        isFavorite
                            ? Icons.star_rounded
                            : Icons.star_outline_rounded,
                        size: 16,
                        color: isFavorite
                            ? const Color(0xFFFBBF24)
                            : Colors.white70,
                      ),
                    ),
                  ),
                ),
              ),
              if (editMode)
                Positioned(
                  bottom: 42,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: AppColors.redBright.withOpacity(.85),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.drag_indicator_rounded,
                        size: 14, color: Colors.white),
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 9, 10, 10),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceHigh.withOpacity(.96),
                    border: Border(
                      top: BorderSide(
                        color: isFavorite
                            ? const Color(0xFFFBBF24).withOpacity(.32)
                            : Colors.white.withOpacity(.04),
                      ),
                    ),
                  ),
                  child: Text(
                    channel.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w900),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TvErrorState extends StatelessWidget {
  const _TvErrorState({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(28, 20, 28, 130),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.live_tv_rounded,
                size: 50, color: Colors.white.withOpacity(.22)),
            const SizedBox(height: 14),
            const Text(
              'تعذر فتح التلفاز',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style:
                  TextStyle(height: 1.6, color: Colors.white.withOpacity(.58)),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CategorySkeleton extends StatelessWidget {
  const _CategorySkeleton();
  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
      itemCount: 5,
      separatorBuilder: (_, __) => const SizedBox(width: 8),
      itemBuilder: (_, i) => CinematyShimmer(
        child: Container(
          width: i == 0 ? 66 : 94,
          decoration: BoxDecoration(
            color: AppColors.surfaceHigh,
            borderRadius: BorderRadius.circular(999),
          ),
        ),
      ),
    );
  }
}

class _ChannelSkeletonGrid extends StatelessWidget {
  const _ChannelSkeletonGrid();
  @override
  Widget build(BuildContext context) {
    return SliverGrid(
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 220,
        mainAxisExtent: 162,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      delegate: SliverChildBuilderDelegate(
        (_, __) => CinematyShimmer(
          child: Container(
            decoration: BoxDecoration(
              color: AppColors.surfaceHigh,
              borderRadius: BorderRadius.circular(20),
            ),
          ),
        ),
        childCount: 10,
      ),
    );
  }
}


class _FolderLogoMosaic extends StatelessWidget {
  const _FolderLogoMosaic({required this.icons});

  final List<String> icons;

  Widget _tile(String url) => Expanded(
        child: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(.28),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: Colors.white.withOpacity(.06)),
          ),
          child: CinematyNetworkImage(
            url: url,
            fit: BoxFit.contain,
            memCacheWidth: 140,
            borderRadius: BorderRadius.circular(6),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final count = icons.length.clamp(1, 4);
    if (count == 1) {
      return Center(
        child: SizedBox(
          width: 72,
          height: 48,
          child: Row(children: [_tile(icons[0])]),
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              _tile(icons[0]),
              const SizedBox(width: 6),
              _tile(icons[1]),
            ],
          ),
        ),
        if (count > 2) ...[
          const SizedBox(height: 6),
          Expanded(
            child: Row(
              children: [
                _tile(icons[2]),
                const SizedBox(width: 6),
                if (count > 3) _tile(icons[3]) else const Spacer(),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
