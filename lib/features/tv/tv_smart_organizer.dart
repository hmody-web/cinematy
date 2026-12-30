import 'package:flutter/material.dart';

import 'bein_channel_resolver.dart';
import 'tv_models.dart';
import 'tv_preferences_store.dart';

/// Represents a smart folder grouping related TV channels (e.g., beIN N/G/F, MBC, OSN).
class TvSmartFolder {
  const TvSmartFolder({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.channels,
    required this.accentColor,
    required this.icon,
    this.badge,
    this.priority = 50,
  });

  final String id;
  final String title;
  final String subtitle;
  final List<TvChannel> channels;
  final Color accentColor;
  final IconData icon;
  final String? badge;
  final int priority;

  String get entryId => 'folder:$id';

  List<String> get previewIcons => channels
      .map((c) => c.icon.trim())
      .where((u) => u.isNotEmpty)
      .toSet()
      .take(4)
      .toList(growable: false);
}

/// An item rendered in the main TV grid: either a smart folder or a channel card.
class TvGridEntry {
  const TvGridEntry._({
    required this.entryId,
    this.folder,
    this.channel,
    this.isPinnedFavoriteShortcut = false,
  });

  factory TvGridEntry.folder(TvSmartFolder folder) => TvGridEntry._(
        entryId: folder.entryId,
        folder: folder,
      );

  factory TvGridEntry.channel(
    TvChannel channel, {
    bool isPinnedFavoriteShortcut = false,
  }) =>
      TvGridEntry._(
        entryId: isPinnedFavoriteShortcut
            ? 'fav_channel:${channel.id}'
            : 'channel:${channel.id}',
        channel: channel,
        isPinnedFavoriteShortcut: isPinnedFavoriteShortcut,
      );

  final String entryId;
  final TvSmartFolder? folder;
  final TvChannel? channel;
  final bool isPinnedFavoriteShortcut;

  bool get isFolder => folder != null;
}

class _NetworkRule {
  const _NetworkRule({
    required this.id,
    required this.title,
    required this.patterns,
    required this.accentColor,
    required this.icon,
    required this.priority,
    this.badge,
  });

  final String id;
  final String title;
  final List<String> patterns;
  final Color accentColor;
  final IconData icon;
  final int priority;
  final String? badge;
}

/// Organizes live TV channels into:
/// 1. Pinned favorite channels & folders at the very top.
/// 2. Isolated beIN Sports folders: (N), (G), (F), and general beIN, with each
///    folder sorted strictly from beIN 1 to the last beIN channel.
/// 3. Smart network folders (MBC, OSN, SSC, Rotana, Shahid, Abu Dhabi, Al Kass,
///    Al Jazeera, Al Arabiya, Iraqi, Kids, Sky, plus dynamic multi-channel brands).
/// 4. Standalone channels sorted cleanly.
class TvSmartOrganizer {
  const TvSmartOrganizer._();

