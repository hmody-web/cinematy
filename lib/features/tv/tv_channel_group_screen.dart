import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/navigation/cinematy_page_route.dart';
import '../../core/theme/app_theme.dart';
import '../../widgets/cinematy_top_bar.dart';
import '../../widgets/network_image.dart';
import 'tv_jiggle_widgets.dart';
import 'tv_models.dart';
import 'tv_player_screen.dart';
import 'tv_preferences_store.dart';
import 'tv_smart_organizer.dart';
import 'xtream_tv_service.dart';

/// Displays all channels inside a smart TV folder (e.g., beIN Sports N/G/F,
/// MBC, OSN) with:
/// - Folder favorite (pin folder to top of TV home)
/// - Per-channel favorite (pins channel to #1 inside folder & TV home)
/// - iOS-style long-press jiggle & drag-to-reorder with permanent persistence
class TvChannelGroupScreen extends StatefulWidget {
  const TvChannelGroupScreen({
    super.key,
    this.folder,
    this.channel,
    this.variants = const [],
    required this.allChannels,
    this.categories = const [],
  });

  final TvSmartFolder? folder;
  final TvChannel? channel;
  final List<TvChannel> variants;
  final List<TvChannel> allChannels;
  final List<TvCategory> categories;

  @override
  State<TvChannelGroupScreen> createState() => _TvChannelGroupScreenState();
}

class _TvChannelGroupScreenState extends State<TvChannelGroupScreen> {
  final XtreamTvService _service = XtreamTvService();
  final TvPreferencesStore _prefs = TvPreferencesStore.instance;
  final TextEditingController _searchController = TextEditingController();

  bool _editMode = false;
  String _query = '';

  String get _folderId =>
      widget.folder?.id ?? 'group_${widget.channel?.groupKey ?? 'default'}';

  String get _title =>
      widget.folder?.title ?? widget.channel?.name ?? 'مجموعة قنوات';

  String get _subtitle =>
      widget.folder?.subtitle ??
      '${_rawChannels.length} قناة متوفرة للبث المباشر';

  Color get _accentColor => widget.folder?.accentColor ?? AppColors.redBright;

  IconData get _icon => widget.folder?.icon ?? Icons.folder_special_rounded;

  List<TvChannel> get _rawChannels =>
      widget.folder?.channels ?? widget.variants;

  bool get _isBeinFolder => _folderId.startsWith('bein');

  @override
  void initState() {
    super.initState();
    _prefs.addListener(_onPrefsChanged);
    unawaited(_prefs.ensureLoaded());
  }

