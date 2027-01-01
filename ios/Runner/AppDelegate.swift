import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Flutter
import UIKit

#if canImport(VLCKit)
import VLCKit
#endif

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
    #if canImport(VLCKit)
    return CinematyVlcPlayerView(
      frame: frame,
      viewId: viewId,
      args: args as? [String: Any],
      messenger: messenger
    )
    #else
    return CinematyAvFallbackPlayerView(
      frame: frame,
      viewId: viewId,
      args: args as? [String: Any],
      messenger: messenger
    )
    #endif
  }
}

#if canImport(VLCKit)
/// Dedicated background queue to stop/release old VLCMediaPlayer instances
/// without blocking the main thread during fast channel zapping.
private enum CinematyVlcTeardown {
  static let queue = DispatchQueue(label: "cinematy.vlc.teardown", qos: .utility)

  static func stopAndRelease(_ player: VLCMediaPlayer?) {
    guard let player else { return }
    player.delegate = nil
    player.drawable = nil
    queue.async {
      player.stop()
      player.media = nil
    }
  }
}

/// Bridges VLCKit 4's VLCDrawable + VLCPictureInPictureDrawable +
/// VLCPictureInPictureMediaControlling protocols so raw MPEG-TS (.ts) and HLS
/// live IPTV streams render natively via VLCSampleBufferDisplay and enter iOS
/// Picture-in-Picture automatically when the user leaves the app.
private final class CinematyVlcPipBridge: NSObject,
  VLCDrawable,
  VLCPictureInPictureDrawable,
  VLCPictureInPictureMediaControlling,
  VLCMediaPlayerDelegate
{
  weak var hostView: UIView?
  weak var mediaPlayer: VLCMediaPlayer?
  private weak var pipController: VLCPictureInPictureWindowControlling?

  private var isPiPStarted = false
  private var autoInlinePipConfigured = false
  private var resignObserver: NSObjectProtocol?
  private var activeObserver: NSObjectProtocol?
  private var timeObserver: NSObjectProtocol?

  var onStateChanged: ((VLCMediaPlayerState) -> Void)?
  var onTimeAdvanced: (() -> Void)?
  var onPipChanged: ((Bool) -> Void)?

  override init() {
    super.init()

    // Fallback only if iOS native automatic inline PiP could not be configured.
    // When `canStartPictureInPictureAutomaticallyFromInline` is true, iOS starts
    // PiP automatically without a conflicting manual startPictureInPicture() call.
    resignObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      if !self.autoInlinePipConfigured, self.isMediaPlaying(), !self.isPiPStarted {
        self.startPictureInPicture()
      }
    }

    activeObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      if self.isPiPStarted {
        self.pipController?.invalidatePlaybackState()
      }
    }
  }

  deinit {
    if let obs = resignObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    if let obs = activeObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    if let obs = timeObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }

  func attach(mediaPlayer: VLCMediaPlayer, to hostView: UIView) {
    if let obs = timeObserver {
      NotificationCenter.default.removeObserver(obs)
      timeObserver = nil
    }
    self.hostView = hostView
    self.mediaPlayer = mediaPlayer
    self.autoInlinePipConfigured = false
    mediaPlayer.delegate = self
    mediaPlayer.drawable = self

    timeObserver = NotificationCenter.default.addObserver(
      forName: Notification.Name("VLCMediaPlayerTimeChangedNotification"),
      object: mediaPlayer,
      queue: .main
    ) { [weak self] _ in
      self?.onTimeAdvanced?()
    }
  }

  func detach() {
    if let obs = timeObserver {
      NotificationCenter.default.removeObserver(obs)
      timeObserver = nil
    }
    if isPiPStarted {
      pipController?.stopPictureInPicture()
      isPiPStarted = false
    }
    mediaPlayer?.delegate = nil
    mediaPlayer?.drawable = nil
    mediaPlayer = nil
    pipController = nil
    autoInlinePipConfigured = false
  }

  func startPictureInPicture() {
    DispatchQueue.main.async { [weak self] in
      guard let self, let controller = self.pipController, !self.isPiPStarted else { return }
      controller.invalidatePlaybackState()
      controller.startPictureInPicture()
    }
  }

  func stopPictureInPicture() {
    DispatchQueue.main.async { [weak self] in
      guard let self, let controller = self.pipController, self.isPiPStarted else { return }
      controller.stopPictureInPicture()
    }
  }

  // MARK: - VLCDrawable

  /// MUST attach synchronously on the main thread so VLCSampleBufferDisplay
  /// and VLCPictureInPictureController.prepare: immediately see the displayView
  /// inside an active UIWindow hierarchy.
  func addSubview(_ view: UIView) {
    let performAttach = { [weak self] in
      guard let host = self?.hostView else { return }
      for existing in host.subviews where existing !== view {
        existing.removeFromSuperview()
      }
      view.frame = host.bounds
      view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      host.addSubview(view)
      host.layoutIfNeeded()
    }
    if Thread.isMainThread {
      performAttach()
    } else {
      DispatchQueue.main.sync(execute: performAttach)
    }
  }

  func bounds() -> CGRect {
    if Thread.isMainThread {
      let rect = hostView?.bounds ?? .zero
      return (rect.width > 1 && rect.height > 1) ? rect : UIScreen.main.bounds
    }
    var result: CGRect = .zero
    DispatchQueue.main.sync {
      let rect = self.hostView?.bounds ?? .zero
      result = (rect.width > 1 && rect.height > 1) ? rect : UIScreen.main.bounds
    }
    return result
  }

  // MARK: - VLCPictureInPictureDrawable

  func mediaController() -> VLCPictureInPictureMediaControlling? {
    self
  }

  func pictureInPictureReady() -> ((VLCPictureInPictureWindowControlling?) -> Void)? {
    return { [weak self] controller in
      let configure = {
        guard let self else { return }
        self.pipController = controller

        if let obj = controller as? NSObject,
           obj.responds(to: NSSelectorFromString("avPipController")),
           let avPip = obj.value(forKey: "avPipController") as? AVPictureInPictureController {
          if #available(iOS 14.2, *) {
            avPip.canStartPictureInPictureAutomaticallyFromInline = true
            self.autoInlinePipConfigured = true
          }
          if #available(iOS 15.0, *) {
            avPip.requiresLinearPlayback = true
          }
        }

        controller?.stateChangeEventHandler = { [weak self] started in
          DispatchQueue.main.async {
            guard let self else { return }
            self.isPiPStarted = started
            self.onPipChanged?(started)
          }
        }
        controller?.invalidatePlaybackState()
      }
      if Thread.isMainThread {
        configure()
      } else {
        DispatchQueue.main.async(execute: configure)
      }
    }
  }

  // MARK: - VLCPictureInPictureMediaControlling

  func play() {
    DispatchQueue.main.async { [weak self] in
      self?.mediaPlayer?.play()
      self?.pipController?.invalidatePlaybackState()
    }
  }

  func pause() {
    DispatchQueue.main.async { [weak self] in
      self?.mediaPlayer?.pause()
      self?.pipController?.invalidatePlaybackState()
    }
  }

  func seek(by offset: Int64, completion: @escaping () -> Void) {
    completion()
  }

  func mediaLength() -> Int64 {
    Int64(mediaPlayer?.media?.length.intValue ?? 0)
  }

  func mediaTime() -> Int64 {
    Int64(mediaPlayer?.time.intValue ?? 0)
  }

  func isMediaSeekable() -> Bool {
    false
  }

  func isMediaPlaying() -> Bool {
    mediaPlayer?.isPlaying ?? false
  }

  // MARK: - VLCMediaPlayerDelegate

  func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.pipController?.invalidatePlaybackState()
      self.onStateChanged?(newState)
    }
  }

  func mediaPlayerLengthChanged(_ newLength: Int64) {
    DispatchQueue.main.async { [weak self] in
      self?.pipController?.invalidatePlaybackState()
    }
  }
}

