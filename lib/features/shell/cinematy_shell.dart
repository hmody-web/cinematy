import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers.dart';

import '../../widgets/glass_navigation_bar.dart';
import '../discover/discover_screen.dart';
import '../home/home_screen.dart';
import '../library/library_screen.dart';
import '../search/search_screen.dart';
import '../tv/tv_screen.dart';
import '../tv/xtream_tv_service.dart';

class CinematyShell extends ConsumerStatefulWidget {
  const CinematyShell({super.key});

  @override
  ConsumerState<CinematyShell> createState() => _CinematyShellState();
}

class _CinematyShellState extends ConsumerState<CinematyShell> {
  int _index = 0;
  final ValueNotifier<bool> _compactNavigation = ValueNotifier<bool>(false);
  bool _startupTabApplied = false;
  bool _userChangedTab = false;

  // Lazy-mount tabs on first visit so launching the app ONLY boots the active
  // tab instead of firing Home + Discover + Search + TV + Library simultaneously.
  final List<Widget?> _mountedScreens = List<Widget?>.filled(5, null);

  Widget _buildTab(int idx) {
    return switch (idx) {
      0 => const HomeScreen(),
      1 => const DiscoverScreen(),
      2 => const SearchScreen(),
      3 => const TvScreen(),
      4 => const LibraryScreen(),
      _ => const SizedBox.shrink(),
    };
  }

  void _ensureTabMounted(int idx) {
    if (idx < 0 || idx >= _mountedScreens.length) return;
    _mountedScreens[idx] ??= _buildTab(idx);
  }

  Timer? _tvPrewarmTimer;

  @override
  void initState() {
    super.initState();
    _ensureTabMounted(_index);
    // Silently pre-warm TV channels in a background isolate 2.5s after Home
    // settles so startup stays instant AND tapping the TV tab opens in 0ms.
    _tvPrewarmTimer = Timer(const Duration(milliseconds: 2500), () {
      if (!mounted) return;
      unawaited(XtreamTvService.prewarmInBackground());
    });
  }

  @override
  void dispose() {
    _tvPrewarmTimer?.cancel();
    _compactNavigation.dispose();
    super.dispose();
  }

  bool _onUserScroll(UserScrollNotification notification) {
    // Only react to vertical scroll on the active page, and update via
    // ValueNotifier so scrolling NEVER rebuilds the entire Shell/IndexedStack.
    if (notification.metrics.axis != Axis.vertical) return false;
    final shouldCompact = switch (notification.direction) {
      ScrollDirection.reverse => true,
      ScrollDirection.forward => false,
      ScrollDirection.idle => _compactNavigation.value,
    };

    if (shouldCompact != _compactNavigation.value) {
      _compactNavigation.value = shouldCompact;
    }
    return false;
  }

  void _changeTab(int value) {
    if (value == _index) return;
    _userChangedTab = true;
    HapticFeedback.selectionClick();
    _compactNavigation.value = false;
    setState(() {
      _index = value;
      _ensureTabMounted(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    if (!_startupTabApplied && settings.loaded) {
      _startupTabApplied = true;
      if (!_userChangedTab && settings.openTvOnLaunch && _index != 3) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _userChangedTab) return;
          _compactNavigation.value = false;
          setState(() {
            _index = 3;
            _ensureTabMounted(3);
          });
        });
      }
    }

    _ensureTabMounted(_index);

    final content = NotificationListener<UserScrollNotification>(
      onNotification: _onUserScroll,
      child: IndexedStack(
        index: _index,
        children: List<Widget>.generate(
          _mountedScreens.length,
          (i) => _mountedScreens[i] ?? const SizedBox.shrink(),
          growable: false,
        ),
      ),
    );

    if (!kIsWeb) {
      return Scaffold(
        backgroundColor: Colors.transparent,
        extendBody: true,
        body: content,
        bottomNavigationBar: ValueListenableBuilder<bool>(
          valueListenable: _compactNavigation,
          builder: (_, compact, __) => GlassNavigationBar(
            index: _index,
            compact: compact,
            onChanged: _changeTab,
          ),
        ),
      );
    }

    final tvPreview = Scaffold(
      backgroundColor: Colors.transparent,
      body: Row(
        textDirection: TextDirection.rtl,
        children: [
          SizedBox(
            width: 132,
            child: GlassNavigationBar(
              index: _index,
              compact: false,
              onChanged: _changeTab,
            ),
          ),
          Expanded(child: content),
        ],
      ),
    );

    return FocusTraversalGroup(
      policy: ReadingOrderTraversalPolicy(),
      child: tvPreview,
    );
  }
}
