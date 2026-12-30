import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persists Live TV favorites (channels & folders) and custom drag-and-drop
/// ordering for both the main TV grid and channels inside each smart folder.
class TvPreferencesStore extends ChangeNotifier {
  TvPreferencesStore._();

  static final TvPreferencesStore instance = TvPreferencesStore._();

  static const _kFavChannelsKey = 'cinematy_tv_fav_channels_v1';
  static const _kFavFoldersKey = 'cinematy_tv_fav_folders_v1';
  static const _kHomeOrderKey = 'cinematy_tv_home_order_v1';
  static const _kFolderOrderKey = 'cinematy_tv_folder_order_v1';

  bool _loaded = false;
  Future<void>? _loadingFuture;

  List<int> _favoriteChannelIds = <int>[];
  List<String> _favoriteFolderIds = <String>[];
  List<String> _customHomeOrder = <String>[];
  Map<String, List<int>> _customFolderChannelOrder = <String, List<int>>{};

  List<int> get favoriteChannelIds => List.unmodifiable(_favoriteChannelIds);
  List<String> get favoriteFolderIds => List.unmodifiable(_favoriteFolderIds);
  List<String> get customHomeOrder => List.unmodifiable(_customHomeOrder);

  List<int> folderChannelOrder(String folderId) =>
      List.unmodifiable(_customFolderChannelOrder[folderId] ?? const <int>[]);

  bool get hasCustomHomeOrder => _customHomeOrder.isNotEmpty;

  bool hasCustomFolderOrder(String folderId) =>
      (_customFolderChannelOrder[folderId]?.isNotEmpty ?? false);

  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loadingFuture ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      final rawFavChannels = prefs.getStringList(_kFavChannelsKey);
      if (rawFavChannels != null) {
        _favoriteChannelIds = rawFavChannels
            .map(int.tryParse)
            .whereType<int>()
            .toList(growable: true);
      }

      final rawFavFolders = prefs.getStringList(_kFavFoldersKey);
      if (rawFavFolders != null) {
        _favoriteFolderIds = rawFavFolders
            .where((e) => e.trim().isNotEmpty)
            .toList(growable: true);
      }

      final rawHomeOrder = prefs.getStringList(_kHomeOrderKey);
      if (rawHomeOrder != null) {
        _customHomeOrder = rawHomeOrder
            .where((e) => e.trim().isNotEmpty)
            .toList(growable: true);
      }

      final rawFolderMap = prefs.getString(_kFolderOrderKey);
      if (rawFolderMap != null && rawFolderMap.isNotEmpty) {
        final decoded = jsonDecode(rawFolderMap);
        if (decoded is Map) {
          final parsed = <String, List<int>>{};
          decoded.forEach((key, value) {
            if (key is String && value is List) {
              final ids = value
                  .map((e) => e is int ? e : int.tryParse('$e'))
                  .whereType<int>()
                  .toList(growable: false);
              if (ids.isNotEmpty) parsed[key] = ids;
            }
          });
          _customFolderChannelOrder = parsed;
        }
      }
    } catch (_) {
      // Keep clean defaults if local preferences cannot be parsed.
    } finally {
      _loaded = true;
      notifyListeners();
    }
  }

  bool isChannelFavorite(int channelId) =>
      _favoriteChannelIds.contains(channelId);

  bool isFolderFavorite(String folderId) =>
      _favoriteFolderIds.contains(folderId);

  int channelFavoriteRank(int channelId) =>
      _favoriteChannelIds.indexOf(channelId);

  int folderFavoriteRank(String folderId) =>
      _favoriteFolderIds.indexOf(folderId);

  /// Toggles a channel's favorite state. When added, pins it to index 0
  /// so it immediately jumps to the very top of the TV screen and its folder.
  Future<bool> toggleChannelFavorite(int channelId) async {
    await ensureLoaded();
    final added = !_favoriteChannelIds.contains(channelId);
    if (added) {
      _favoriteChannelIds.insert(0, channelId);
    } else {
      _favoriteChannelIds.remove(channelId);
    }
    notifyListeners();
    await _persistFavorites();
    return added;
  }

  /// Toggles a folder's favorite state. When added, pins it to index 0.
  Future<bool> toggleFolderFavorite(String folderId) async {
    await ensureLoaded();
    final added = !_favoriteFolderIds.contains(folderId);
    if (added) {
      _favoriteFolderIds.insert(0, folderId);
    } else {
      _favoriteFolderIds.remove(folderId);
    }
    notifyListeners();
    await _persistFavorites();
    return added;
  }

  Future<void> saveHomeOrder(List<String> entryIds) async {
    await ensureLoaded();
    final seen = <String>{};
    _customHomeOrder = <String>[
      for (final id in entryIds)
        if (id.isNotEmpty && seen.add(id)) id,
    ];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kHomeOrderKey, _customHomeOrder);
  }

  Future<void> saveFolderChannelOrder(
    String folderId,
    List<int> channelIds,
  ) async {
    await ensureLoaded();
    final seen = <int>{};
    final deduped = <int>[
      for (final id in channelIds)
        if (seen.add(id)) id,
    ];
    _customFolderChannelOrder[folderId] = deduped;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kFolderOrderKey,
      jsonEncode(_customFolderChannelOrder),
    );
  }

  Future<void> resetHomeOrder() async {
    await ensureLoaded();
    _customHomeOrder = <String>[];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kHomeOrderKey);
  }

  Future<void> resetFolderOrder(String folderId) async {
    await ensureLoaded();
    _customFolderChannelOrder.remove(folderId);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kFolderOrderKey,
      jsonEncode(_customFolderChannelOrder),
    );
  }

  Future<void> _persistFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setStringList(
        _kFavChannelsKey,
        _favoriteChannelIds.map((e) => '$e').toList(growable: false),
      ),
      prefs.setStringList(_kFavFoldersKey, _favoriteFolderIds),
    ]);
  }
}
