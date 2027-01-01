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
      CinematyPipSessionManager.shared.configureHostChannel(messenger: registrar.messenger())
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
    CinematyAvPlatformHost(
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

/// Lightweight FlutterPlatformView wrapper that borrows the shared
/// `CinematyPipSessionManager` player view while `TvPlayerScreen` is on screen.
/// When `TvPlayerScreen` pops during active PiP, the player view is parked in
/// the app's UIWindow so PiP continues seamlessly while the user browses the app.
private final class CinematyAvPlatformHost: NSObject, FlutterPlatformView {
  private let hostView: UIView
  private let channel: FlutterMethodChannel

  init(
    frame: CGRect,
    viewId: Int64,
    args: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    hostView = UIView(frame: frame)
    hostView.backgroundColor = .black
    hostView.clipsToBounds = true

    channel = FlutterMethodChannel(
      name: "cinematy/tv_native_player/\(viewId)",
      binaryMessenger: messenger
    )
    super.init()

    let reattach = (args?["reattach"] as? Bool) ?? false
    let urlStr = args?["url"] as? String
    let headers = args?["headers"] as? [String: String] ?? [:]

    CinematyPipSessionManager.shared.attach(
      hostView: hostView,
      viewChannel: channel,
      urlString: urlStr,
      headers: headers,
      reattach: reattach
    )

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      CinematyPipSessionManager.shared.handleViewCall(
        call,
        from: self.hostView,
        result: result
      )
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    CinematyPipSessionManager.shared.detach(hostView: hostView)
  }

  func view() -> UIView {
    hostView
  }
}

/// Singleton native AVPlayer + AVPictureInPictureController manager that
/// survives `TvPlayerScreen` pop so the user can browse Cinematy freely while
/// watching in PiP, and restores `TvPlayerScreen` when tapping PiP fullscreen.
private final class CinematyPipSessionManager: NSObject,
  AVPictureInPictureControllerDelegate
{
  static let shared = CinematyPipSessionManager()

  private let playerView = CinematyAvContainerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
  private let player = AVPlayer()
  private var pipController: AVPictureInPictureController?
  private var parkingView: UIView?

  private weak var attachedHostView: UIView?
  private weak var activeViewChannel: FlutterMethodChannel?
  private var globalHostChannel: FlutterMethodChannel?

  private var timeControlObs: NSKeyValueObservation?
  private var pipPossibleObs: NSKeyValueObservation?
  private var itemStatusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var failedToEndObs: NSObjectProtocol?
  private var didEnterBgObs: NSObjectProtocol?
  private var willEnterFgObs: NSObjectProtocol?

  private var isPiPActive = false
  private var isStartingPiP = false
  private var isRestoringFromPiP = false
  private var detachedForBackgroundAudio = false
  private var videoCheckWorkItem: DispatchWorkItem?
  private var pendingRestoreCompletion: ((Bool) -> Void)?
  private var openGeneration = 0

  private override init() {
    super.init()
    playerView.playerLayer.player = player
    player.automaticallyWaitsToMinimizeStalling = true
    player.allowsExternalPlayback = true
    player.preventsDisplaySleepDuringVideoPlayback = true
    if #available(iOS 15.0, *) {
      player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    playerView.onAttachedToWindow = { [weak self] in
      self?.ensurePictureInPictureConfigured()
    }

    setupPlayerObservers()
    setupLifecycleObservers()
    setupRemoteCommands()
  }

  func configureHostChannel(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(
      name: "cinematy/tv_pip_host",
      binaryMessenger: messenger
    )
    globalHostChannel = ch
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "isPipActive":
        result(self.isPiPActive)
      case "stopActivePip":
        self.stopAndClearSession()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func attach(
    hostView: UIView,
    viewChannel: FlutterMethodChannel,
    urlString: String?,
    headers: [String: String],
    reattach: Bool
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.attachedHostView = hostView
      self.activeViewChannel = viewChannel

      self.playerView.removeFromSuperview()
      self.playerView.frame = hostView.bounds
      self.playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      hostView.addSubview(self.playerView)

      if self.playerView.playerLayer.player == nil {
        self.playerView.playerLayer.player = self.player
      }
      self.ensurePictureInPictureConfigured()

      if reattach && self.player.currentItem != nil {
        self.emitView("buffering", self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        self.emitView("playing", self.player.rate > 0)
        self.emitView("error", nil)
        if let completion = self.pendingRestoreCompletion {
          self.pendingRestoreCompletion = nil
          completion(true)
        }
        return
      }

      if let urlStr = urlString, !urlStr.isEmpty {
        self.open(urlString: urlStr, headers: headers)
      }
    }
  }

  func detach(hostView: UIView) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      guard self.attachedHostView === hostView else { return }
      self.attachedHostView = nil
      self.activeViewChannel = nil

      if self.isPiPActive || self.isStartingPiP {
        // Keep AVPlayerLayer inside a live UIWindow while PiP floats over the app.
        self.parkPlayerViewInWindow()
      } else {
        self.stopAndClearSession()
      }
    }
  }

  func handleViewCall(
    _ call: FlutterMethodCall,
    from hostView: UIView,
    result: @escaping FlutterResult
  ) {
    guard attachedHostView === hostView else {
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
      open(urlString: urlStr, headers: headers)
      result(nil)
    case "play":
      activateAudioSession()
      player.play()
      result(nil)
    case "pause":
      player.pause()
      result(nil)
    case "startPiP":
      requestStartPiP()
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

  private func stopAndClearSession() {
    videoCheckWorkItem?.cancel()
    isStartingPiP = false
    isRestoringFromPiP = false
    if let completion = pendingRestoreCompletion {
      pendingRestoreCompletion = nil
      completion(false)
    }
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
    isPiPActive = false
    clearItemObservers()
    player.pause()
    player.replaceCurrentItem(with: nil)
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }

  private func parkPlayerViewInWindow() {
    guard let window = activeKeyWindow() else { return }
    let park: UIView
    if let existing = parkingView, existing.superview === window {
      park = existing
    } else {
      parkingView?.removeFromSuperview()
      let view = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
      view.isUserInteractionEnabled = false
      view.alpha = 0.01
      view.clipsToBounds = true
      window.insertSubview(view, at: 0)
      parkingView = view
      park = view
    }
    playerView.removeFromSuperview()
    playerView.frame = park.bounds
    park.addSubview(playerView)
  }

  private func activeKeyWindow() -> UIWindow? {
    if #available(iOS 13.0, *) {
      let scenes = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
      for scene in scenes where scene.activationState == .foregroundActive {
        if let key = scene.windows.first(where: { $0.isKeyWindow }) {
          return key
        }
        if let first = scene.windows.first {
          return first
        }
      }
      return scenes.first?.windows.first
    }
    return UIApplication.shared.keyWindow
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
      let source = AVPictureInPictureController.ContentSource(playerLayer: playerView.playerLayer)
      controller = AVPictureInPictureController(contentSource: source)
    } else {
      controller = AVPictureInPictureController(playerLayer: playerView.playerLayer)
    }

    guard let pip = controller else { return }
    pip.delegate = self
    if #available(iOS 14.2, *) {
      pip.canStartPictureInPictureAutomaticallyFromInline = true
    }
    if #available(iOS 15.0, *) {
      pip.requiresLinearPlayback = true
    }
    pipPossibleObs = pip.observe(\.isPictureInPicturePossible, options: [.new]) { _, _ in }
    pipController = pip
  }

  private func requestStartPiP() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.activateAudioSession()
      self.ensurePictureInPictureConfigured()
      guard let pip = self.pipController else {
        self.emitView("error", "النافذة العائمة غير مدعومة على هذا الجهاز.")
        return
      }
      if pip.isPictureInPictureActive {
        self.emitGlobal("pipStarted", true)
        return
      }
      self.isStartingPiP = true
      if pip.isPictureInPicturePossible {
        pip.startPictureInPicture()
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          guard let self, let retryPip = self.pipController else { return }
          if retryPip.isPictureInPicturePossible && !retryPip.isPictureInPictureActive {
            retryPip.startPictureInPicture()
          } else {
            self.isStartingPiP = false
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
      if !self.isPiPActive && !self.isStartingPiP && self.player.rate > 0 {
        self.detachedForBackgroundAudio = true
        self.playerView.playerLayer.player = nil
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
        self.playerView.playerLayer.player = self.player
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
        self.emitView("buffering", false)
        self.emitView("playing", true)
        self.emitView("error", nil)
        self.scheduleVideoTrackCheck()
      case .waitingToPlayAtSpecifiedRate:
        self.emitView("buffering", true)
      case .paused:
        self.updateNowPlaying(isPlaying: false)
        self.emitView("buffering", false)
        self.emitView("playing", false)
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

  private func emitView(_ method: String, _ value: Any?) {
    DispatchQueue.main.async { [weak self] in
      self?.activeViewChannel?.invokeMethod(method, arguments: value)
    }
  }

  private func emitGlobal(_ method: String, _ value: Any?) {
    DispatchQueue.main.async { [weak self] in
      self?.globalHostChannel?.invokeMethod(method, arguments: value)
    }
  }

  private func scheduleVideoTrackCheck() {
    videoCheckWorkItem?.cancel()
    let gen = openGeneration
    let work = DispatchWorkItem { [weak self] in
      guard let self, gen == self.openGeneration else { return }
      guard self.player.timeControlStatus == .playing,
            let item = self.player.currentItem else { return }
      if item.presentationSize.width < 2 || item.presentationSize.height < 2 {
        self.player.pause()
        self.emitView("audioOnlyFallback", true)
      }
    }
    videoCheckWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
  }

  private func open(urlString: String, headers: [String: String]) {
    videoCheckWorkItem?.cancel()
    openGeneration += 1
    clearItemObservers()
    emitView("buffering", true)
    emitView("error", nil)

    guard let url = URL(string: urlString) else {
      emitView("buffering", false)
      emitView("error", "رابط القناة غير صالح.")
      return
    }

    activateAudioSession()
    if playerView.playerLayer.player == nil {
      playerView.playerLayer.player = player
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
        self.emitView("error", nil)
        if self.player.rate == 0 {
          self.player.play()
        }
      case .failed:
        self.emitView("buffering", false)
        self.emitView("playing", false)
        let detail = observedItem.error?.localizedDescription ?? "تعذر تشغيل البث على AVPlayer."
        self.emitView("error", "تعذر تشغيل هذه القناة على وضع PiP (\(detail)). جرّب التبديل إلى MPV.")
      case .unknown:
        break
      @unknown default:
        break
      }
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observedItem, _ in
      if observedItem.isPlaybackBufferEmpty {
        self?.emitView("buffering", true)
      }
    }

    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observedItem, _ in
      if observedItem.isPlaybackLikelyToKeepUp {
        self?.emitView("buffering", false)
      }
    }

    failedToEndObs = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.emitView("buffering", false)
      self?.emitView("error", "انقطع البث مؤقتاً. اضغط إعادة المحاولة أو بدّل إلى MPV.")
    }

    player.replaceCurrentItem(with: item)
    player.play()
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = true
    isStartingPiP = false
    detachedForBackgroundAudio = false
    if playerView.playerLayer.player == nil {
      playerView.playerLayer.player = player
    }
    emitView("pipChanged", true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    isPiPActive = true
    isStartingPiP = false
    emitView("pipChanged", true)
    emitGlobal("pipStarted", true)
  }

  func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
    isStartingPiP = false
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    let wasRestoring = isRestoringFromPiP
    isPiPActive = false
    isStartingPiP = false
    isRestoringFromPiP = false
    emitView("pipChanged", false)

    // If user closed the PiP window (X button) while browsing outside TvPlayerScreen,
    // stop playback cleanly and notify Flutter to close the local HLS proxy.
    if !wasRestoring && attachedHostView == nil {
      stopAndClearSession()
      emitGlobal("pipClosed", true)
    }
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    isPiPActive = false
    isStartingPiP = false
    emitView("pipChanged", false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    isRestoringFromPiP = true
    if attachedHostView != nil {
      completionHandler(true)
      return
    }
    pendingRestoreCompletion = completionHandler
    emitGlobal("restorePlayer", true)

    // Safety timeout in case Flutter navigation is unavailable
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
      guard let self, let pending = self.pendingRestoreCompletion else { return }
      self.pendingRestoreCompletion = nil
      pending(true)
    }
  }
}