  void _onPrefsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _prefs.removeListener(_onPrefsChanged);
    _searchController.dispose();
    super.dispose();
  }

  List<TvChannel> get _orderedChannels {
    final categoryById = <String, String>{
      for (final c in widget.categories) c.id: c.name,
    };
    final sorted = TvSmartOrganizer.sortFolderChannels(
      folderId: _folderId,
      channels: _rawChannels,
      categoryById: categoryById,
      prefs: _prefs,
      isBeinFolder: _isBeinFolder,
    );
    if (_query.isEmpty) return sorted;
    return sorted
        .where((c) => c.name.toLowerCase().contains(_query))
        .toList(growable: false);
  }

  Future<void> _handleReorder(int draggedId, int targetId) async {
    final current = _orderedChannels.map((c) => c.id).toList(growable: true);
    final fromIdx = current.indexOf(draggedId);
    final toIdx = current.indexOf(targetId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    final moved = current.removeAt(fromIdx);
    current.insert(toIdx, moved);
    await _prefs.saveFolderChannelOrder(_folderId, current);
  }

  void _openChannel(TvChannel item, List<TvChannel> orderedList) {
    final key = item.groupKey;
    final variants = widget.allChannels
        .where((c) => c.groupKey == key)
        .toList(growable: false);
    Navigator.of(context).push(
      CinematyPageRoute(
        builder: (_) => TvPlayerScreen(
          channel: item,
          channels: orderedList,
          variants: variants.length > 1 ? variants : const [],
          service: _service,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final channels = _orderedChannels;
    final isFolderFav =
        widget.folder != null && _prefs.isFolderFavorite(_folderId);

    return Scaffold(
      appBar: CinematyTopBar(
        section: _title,
        showQuickActions: false,
        onBack: () => Navigator.of(context).pop(),
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(22),
                  gradient: LinearGradient(
                    begin: Alignment.topRight,
                    end: Alignment.bottomLeft,
                    colors: [
                      _accentColor.withOpacity(.24),
                      AppColors.surface,
                    ],
                  ),
                  border: Border.all(color: _accentColor.withOpacity(.32)),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 60,
                      height: 60,
                      decoration: BoxDecoration(
                        color: _accentColor.withOpacity(.18),
                        borderRadius: BorderRadius.circular(18),
                        border:
                            Border.all(color: _accentColor.withOpacity(.35)),
                      ),
                      child: widget.folder == null &&
                              (widget.channel?.icon.isNotEmpty ?? false)
                          ? Padding(
                              padding: const EdgeInsets.all(7),
                              child: CinematyNetworkImage(
                                url: widget.channel!.icon,
                                fit: BoxFit.contain,
                                memCacheWidth: 200,
                                borderRadius: BorderRadius.circular(12),
                              ),
                            )
                          : Icon(_icon, color: _accentColor, size: 30),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            '$_subtitle • ${_rawChannels.length} قناة',
                            style: TextStyle(
                              color: Colors.white.withOpacity(.64),
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (widget.folder != null)
                      IconButton(
                        tooltip: isFolderFav
                            ? 'إزالة المجلد من المفضلة'
                            : 'تثبيت المجلد بالأعلى',
                        onPressed: () {
                          HapticFeedback.mediumImpact();
                          unawaited(_prefs.toggleFolderFavorite(_folderId));
                        },
                        icon: Icon(
                          isFolderFav
                              ? Icons.star_rounded
                              : Icons.star_outline_rounded,
                          color: isFolderFav
                              ? const Color(0xFFFBBF24)
                              : Colors.white70,
                          size: 26,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (_rawChannels.length >= 8)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 4, 18, 12),
                child: TextField(
                  controller: _searchController,
                  onChanged: (val) =>
                      setState(() => _query = val.trim().toLowerCase()),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'ابحث داخل $_title…',
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon: _query.isNotEmpty
                        ? IconButton(
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                            icon: const Icon(Icons.close_rounded, size: 18),
                          )
                        : null,
                    filled: true,
                    fillColor: AppColors.surface,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 11),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide:
                          BorderSide(color: Colors.white.withOpacity(.06)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide:
                          BorderSide(color: Colors.white.withOpacity(.06)),
                    ),
                  ),
                ),
              ),
            ),
          if (_editMode)
            SliverToBoxAdapter(
              child: TvReorderBanner(
                onDone: () => setState(() => _editMode = false),
                onReset: _prefs.hasCustomFolderOrder(_folderId)
                    ? () => unawaited(_prefs.resetFolderOrder(_folderId))
                    : null,
              ),
            ),
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              kIsWeb ? 30 : 18,
              4,
              kIsWeb ? 30 : 18,
              kIsWeb ? 48 : 130,
            ),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: kIsWeb ? 280 : 210,
                mainAxisExtent: kIsWeb ? 190 : 154,
                crossAxisSpacing: kIsWeb ? 16 : 12,
                mainAxisSpacing: kIsWeb ? 16 : 12,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final item = channels[index];
                  final isFav = _prefs.isChannelFavorite(item.id);
                  return TvDraggableGridTile<int>(
                    key: ValueKey('folder_ch_${item.id}'),
                    itemId: item.id,
                    index: index,
                    editMode: _editMode,
                    onEnterEditMode: () {
                      if (!_editMode) setState(() => _editMode = true);
                    },
                    onReorder: _handleReorder,
                    child: _FolderChannelCard(
                      channel: item,
                      isFavorite: isFav,
                      editMode: _editMode,
                      onTap: _editMode
                          ? null
                          : () => _openChannel(item, channels),
                      onToggleFavorite: () {
                        HapticFeedback.mediumImpact();
                        unawaited(_prefs.toggleChannelFavorite(item.id));
                      },
                    ),
                  );
                },
                childCount: channels.length,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FolderChannelCard extends StatelessWidget {
  const _FolderChannelCard({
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
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                decoration: BoxDecoration(
                  color: Colors.red.withOpacity(.88),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.circle, size: 5.5, color: Colors.white),
                    SizedBox(width: 4),
                    Text(
                      'مباشر',
                      style:
                          TextStyle(fontSize: 8.5, fontWeight: FontWeight.w900),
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
                      color:
                          isFavorite ? const Color(0xFFFBBF24) : Colors.white70,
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
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
                decoration: BoxDecoration(
                  color: AppColors.surfaceHigh.withOpacity(.96),
                  border: Border(
                    top: BorderSide(
                      color: isFavorite
                          ? const Color(0xFFFBBF24).withOpacity(.35)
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
                      fontSize: 11.5, fontWeight: FontWeight.w900),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
