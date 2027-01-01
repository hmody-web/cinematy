import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class TvIosNativeVideoController {
  MethodChannel? _channel;
  bool _playing = true;

  final StreamController<bool> _bufferingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> _playingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> _pipCtrl = StreamController<bool>.broadcast();
  final StreamController<String?> _errorCtrl =
      StreamController<String?>.broadcast();
  final StreamController<void> _audioOnlyFallbackCtrl =
      StreamController<void>.broadcast();

  Stream<bool> get bufferingStream => _bufferingCtrl.stream;
  Stream<bool> get playingStream => _playingCtrl.stream;
  Stream<bool> get pipStream => _pipCtrl.stream;
  Stream<String?> get errorStream => _errorCtrl.stream;
  Stream<void> get audioOnlyFallbackStream => _audioOnlyFallbackCtrl.stream;

  bool get isAttached => _channel != null;
  bool get isPlaying => _playing;

  void attach(int id) {
    final channel = MethodChannel('cinematy/tv_native_player/$id');
    _channel = channel;
    channel.setMethodCallHandler(_handleNativeEvent);
  }

  Future<dynamic> _handleNativeEvent(MethodCall call) async {
    switch (call.method) {
      case 'buffering':
        final value = call.arguments == true;
        if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(value);
        break;
      case 'playing':
        final value = call.arguments == true;
        _playing = value;
        if (!_playingCtrl.isClosed) _playingCtrl.add(value);
        break;
      case 'pipChanged':
        final value = call.arguments == true;
        if (!_pipCtrl.isClosed) _pipCtrl.add(value);
        break;
      case 'error':
        final msg = call.arguments?.toString();
        if (!_errorCtrl.isClosed) _errorCtrl.add(msg);
        break;
      case 'audioOnlyFallback':
        if (!_audioOnlyFallbackCtrl.isClosed) _audioOnlyFallbackCtrl.add(null);
        break;
    }
    return null;
  }

  Future<void> open(
    String url, {
    String? fallbackUrl,
    Map<String, String>? headers,
  }) async {
    if (!_errorCtrl.isClosed) _errorCtrl.add(null);
    await _channel?.invokeMethod<void>('open', {
      'url': url,
      if (fallbackUrl != null && fallbackUrl.isNotEmpty)
        'fallbackUrl': fallbackUrl,
      if (headers != null && headers.isNotEmpty) 'headers': headers,
    });
    _playing = true;
  }

  Future<void> play() async {
    await _channel?.invokeMethod<void>('play');
    _playing = true;
  }

  Future<void> pause() async {
    await _channel?.invokeMethod<void>('pause');
    _playing = false;
  }

  Future<void> startPip() async {
    await _channel?.invokeMethod<void>('startPiP');
  }

  Future<void> stopPip() async {
    await _channel?.invokeMethod<void>('stopPiP');
  }

  void dispose() {
    _channel?.setMethodCallHandler(null);
    _bufferingCtrl.close();
    _playingCtrl.close();
    _pipCtrl.close();
    _errorCtrl.close();
    _audioOnlyFallbackCtrl.close();
  }
}

class TvIosNativeVideo extends StatelessWidget {
  const TvIosNativeVideo({
    super.key,
    required this.url,
    this.fallbackUrl,
    this.headers,
    this.reattach = false,
    required this.controller,
  });

  final String url;
  final String? fallbackUrl;
  final Map<String, String>? headers;
  final bool reattach;
  final TvIosNativeVideoController controller;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || !Platform.isIOS) return const SizedBox.shrink();
    return UiKitView(
      viewType: 'cinematy/tv_native_player',
      creationParams: <String, dynamic>{
        'url': url,
        'reattach': reattach,
        if (fallbackUrl != null && fallbackUrl!.isNotEmpty)
          'fallbackUrl': fallbackUrl,
        if (headers != null && headers!.isNotEmpty) 'headers': headers,
      },
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: controller.attach,
    );
  }
}