private final class CinematyVlcContainerView: UIView {
  var onReadyForPlayback: (() -> Void)?
  private var didNotifyReady = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  var isReadyInWindow: Bool {
    window != nil && bounds.width > 1 && bounds.height > 1
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    notifyIfReady()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    for subview in subviews {
      subview.frame = bounds
    }
    notifyIfReady()
  }

  private func notifyIfReady() {
    guard !didNotifyReady, isReadyInWindow else { return }
    didNotifyReady = true
    onReadyForPlayback?()
  }
}

private final class CinematyVlcPlayerView: NSObject, FlutterPlatformView {
  private let container: CinematyVlcContainerView
  private let bridge = CinematyVlcPipBridge()
  private var player: VLCMediaPlayer?
  private var channel: FlutterMethodChannel?

  private var candidateURLs: [String] = []
  private var candidateIndex = 0
  private var currentHeaders: [String: String] = [:]
  private var openGeneration = 0
  private var stallWorkItem: DispatchWorkItem?
  private var readyFallbackWorkItem: DispatchWorkItem?
  private var hasActivePlayback = false
  private var pendingStart = false

  init(
    frame: CGRect,
    viewId: Int64,
    args: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    container = CinematyVlcContainerView(frame: frame)
    super.init()

    container.onReadyForPlayback = { [weak self] in
      guard let self, self.pendingStart else { return }
      self.pendingStart = false
      self.readyFallbackWorkItem?.cancel()
      self.startCurrentCandidate()
    }

    bridge.onPipChanged = { [weak self] active in
      self?.emit("pipChanged", active)
    }

    bridge.onTimeAdvanced = { [weak self] in
      guard let self else { return }
      if !self.hasActivePlayback {
        self.hasActivePlayback = true
        self.stallWorkItem?.cancel()
        self.emit("buffering", false)
        self.emit("playing", true)
        self.emit("error", nil)
      }
    }

    bridge.onStateChanged = { [weak self] state in
      guard let self else { return }
      switch state {
      case .opening:
        if !self.hasActivePlayback {
          self.emit("buffering", true)
        }
      case .buffering:
        // During live MPEG-TS playback VLCKit 4 fires .buffering frequently;
        // once playback is running, do not show a blocking spinner or stall.
        if !self.hasActivePlayback {
          if self.player?.isPlaying == true && (self.player?.time.intValue ?? 0) > 0 {
            self.hasActivePlayback = true
            self.stallWorkItem?.cancel()
            self.emit("buffering", false)
            self.emit("playing", true)
            self.emit("error", nil)
          } else {
            self.emit("buffering", true)
          }
        }
      case .playing:
        self.stallWorkItem?.cancel()
        self.hasActivePlayback = true
        self.emit("buffering", false)
        self.emit("playing", true)
        self.emit("error", nil)
      case .paused:
        self.emit("playing", false)
      case .error:
        self.hasActivePlayback = false
        self.tryNextCandidateOrEmitError()
      case .stopped, .stopping:
        self.hasActivePlayback = false
      @unknown default:
        break
      }
    }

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
          let url = body["url"] as? String
        else {
          result(FlutterError(code: "bad_url", message: "Missing URL", details: nil))
          return
        }
        let fallback = body["fallbackUrl"] as? String
        let headers = body["headers"] as? [String: String] ?? [:]
        self.open(url: url, fallbackURL: fallback, headers: headers)
        result(nil)
      case "play":
        self.player?.play()
        result(nil)
      case "pause":
        self.player?.pause()
        result(nil)
      case "startPiP":
        self.bridge.startPictureInPicture()
        result(nil)
      case "stopPiP":
        self.bridge.stopPictureInPicture()
        result(nil)
      case "isPiPSupported":
        result(AVPictureInPictureController.isPictureInPictureSupported())
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    if let url = args?["url"] as? String {
      let fallback = args?["fallbackUrl"] as? String
      let headers = args?["headers"] as? [String: String] ?? [:]
      open(url: url, fallbackURL: fallback, headers: headers)
    }
  }