  static const List<_NetworkRule> _knownNetworks = <_NetworkRule>[
    _NetworkRule(
      id: 'ssc',
      title: 'SSC Sports',
      badge: 'SPORTS',
      patterns: ['ssc', 'اس اس سي', 'شاهد الرياضية'],
      accentColor: Color(0xFF0EA5E9),
      icon: Icons.sports_soccer_rounded,
      priority: 10,
    ),
    _NetworkRule(
      id: 'alkass',
      title: 'قنوات الكأس',
      badge: 'SPORTS',
      patterns: ['alkass', 'al kass', 'الكاس', 'الكأس'],
      accentColor: Color(0xFFF59E0B),
      icon: Icons.emoji_events_rounded,
      priority: 11,
    ),
    _NetworkRule(
      id: 'abudhabi_sports',
      title: 'أبوظبي الرياضية',
      badge: 'SPORTS',
      patterns: ['ad sport', 'abu dhabi sport', 'ابوظبي الرياض', 'أبوظبي الرياض', 'ابو ظبي الرياض'],
      accentColor: Color(0xFF10B981),
      icon: Icons.sports_rounded,
      priority: 12,
    ),
    _NetworkRule(
      id: 'mbc',
      title: 'مجموعة MBC',
      badge: 'MBC',
      patterns: ['mbc', 'ام بي سي', 'إم بي سي'],
      accentColor: Color(0xFFEC4899),
      icon: Icons.tv_rounded,
      priority: 14,
    ),
    _NetworkRule(
      id: 'osn',
      title: 'شبكة OSN',
      badge: 'OSN',
      patterns: ['osn', 'او اس ان', 'أو إس إن'],
      accentColor: Color(0xFFEF4444),
      icon: Icons.movie_filter_rounded,
      priority: 15,
    ),
    _NetworkRule(
      id: 'shahid',
      title: 'شاهد VIP',
      badge: 'VIP',
      patterns: ['shahid', 'شاهد'],
      accentColor: Color(0xFF22C55E),
      icon: Icons.play_circle_filled_rounded,
      priority: 16,
    ),
    _NetworkRule(
      id: 'rotana',
      title: 'مجموعة روتانا',
      badge: 'ROTANA',
      patterns: ['rotana', 'روتانا'],
      accentColor: Color(0xFF16A34A),
      icon: Icons.local_movies_rounded,
      priority: 17,
    ),
    _NetworkRule(
      id: 'netflix',
      title: 'Netflix & Cinema',
      badge: 'MOVIES',
      patterns: ['netflix', 'نتفلكس', 'نتفليكس'],
      accentColor: Color(0xFFE50914),
      icon: Icons.theaters_rounded,
      priority: 18,
    ),
    _NetworkRule(
      id: 'art',
      title: 'قنوات ART',
      badge: 'ART',
      patterns: ['art aflam', 'art hikayat', 'art cinema', 'art ', 'ايه ار تي'],
      accentColor: Color(0xFFF97316),
      icon: Icons.movie_creation_rounded,
      priority: 19,
    ),
    _NetworkRule(
      id: 'iraq',
      title: 'القنوات العراقية',
      badge: 'IRAQ',
      patterns: [
        'iraqi', 'iraqia', 'aliraqia', 'العراقية', 'الشرقية', 'sharqiya',
        'utv', 'الرابعة', 'alrabiaa', 'rabiaa', 'دجلة', 'dijlah',
        'السومرية', 'sumaria', 'الرشيد', 'alrasheed', 'سما الموصل', 'بغداد', 'baghdad',
      ],
      accentColor: Color(0xFFDC2626),
      icon: Icons.flag_rounded,
      priority: 20,
    ),
    _NetworkRule(
      id: 'kids',
      title: 'قنوات الأطفال',
      badge: 'KIDS',
      patterns: [
        'spacetoon', 'سبيستون', 'سبيس تون', 'cartoon network', 'كرتون نتورك',
        'disney', 'ديزني', 'nickelodeon', 'نيكلوديون', 'mbc3', 'mbc 3', 'طيور الجنة',
        'ماجد', 'majid', 'براعم', 'baraem', 'جيم', 'jeem',
      ],
      accentColor: Color(0xFFA855F7),
      icon: Icons.child_care_rounded,
      priority: 21,
    ),
    _NetworkRule(
      id: 'aljazeera',
      title: 'شبكة الجزيرة',
      badge: 'NEWS',
      patterns: ['aljazeera', 'al jazeera', 'الجزيرة'],
      accentColor: Color(0xFFD97706),
      icon: Icons.public_rounded,
      priority: 22,
    ),
    _NetworkRule(
      id: 'alarabiya',
      title: 'العربية والحدث',
      badge: 'NEWS',
      patterns: ['alarabiya', 'al arabiya', 'العربية', 'الحدث', 'alhadath', 'al hadath'],
      accentColor: Color(0xFF6366F1),
      icon: Icons.newspaper_rounded,
      priority: 23,
    ),
    _NetworkRule(
      id: 'natgeo',
      title: 'وثائقيات وناشيونال',
      badge: 'DOC',
      patterns: ['nat geo', 'national geographic', 'ناشيونال', 'discovery', 'ديسكفري', 'الجزيرة الوثائقية'],
      accentColor: Color(0xFFEAB308),
      icon: Icons.explore_rounded,
      priority: 24,
    ),
    _NetworkRule(
      id: 'sky',
      title: 'شبكة Sky',
      badge: 'SKY',
      patterns: ['sky sports', 'sky cinema', 'sky news', 'سكاي'],
      accentColor: Color(0xFF3B82F6),
      icon: Icons.live_tv_rounded,
      priority: 25,
    ),
    _NetworkRule(
      id: 'almajd',
      title: 'شبكة المجد',
      badge: 'MAJD',
      patterns: ['almajd', 'al majd', 'المجد'],
      accentColor: Color(0xFF14B8A6),
      icon: Icons.auto_awesome_rounded,
      priority: 26,
    ),
  ];

