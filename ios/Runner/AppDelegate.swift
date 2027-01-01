import AVFoundation
import AVKit
import Flutter
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    configurePlaybackAudioSession()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "CinematyTvNativePlayer") {
      registrar.register(
        CinematyTvPlayerFactory(messenger: registrar.messenger()),
        withId: "cinematy/tv_native_player"
      )
    }
  }

  private func configurePlaybackAudioSession() {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
    } catch {
      // Audio session will be re-activated when playback begins.
    }
  }
}

private final class CinematyTvPlayerFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    CinematyAvPlayerView(
      frame: frame,
      viewId: viewId,
      args: args as? [String: Any],
      messenger: messenger
    )
  }
}

/// Uses AVPlayerLayer directly as the view's backing CALayer (Apple's
/// recommended setup for reliable AVPictureInPictureController eligibility).
private final class CinematyAvContainerView: UIView {
  override class var layerClass: AnyClass {
    AVPlayerLayer.self
  }

  var playerLayer: AVPlayerLayer {
    layer as! AVPlayerLayer
  }

  var onAttachedToWindow: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true
    playerLayer.videoGravity = .resizeAspect
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil {
      onAttachedToWindow?()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if window != nil && bounds.width > 1 && bounds.height > 1 {
      onAttachedToWindow?()
    }
  }
}