  deinit {
    stallWorkItem?.cancel()
    readyFallbackWorkItem?.cancel()
    channel?.setMethodCallHandler(nil)
    bridge.detach()
    CinematyVlcTeardown.stopAndRelease(player)
    player = nil
  }

  func view() -> UIView {
    container
  }

  private func emit(_ method: String, _ value: Any?) {
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod(method, arguments: value)
    }
  }

  private func buildCandidates(primary: String, fallback: String?) -> [String] {
    var list: [String] = []
    func appendUnique(_ raw: String?) {
      guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
      if !list.contains(raw) {
        list.append(raw)
      }
    }
    appendUnique(primary)
    appendUnique(fallback)

    if var comps = URLComponents(string: primary) {
      let path = comps.path
      let ext = (path as NSString).pathExtension.lowercased()
      if ext == "ts" {
        comps.path = (path as NSString).deletingPathExtension + ".m3u8"
        appendUnique(comps.string)
      } else if ext == "m3u8" {
        comps.path = (path as NSString).deletingPathExtension + ".ts"
        appendUnique(comps.string)
      }
    }
    return list
  }

  private func open(url: String, fallbackURL: String?, headers: [String: String]) {
    candidateURLs = buildCandidates(primary: url, fallback: fallbackURL)
    candidateIndex = 0
    currentHeaders = headers
    hasActivePlayback = false
    readyFallbackWorkItem?.cancel()

    // Wait until Flutter attaches container to a UIWindow with real bounds so
    // VLCSampleBufferDisplay and AVPictureInPictureController bind cleanly.
    if container.isReadyInWindow {
      pendingStart = false
      startCurrentCandidate()
    } else {
      pendingStart = true
      emit("buffering", true)
      let fallbackWork = DispatchWorkItem { [weak self] in
        guard let self, self.pendingStart else { return }
        self.pendingStart = false
        self.startCurrentCandidate()
      }
      readyFallbackWorkItem = fallbackWork
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: fallbackWork)
    }
  }

  private func startCurrentCandidate() {
    stallWorkItem?.cancel()
    openGeneration += 1
    let gen = openGeneration
    hasActivePlayback = false

    emit("buffering", true)
    emit("error", nil)

    guard candidateIndex < candidateURLs.count,
          let mediaURL = URL(string: candidateURLs[candidateIndex]) else {
      emit("buffering", false)
      emit("error", "تعذر تشغيل هذه القناة حالياً. جرّب جودة أخرى أو إعادة المحاولة.")
      return
    }

    // Activate playback audio session BEFORE creating VLCMediaPlayer & PiP.
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
    } catch {}

    // Create a fresh VLCMediaPlayer per channel to avoid VLCKit 4 black-screen
    // vout reuse issues on live MPEG-TS zapping.
    let oldPlayer = player
    bridge.detach()
    CinematyVlcTeardown.stopAndRelease(oldPlayer)

    let userAgent = currentHeaders["User-Agent"] ?? "VLC/3.0.20 LibVLC/3.0.20"
    let newPlayer = VLCMediaPlayer(options: [
      "--http-user-agent=\(userAgent)",
      "--network-caching=1500",
      "--live-caching=1500",
      "--http-reconnect",
      "--clock-jitter=0",
      "--clock-synchro=0",
    ])
    player = newPlayer
    bridge.attach(mediaPlayer: newPlayer, to: container)

    let media = VLCMedia(url: mediaURL)
    media.addOption(":network-caching=1500")
    media.addOption(":live-caching=1500")
    media.addOption(":http-reconnect")
    media.addOption(":http-user-agent=\(userAgent)")
    newPlayer.media = media
    newPlayer.play()

    let work = DispatchWorkItem { [weak self] in
      guard let self, gen == self.openGeneration else { return }
      let actuallyPlaying =
        self.hasActivePlayback ||
        (self.player?.isPlaying == true) ||
        ((self.player?.time.intValue ?? 0) > 0)
      if actuallyPlaying {
        self.hasActivePlayback = true
        self.emit("buffering", false)
        self.emit("playing", true)
        return
      }
      self.tryNextCandidateOrEmitError()
    }
    stallWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 12.0, execute: work)
  }

  private func tryNextCandidateOrEmitError() {
    stallWorkItem?.cancel()
    if candidateIndex + 1 < candidateURLs.count {
      candidateIndex += 1
      startCurrentCandidate()
      return
    }
    emit("buffering", false)
    emit("error", "تعذر تشغيل هذه القناة حالياً. جرّب جودة أخرى أو إعادة المحاولة.")
  }
}
#endif