  /// Builds the ordered list of folders & standalone channels for the main TV grid.
  static List<TvGridEntry> buildHomeEntries({
    required List<TvChannel> channels,
    required List<TvCategory> categories,
    required TvPreferencesStore prefs,
    bool groupIntoFolders = true,
  }) {
    if (channels.isEmpty) return const <TvGridEntry>[];

    final categoryById = <String, String>{
      for (final c in categories) c.id: c.name,
    };

    if (!groupIntoFolders) {
      final sorted = sortChannelList(
        channels: channels,
        categoryById: categoryById,
        prefs: prefs,
      );
      return sorted.map((c) => TvGridEntry.channel(c)).toList(growable: false);
    }

    // 1. Isolate beIN Sports channels into N, G, F, and general folders.
    final beinN = <TvChannel>[];
    final beinG = <TvChannel>[];
    final beinF = <TvChannel>[];
    final beinOther = <TvChannel>[];
    final nonBein = <TvChannel>[];

    for (final ch in channels) {
      final catName = categoryById[ch.categoryId] ?? '';
      final isBein = BeinChannelResolver.isBeinLabel(ch.name) ||
          BeinChannelResolver.isBeinLabel(ch.epgChannelId ?? '') ||
          BeinChannelResolver.isBeinLabel(catName);
      if (isBein) {
        final variant = BeinChannelResolver.streamVariant(<String>[
          ch.name,
          ch.epgChannelId ?? '',
          catName,
        ]);
        if (variant == 'N') {
          beinN.add(ch);
        } else if (variant == 'G') {
          beinG.add(ch);
        } else if (variant == 'F') {
          beinF.add(ch);
        } else {
          beinOther.add(ch);
        }
      } else {
        nonBein.add(ch);
      }
    }

    final folders = <TvSmartFolder>[];

    void addBeinFolder({
      required String id,
      required String title,
      required String subtitle,
      required String badge,
      required Color color,
      required int priority,
      required List<TvChannel> list,
    }) {
      if (list.isEmpty) return;
      final ordered = sortFolderChannels(
        folderId: id,
        channels: list,
        categoryById: categoryById,
        prefs: prefs,
        isBeinFolder: true,
      );
      folders.add(
        TvSmartFolder(
          id: id,
          title: title,
          subtitle: subtitle,
          badge: badge,
          accentColor: color,
          icon: Icons.sports_soccer_rounded,
          priority: priority,
          channels: ordered,
        ),
      );
    }

    addBeinFolder(
      id: 'bein_n',
      title: 'beIN Sports (N)',
      subtitle: 'بث سيرفر N — مرتبة من 1 إلى الأخيرة',
      badge: 'N',
      color: const Color(0xFF9333EA),
      priority: 1,
      list: beinN,
    );
    addBeinFolder(
      id: 'bein_g',
      title: 'beIN Sports (G)',
      subtitle: 'بث سيرفر G — مرتبة من 1 إلى الأخيرة',
      badge: 'G',
      color: const Color(0xFF10B981),
      priority: 2,
      list: beinG,
    );
    addBeinFolder(
      id: 'bein_f',
      title: 'beIN Sports (F)',
      subtitle: 'بث سيرفر F — مرتبة من 1 إلى الأخيرة',
      badge: 'F',
      color: const Color(0xFFF59E0B),
      priority: 3,
      list: beinF,
    );
    addBeinFolder(
      id: 'bein_other',
      title: 'beIN Sports',
      subtitle: 'قنوات beIN Sports — مرتبة من 1 إلى الأخيرة',
      badge: 'beIN',
      color: const Color(0xFF7C3AED),
      priority: 4,
      list: beinOther,
    );

    // 2. Group remaining channels into known smart network folders.
    final knownBuckets = <String, List<TvChannel>>{};
    final unmatched = <TvChannel>[];

    for (final ch in nonBein) {
      final catName = categoryById[ch.categoryId] ?? '';
      final rule = _matchKnownNetwork(ch.name, catName);
      if (rule != null) {
        knownBuckets.putIfAbsent(rule.id, () => <TvChannel>[]).add(ch);
      } else {
        unmatched.add(ch);
      }
    }

    for (final rule in _knownNetworks) {
      final bucket = knownBuckets[rule.id];
      if (bucket == null || bucket.length < 2) {
        if (bucket != null) unmatched.addAll(bucket);
        continue;
      }
      final ordered = sortFolderChannels(
        folderId: rule.id,
        channels: bucket,
        categoryById: categoryById,
        prefs: prefs,
      );
      folders.add(
        TvSmartFolder(
          id: rule.id,
          title: rule.title,
          subtitle: '${ordered.length} قناة ضمن المجموعة',
          badge: rule.badge,
          accentColor: rule.accentColor,
          icon: rule.icon,
          priority: rule.priority,
          channels: ordered,
        ),
      );
    }

    // 3. Dynamic smart clustering for any remaining brand with >= 2 channels.
    final dynamicBuckets = <String, List<TvChannel>>{};
    final dynamicLabels = <String, String>{};
    final standalone = <TvChannel>[];

    for (final ch in unmatched) {
      final root = _extractDynamicBrandRoot(ch.name);
      if (root == null) {
        standalone.add(ch);
        continue;
      }
      final key = root.key;
      dynamicBuckets.putIfAbsent(key, () => <TvChannel>[]).add(ch);
      dynamicLabels.putIfAbsent(key, () => root.displayTitle);
    }

    final dynamicKeys = dynamicBuckets.keys.toList()..sort();
    for (final key in dynamicKeys) {
      final list = dynamicBuckets[key]!;
      if (list.length < 2) {
        standalone.addAll(list);
        continue;
      }
      final folderId = 'dyn_$key';
      final ordered = sortFolderChannels(
        folderId: folderId,
        channels: list,
        categoryById: categoryById,
        prefs: prefs,
      );
      folders.add(
        TvSmartFolder(
          id: folderId,
          title: dynamicLabels[key] ?? key.toUpperCase(),
          subtitle: '${ordered.length} قناة ضمن المجموعة',
          badge: 'مجلد',
          accentColor: const Color(0xFF475569),
          icon: Icons.folder_special_rounded,
          priority: 60,
          channels: ordered,
        ),
      );
    }

    folders.sort((a, b) {
      final p = a.priority.compareTo(b.priority);
      if (p != 0) return p;
      return a.title.compareTo(b.title);
    });

    final sortedStandalone = sortChannelList(
      channels: standalone,
      categoryById: categoryById,
      prefs: prefs,
    );

    // 4. Build default entry list:
    //    Pinned favorite channels (even if they live inside a folder!) go first
    //    so adding ANY channel to favorites immediately pins it to #1 at the top.
    final visibleById = <int, TvChannel>{
      for (final ch in channels) ch.id: ch,
    };
    final standaloneIds = sortedStandalone.map((c) => c.id).toSet();

    final pinnedChannelEntries = <TvGridEntry>[];
    for (final favId in prefs.favoriteChannelIds) {
      final ch = visibleById[favId];
      if (ch == null) continue;
      // Avoid duplicating if it is already a standalone card.
      final isShortcut = !standaloneIds.contains(favId);
      pinnedChannelEntries.add(
        TvGridEntry.channel(ch, isPinnedFavoriteShortcut: isShortcut),
      );
    }

    final pinnedFolderEntries = <TvGridEntry>[];
    final regularFolderEntries = <TvGridEntry>[];
    for (final folder in folders) {
      if (prefs.isFolderFavorite(folder.id)) {
        pinnedFolderEntries.add(TvGridEntry.folder(folder));
      } else {
        regularFolderEntries.add(TvGridEntry.folder(folder));
      }
    }
    pinnedFolderEntries.sort((a, b) {
      final ra = prefs.folderFavoriteRank(a.folder!.id);
      final rb = prefs.folderFavoriteRank(b.folder!.id);
      return ra.compareTo(rb);
    });

    final regularStandaloneEntries = <TvGridEntry>[
      for (final ch in sortedStandalone)
        if (!prefs.isChannelFavorite(ch.id)) TvGridEntry.channel(ch),
    ];

    final defaultEntries = <TvGridEntry>[
      ...pinnedChannelEntries,
      ...pinnedFolderEntries,
      ...regularFolderEntries,
      ...regularStandaloneEntries,
    ];

    return _applyCustomHomeOrder(defaultEntries, prefs);
  }

