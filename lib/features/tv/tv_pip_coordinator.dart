import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/navigation/cinematy_page_route.dart';
import 'tv_local_hls_proxy.dart';
import 'tv_models.dart';
import 'tv_player_screen.dart';
import 'tv_runtime_state.dart';
import 'xtream_tv_service.dart';

/// Snapshot of the currently floating iOS PiP live TV session so tapping the
/// PiP fullscreen button restores [TvPlayerScreen] with full channel rail &
/// quality variants intact.
class TvActivePipSession {
  const TvActivePipSession({
    required this.channel,
    required this.channels,
    required this.variants,
    required this.service,
    required this.localProxyUrl,
  });

  final TvChannel channel;
  final List<TvChannel> channels;
  final List<TvChannel> variants;
  final XtreamTvService service;
  final String localProxyUrl;
}

/// Bridges native iOS `cinematy/tv_pip_host` events with Flutter navigation:
/// - Keeps live PiP state when [TvPlayerScreen] pops so the user can browse
///   Cinematy while watching in PiP.
/// - Restores [TvPlayerScreen] automatically when the user taps PiP fullscreen.
/// - Cleans up [TvLocalHlsProxy] when the user closes the PiP window.
class TvPipCoordinator {
  TvPipCoordinator._();

  static final TvPipCoordinator instance = TvPipCoordinator._();

  static const MethodChannel _hostChannel =
      MethodChannel('cinematy/tv_pip_host');

  GlobalKey<NavigatorState>? _navigatorKey;
  bool _initialized = false;
  bool _isRestoring = false;
  TvActivePipSession? _activeSession;

  TvActivePipSession? get activeSession => _activeSession;
  bool get hasActiveSession => _activeSession != null;

  void init(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey = navigatorKey;
    if (_initialized || kIsWeb || !Platform.isIOS) return;
    _initialized = true;
    _hostChannel.setMethodCallHandler(_handleHostCall);
  }

  void setActiveSession(TvActivePipSession session) {
    _activeSession = session;
  }

  void clearSession() {
    _activeSession = null;
    tvLivePlaybackActive.value = false;
  }

  Future<void> stopActivePipIfAny() async {
    _activeSession = null;
    tvLivePlaybackActive.value = false;
    if (kIsWeb || !Platform.isIOS) return;
    try {
      await _hostChannel.invokeMethod<void>('stopActivePip');
    } catch (_) {}
    TvLocalHlsProxy.instance.stopActiveSession();
  }

  Future<dynamic> _handleHostCall(MethodCall call) async {
    switch (call.method) {
      case 'restorePlayer':
        _restorePlayerScreen();
        break;
      case 'pipClosed':
        _activeSession = null;
        tvLivePlaybackActive.value = false;
        TvLocalHlsProxy.instance.stopActiveSession();
        break;
      case 'pipStarted':
        break;
    }
    return null;
  }

  void _restorePlayerScreen() {
    final session = _activeSession;
    final nav = _navigatorKey?.currentState;
    if (session == null || nav == null || _isRestoring) return;
    _isRestoring = true;
    nav
        .push(
      CinematyPageRoute(
        builder: (_) => TvPlayerScreen(
          channel: session.channel,
          channels: session.channels,
          variants: session.variants,
          service: session.service,
          reattachActivePip: true,
          initialLocalProxyUrl: session.localProxyUrl,
        ),
      ),
    )
        .whenComplete(() {
      _isRestoring = false;
    });
  }
}