// MARK: - Fallback AVPlayer (used only if VLCKit is unavailable)

private final class CinematyAvFallbackContainerView: UIView {
  let playerLayer = AVPlayerLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    playerLayer.videoGravity = .resizeAspect
    layer.addSublayer(playerLayer)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.frame = bounds
    CATransaction.commit()
  }
}

private final class CinematyAvFallbackPlayerView: NSObject, FlutterPlatformView, AVPictureInPictureControllerDelegate {
  private let container: CinematyAvFallbackContainerView
  private let player = AVPlayer()
  private var pipController: AVPictureInPictureController?
  private var channel: FlutterMethodChannel?

  init(
    frame: CGRect,
    viewId: Int64,
    args: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    container = CinematyAvFallbackContainerView(frame: frame)
    super.init()
    container.playerLayer.player = player
    player.automaticallyWaitsToMinimizeStalling = false

    if AVPictureInPictureController.isPictureInPictureSupported(),
       let controller = AVPictureInPictureController(playerLayer: container.playerLayer) {
      controller.delegate = self
      if #available(iOS 14.2, *) {
        controller.canStartPictureInPictureAutomaticallyFromInline = true
      }
      pipController = controller
    }

    let methodChannel = FlutterMethodChannel(
      name: "cinematy/tv_native_player/\(viewId)",
      binaryMessenger: messenger
    )
    channel = methodChannel
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "open":
        if let body = call.arguments as? [String: Any],
           let urlStr = body["url"] as? String,
           let url = URL(string: urlStr) {
          let headers = body["headers"] as? [String: String] ?? [:]
          let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
          self.player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
          self.player.play()
        }
        result(nil)
      case "play":
        self.player.play()
        result(nil)
      case "pause":
        self.player.pause()
        result(nil)
      case "startPiP":
        self.pipController?.startPictureInPicture()
        result(nil)
      case "stopPiP":
        self.pipController?.stopPictureInPicture()
        result(nil)
      case "isPiPSupported":
        result(AVPictureInPictureController.isPictureInPictureSupported())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func view() -> UIView { container }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    channel?.invokeMethod("pipChanged", arguments: true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    channel?.invokeMethod("pipChanged", arguments: false)
  }
}