  /// Sorts channels inside a folder:
  /// 1. Favorited channels pinned at the very top (in favorite order).
  /// 2. Custom drag-and-drop order if the user reordered this folder.
  /// 3. Default order: for beIN folders strictly 1 -> last beIN number (then quality),
  ///    for other folders natural numeric + alphabetical order.
  static List<TvChannel> sortFolderChannels({
    required String folderId,
    required List<TvChannel> channels,
    required Map<String, String> categoryById,
    required TvPreferencesStore prefs,
    bool isBeinFolder = false,
  }) {
    final defaultSorted = List<TvChannel>.from(channels)
      ..sort((a, b) => _compareChannelsDefault(
            a,
            b,
            categoryById: categoryById,
            preferBeinNumber: isBeinFolder,
          ));

    final customOrder = prefs.folderChannelOrder(folderId);
    final customIndex = <int, int>{
      for (var i = 0; i < customOrder.length; i++) customOrder[i]: i,
    };

    final pinned = <TvChannel>[];
    final rest = <TvChannel>[];

    for (final ch in defaultSorted) {
      if (prefs.isChannelFavorite(ch.id)) {
        pinned.add(ch);
      } else {
        rest.add(ch);
      }
    }

    pinned.sort((a, b) {
      final ca = customIndex[a.id];
      final cb = customIndex[b.id];
      if (ca != null && cb != null) return ca.compareTo(cb);
      return prefs
          .channelFavoriteRank(a.id)
          .compareTo(prefs.channelFavoriteRank(b.id));
    });

    if (customIndex.isNotEmpty) {
      rest.sort((a, b) {
        final ca = customIndex[a.id];
        final cb = customIndex[b.id];
        if (ca != null && cb != null) return ca.compareTo(cb);
        if (ca != null) return -1;
        if (cb != null) return 1;
        return _compareChannelsDefault(
          a,
          b,
          categoryById: categoryById,
          preferBeinNumber: isBeinFolder,
        );
      });
    }

    return <TvChannel>[...pinned, ...rest];
  }