/// Native iOS AVPlayer + AVPictureInPictureController + MPNowPlayingInfoCenter
/// backed by Cinematy's local loopback HLS proxy (127.0.0.1).
private final class CinematyAvPlayerView: NSObject,
  FlutterPlatformView,
  AVPictureInPictureControllerDelegate
{
  private let container: CinematyAvContainerView
  private let player = AVPlayer()
  private var pipController: AVPictureInPictureController?
  private var channel: FlutterMethodChannel?

  private var timeControlObs: NSKeyValueObservation?
  private var pipPossibleObs: NSKeyValueObservation?
  private var itemStatusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var failedToEndObs: NSObjectProtocol?
  private var didEnterBgObs: NSObjectProtocol?
  private var willEnterFgObs: NSObjectProtocol?

  private var isPiPActive = false
  private var detachedForBackgroundAudio = false
  private var videoCheckWorkItem: DispatchWorkItem?
  private var openGeneration = 0

  init(
    frame: CGRect,
    viewId: Int64,
    args: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    container = CinematyAvContainerView(frame: frame)
    super.init()

    activateAudioSession()

    container.playerLayer.player = player
    player.automaticallyWaitsToMinimizeStalling = true
    player.allowsExternalPlayback = true
    player.preventsDisplaySleepDuringVideoPlayback = true
    if #available(iOS 15.0, *) {
      player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    container.onAttachedToWindow = { [weak self] in
      self?.ensurePictureInPictureConfigured()
    }

    setupPlayerObservers()
    setupLifecycleObservers()
    setupRemoteCommands()

    let methodChannel = FlutterMethodChannel(
      name: "cinematy/tv_native_player/\(viewId)",
      binaryMessenger: messenger
    )
    channel = methodChannel
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "open":
        guard
          let body = call.arguments as? [String: Any],
          let urlStr = body["url"] as? String
        else {
          result(FlutterError(code: "bad_url", message: "Missing URL", details: nil))
          return
        }
        let headers = body["headers"] as? [String: String] ?? [:]
        self.open(urlString: urlStr, headers: headers)
        result(nil)
      case "play":
        self.activateAudioSession()
        self.player.play()
        result(nil)
      case "pause":
        self.player.pause()
        result(nil)
      case "startPiP":
        self.requestStartPiP()
        result(nil)
      case "stopPiP":
        DispatchQueue.main.async { [weak self] in
          guard let self, let pip = self.pipController else { return }
          if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
          }
        }
        result(nil)
      case "isPiPSupported":
        result(AVPictureInPictureController.isPictureInPictureSupported())
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    if let urlStr = args?["url"] as? String, !urlStr.isEmpty {
      let headers = args?["headers"] as? [String: String] ?? [:]
      open(urlString: urlStr, headers: headers)
    }
  }

  deinit {
    videoCheckWorkItem?.cancel()
    clearItemObservers()
    timeControlObs?.invalidate()
    pipPossibleObs?.invalidate()
    if let obs = didEnterBgObs { NotificationCenter.default.removeObserver(obs) }
    if let obs = willEnterFgObs { NotificationCenter.default.removeObserver(obs) }
    clearRemoteCommands()
    channel?.setMethodCallHandler(nil)
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
    pipController?.delegate = nil
    pipController = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
  }

  func view() -> UIView {
    container
  }

  private func activateAudioSession() {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
    } catch {}
  }

  private func ensurePictureInPictureConfigured() {
    guard pipController == nil,
          AVPictureInPictureController.isPictureInPictureSupported()
    else { return }

    activateAudioSession()

    let controller: AVPictureInPictureController?
    if #available(iOS 15.0, *) {
      let source = AVPictureInPictureController.ContentSource(playerLayer: container.playerLayer)
      controller = AVPictureInPictureController(contentSource: source)
    } else {
      controller = AVPictureInPictureController(playerLayer: container.playerLayer)
    }

    guard let pip = controller else { return }
    pip.delegate = self
    if #available(iOS 14.2, *) {
      pip.canStartPictureInPictureAutomaticallyFromInline = true
    }
    if #available(iOS 15.0, *) {
      pip.requiresLinearPlayback = true
    }
    pipPossibleObs = pip.observe(\.isPictureInPicturePossible, options: [.new]) { _, _ in
      // Keeping an active KVO observer on isPictureInPicturePossible ensures
      // AVKit maintains readiness for automatic inline PiP transitions.
    }
    pipController = pip
  }

  private func requestStartPiP() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.activateAudioSession()
      self.ensurePictureInPictureConfigured()
      guard let pip = self.pipController else {
        self.emit("error", "النافذة العائمة غير مدعومة على هذا الجهاز.")
        return
      }
      if pip.isPictureInPictureActive {
        return
      }
      if pip.isPictureInPicturePossible {
        pip.startPictureInPicture()
      } else {
        // Retry briefly once video frames finish decoding into AVPlayerLayer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          guard let self, let retryPip = self.pipController else { return }
          if retryPip.isPictureInPicturePossible && !retryPip.isPictureInPictureActive {
            retryPip.startPictureInPicture()
          }
        }
      }
    }
  }

  private func setupLifecycleObservers() {
    didEnterBgObs = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.activateAudioSession()
      // If PiP is NOT active (e.g. screen locked), detach AVPlayerLayer so iOS
      // keeps live audio playing smoothly in the background instead of pausing.
      if !self.isPiPActive && self.player.rate > 0 {
        self.detachedForBackgroundAudio = true
        self.container.playerLayer.player = nil
      }
    }

    willEnterFgObs = NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      if self.detachedForBackgroundAudio {
        self.detachedForBackgroundAudio = false
        self.container.playerLayer.player = self.player
      }
    }
  }

  private func setupRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = true
    center.pauseCommand.isEnabled = true
    center.playCommand.addTarget { [weak self] _ in
      self?.activateAudioSession()
      self?.player.play()
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      self?.player.pause()
      return .success
    }
  }

  private func clearRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.removeTarget(nil)
    center.pauseCommand.removeTarget(nil)
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }

  private func updateNowPlaying(isPlaying: Bool) {
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [
      MPMediaItemPropertyTitle: "Cinematy Live TV",
      MPNowPlayingInfoPropertyIsLiveStream: true,
      MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
    ]
  }

  private func setupPlayerObservers() {
    timeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      guard let self else { return }
      switch player.timeControlStatus {
      case .playing:
        self.ensurePictureInPictureConfigured()
        self.updateNowPlaying(isPlaying: true)
        self.emit("buffering", false)
        self.emit("playing", true)
        self.emit("error", nil)
        self.scheduleVideoTrackCheck()
      case .waitingToPlayAtSpecifiedRate:
        self.emit("buffering", true)
      case .paused:
        self.updateNowPlaying(isPlaying: false)
        self.emit("buffering", false)
        self.emit("playing", false)
      @unknown default:
        break
      }
    }
  }

  private func clearItemObservers() {
    itemStatusObs?.invalidate()
    itemStatusObs = nil
    bufferEmptyObs?.invalidate()
    bufferEmptyObs = nil
    keepUpObs?.invalidate()
    keepUpObs = nil
    if let obs = failedToEndObs {
      NotificationCenter.default.removeObserver(obs)
      failedToEndObs = nil
    }
  }

  private func emit(_ method: String, _ value: Any?) {
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod(method, arguments: value)
    }
  }

  private func scheduleVideoTrackCheck() {
    videoCheckWorkItem?.cancel()
    let gen = openGeneration
    let work = DispatchWorkItem { [weak self] in
      guard let self, gen == self.openGeneration else { return }
      guard self.player.timeControlStatus == .playing,
            let item = self.player.currentItem else { return }
      // If AVPlayer is playing audio but presentationSize stays 0x0 after 3.5s,
      // the channel's video codec is unsupported by AVPlayer -> fallback to MPV.
      if item.presentationSize.width < 2 || item.presentationSize.height < 2 {
        self.player.pause()
        self.emit("audioOnlyFallback", true)
      }
    }
    videoCheckWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
  }

  private func open(urlString: String, headers: [String: String]) {
    videoCheckWorkItem?.cancel()
    openGeneration += 1
    clearItemObservers()
    emit("buffering", true)
    emit("error", nil)

    guard let url = URL(string: urlString) else {
      emit("buffering", false)
      emit("error", "رابط القناة غير صالح.")
      return
    }

    activateAudioSession()
    if container.playerLayer.player == nil {
      container.playerLayer.player = player
    }
    ensurePictureInPictureConfigured()

    let assetOptions: [String: Any] = headers.isEmpty
      ? [:]
      : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: assetOptions)
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 3.0

    itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
      guard let self else { return }
      switch observedItem.status {
      case .readyToPlay:
        self.ensurePictureInPictureConfigured()
        self.emit("error", nil)
        if self.player.rate == 0 {
          self.player.play()
        }
      case .failed:
        self.emit("buffering", false)
        self.emit("playing", false)
        let detail = observedItem.error?.localizedDescription ?? "تعذر تشغيل البث على AVPlayer."
        self.emit("error", "تعذر تشغيل هذه القناة على وضع PiP (\(detail)). جرّب التبديل إلى MPV.")
      case .unknown:
        break
      @unknown default:
        break
      }
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observedItem, _ in
      if observedItem.isPlaybackBufferEmpty {
        self?.emit("buffering", true)
      }
    }

    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observedItem, _ in
      if observedItem.isPlaybackLikelyToKeepUp {
        self?.emit("buffering", false)
      }
    }

    failedToEndObs = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.emit("buffering", false)
      self?.emit("error", "انقطع البث مؤقتاً. اضغط إعادة المحاولة أو بدّل إلى MPV.")
    }

    player.replaceCurrentItem(with: item)
    player.play()
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = true
    detachedForBackgroundAudio = false
    if container.playerLayer.player == nil {
      container.playerLayer.player = player
    }
    emit("pipChanged", true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = true
    emit("pipChanged", true)
  }

  func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = false
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = false
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    isPiPActive = false
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }
}