  /// Flat channel sorting (used for search results, player rail, or flat views):
  /// Favorites first -> beIN Sports 1..last -> everything else.
  static List<TvChannel> sortChannelList({
    required List<TvChannel> channels,
    required Map<String, String> categoryById,
    required TvPreferencesStore prefs,
  }) {
    final list = List<TvChannel>.from(channels);
    list.sort((a, b) {
      final fa = prefs.isChannelFavorite(a.id);
      final fb = prefs.isChannelFavorite(b.id);
      if (fa != fb) return fa ? -1 : 1;
      if (fa && fb) {
        return prefs
            .channelFavoriteRank(a.id)
            .compareTo(prefs.channelFavoriteRank(b.id));
      }
      return _compareChannelsDefault(a, b, categoryById: categoryById);
    });
    return list;
  }

  static List<TvGridEntry> _applyCustomHomeOrder(
    List<TvGridEntry> defaultEntries,
    TvPreferencesStore prefs,
  ) {
    final saved = prefs.customHomeOrder;
    if (saved.isEmpty) return defaultEntries;

    final orderIndex = <String, int>{
      for (var i = 0; i < saved.length; i++) saved[i]: i,
    };

    // Keep newly favorited items pinned above non-custom items, while allowing
    // dragged entries to sit exactly where the user dropped them.
    final withCustom = <TvGridEntry>[];
    final newlyPinned = <TvGridEntry>[];
    final others = <TvGridEntry>[];

    for (final entry in defaultEntries) {
      if (orderIndex.containsKey(entry.entryId)) {
        withCustom.add(entry);
      } else {
        final isFav = entry.isFolder
            ? prefs.isFolderFavorite(entry.folder!.id)
            : prefs.isChannelFavorite(entry.channel!.id);
        if (isFav) {
          newlyPinned.add(entry);
        } else {
          others.add(entry);
        }
      }
    }

    withCustom.sort(
      (a, b) => orderIndex[a.entryId]!.compareTo(orderIndex[b.entryId]!),
    );

    return <TvGridEntry>[...newlyPinned, ...withCustom, ...others];
  }

  static int _compareChannelsDefault(
    TvChannel a,
    TvChannel b, {
    required Map<String, String> categoryById,
    bool preferBeinNumber = false,
  }) {
    final catA = categoryById[a.categoryId] ?? '';
    final catB = categoryById[b.categoryId] ?? '';

    final aIsBein = preferBeinNumber ||
        BeinChannelResolver.isBeinLabel(a.name) ||
        BeinChannelResolver.isBeinLabel(catA);
    final bIsBein = preferBeinNumber ||
        BeinChannelResolver.isBeinLabel(b.name) ||
        BeinChannelResolver.isBeinLabel(catB);

    if (aIsBein != bIsBein) return aIsBein ? -1 : 1;

    if (aIsBein && bIsBein) {
      final numA = BeinChannelResolver.channelNumber(a.name) ??
          BeinChannelResolver.channelNumber(a.epgChannelId ?? '');
      final numB = BeinChannelResolver.channelNumber(b.name) ??
          BeinChannelResolver.channelNumber(b.epgChannelId ?? '');
      if (numA != null && numB != null && numA != numB) {
        return numA.compareTo(numB);
      }
      if (numA != null && numB == null) return -1;
      if (numA == null && numB != null) return 1;

      final qA = _qualityRank(a.name);
      final qB = _qualityRank(b.name);
      if (qA != qB) return qA.compareTo(qB);
    }

    return _naturalCompare(a.name, b.name);
  }

  static int _qualityRank(String name) {
    final upper = name.toUpperCase();
    if (upper.contains('4K') || upper.contains('UHD') || upper.contains('2160')) {
      return 0;
    }
    if (upper.contains('FHD') || upper.contains('1080')) return 1;
    if (upper.contains('HEVC') || upper.contains('H265')) return 2;
    if (upper.contains('HD') || upper.contains('720')) return 3;
    if (upper.contains('SD') || upper.contains('480')) return 4;
    return 5;
  }

  static _NetworkRule? _matchKnownNetwork(String name, String category) {
    final lowerName = _normalizeSimple(name);
    for (final rule in _knownNetworks) {
      for (final pattern in rule.patterns) {
        if (lowerName.contains(pattern)) return rule;
      }
    }
    // Check category only for Iraqi / Kids / Sports hints if name didn't match.
    final lowerCat = _normalizeSimple(category);
    if (lowerCat.contains('mbc')) {
      return _knownNetworks.firstWhere((r) => r.id == 'mbc');
    }
    if (lowerCat.contains('osn')) {
      return _knownNetworks.firstWhere((r) => r.id == 'osn');
    }
    if (lowerCat.contains('ssc')) {
      return _knownNetworks.firstWhere((r) => r.id == 'ssc');
    }
    if (lowerCat.contains('rotana') || lowerCat.contains('روتانا')) {
      return _knownNetworks.firstWhere((r) => r.id == 'rotana');
    }
    if (lowerCat.contains('shahid') || lowerCat.contains('شاهد')) {
      return _knownNetworks.firstWhere((r) => r.id == 'shahid');
    }
    return null;
  }

  static ({String key, String displayTitle})? _extractDynamicBrandRoot(
    String rawName,
  ) {
    var cleaned = rawName.trim();
    // Strip leading country/provider prefixes like "AR:", "IQ |", "[AR]", "VIP -".
    cleaned = cleaned.replaceFirst(
      RegExp(r'^[\(\[\{]?\s*(?:AR|EN|UK|US|IQ|SA|AE|QA|EG|LB|SY|KW|VIP|LIVE|HD|FHD|SD|4K)\s*[\)\]\}]?\s*[:|\-–—/]\s*',
          caseSensitive: false),
      '',
    );
    cleaned = cleaned
        .replaceAll(RegExp(r'[\(\[\{][^\)\]\}]*[\)\]\}]'), ' ')
        .replaceAll(
          RegExp(
            r'\b(?:4k|8k|uhd|fhd|hd|sd|hevc|h265|h264|1080p?|720p?|50fps|60fps|raw|vip|live|backup|server|tv|channel|ch)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[_|:/\\\-–—]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    if (cleaned.isEmpty) return null;

    // Take leading non-numeric words (up to 2 words) as the brand family.
    final words = cleaned.split(' ');
    final kept = <String>[];
    for (final word in words) {
      if (RegExp(r'^\d+$').hasMatch(word)) break;
      if (word.length <= 1) continue;
      kept.add(word);
      if (kept.length >= 2) break;
    }
    if (kept.isEmpty) return null;

    final display = kept.join(' ').trim();
    final key = _normalizeSimple(display).replaceAll(' ', '_');
    if (key.length < 3) return null;
    return (key: key, displayTitle: display);
  }

  static String _normalizeSimple(String input) {
    return input
        .toLowerCase()
        .replaceAll('إ', 'ا')
        .replaceAll('أ', 'ا')
        .replaceAll('آ', 'ا')
        .replaceAll('ى', 'ي')
        .replaceAll('ة', 'ه')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static int _naturalCompare(String a, String b) {
    final tokensA = RegExp(r'\d+|\D+').allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
    final tokensB = RegExp(r'\d+|\D+').allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
    final len = tokensA.length < tokensB.length ? tokensA.length : tokensB.length;
    for (var i = 0; i < len; i++) {
      final ta = tokensA[i];
      final tb = tokensB[i];
      if (ta == tb) continue;
      final na = int.tryParse(ta);
      final nb = int.tryParse(tb);
      if (na != null && nb != null) return na.compareTo(nb);
      return ta.compareTo(tb);
    }
    return tokensA.length.compareTo(tokensB.length);
  }
}
