import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Flutter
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
      // AVPlayer retries audio-session activation when playback begins.
    }
  }
}

private final class CinematyTvPlayerContainerView: UIView {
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
    CinematyTvPlayerView(
      frame: frame,
      viewId: viewId,
      args: args as? [String: Any],
      messenger: messenger
    )
  }
}

private final class CinematyTvPlayerView: NSObject, FlutterPlatformView, AVPictureInPictureControllerDelegate {
  private let container: CinematyTvPlayerContainerView
  private let player = AVPlayer()
  private var pipController: AVPictureInPictureController?
  private var channel: FlutterMethodChannel?

  private var currentURL: String = ""
  private var currentFallbackURL: String?
  private var currentHeaders: [String: String] = [:]
  private var didTryFallback = false
  private var currentItemGeneration = 0

  private var fallbackWorkItem: DispatchWorkItem?
  private var itemStatusObservation: NSKeyValueObservation?
  private var timeControlObservation: NSKeyValueObservation?
  private var frameProbeTimer: Timer?
  private var videoOutput: AVPlayerItemVideoOutput?

  init(
    frame: CGRect,
    viewId: Int64,
    args: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    container = CinematyTvPlayerContainerView(frame: frame)
    super.init()

    container.playerLayer.player = player
    player.actionAtItemEnd = .none
    // Start live playback quickly instead of stalling on large initial buffers.
    player.automaticallyWaitsToMinimizeStalling = false

    timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      guard let self else { return }
      DispatchQueue.main.async {
        switch player.timeControlStatus {
        case .waitingToPlayAtSpecifiedRate:
          self.emit("buffering", true)
        case .playing:
          self.emit("buffering", false)
          self.emit("playing", true)
        case .paused:
          self.emit("playing", false)
        @unknown default:
          break
        }
      }
    }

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
        self.open(url, fallbackURL: fallback, headers: headers)
        result(nil)
      case "play":
        self.player.play()
        result(nil)
      case "pause":
        self.player.pause()
        result(nil)
      case "startPiP":
        self.startPictureInPicture()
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

    if let url = args?["url"] as? String {
      let fallback = args?["fallbackUrl"] as? String
      let headers = args?["headers"] as? [String: String] ?? [:]
      open(url, fallbackURL: fallback, headers: headers)
    }
  }

  deinit {
    fallbackWorkItem?.cancel()
    frameProbeTimer?.invalidate()
    itemStatusObservation?.invalidate()
    timeControlObservation?.invalidate()
    channel?.setMethodCallHandler(nil)
    player.pause()
    player.replaceCurrentItem(with: nil)
  }

  func view() -> UIView {
    container
  }

  private func emit(_ method: String, _ value: Any?) {
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod(method, arguments: value)
    }
  }

  private func open(_ urlString: String, fallbackURL: String?, headers: [String: String]) {
    currentURL = urlString
    currentFallbackURL = fallbackURL
    currentHeaders = headers
    didTryFallback = false
    currentItemGeneration += 1

    fallbackWorkItem?.cancel()
    frameProbeTimer?.invalidate()
    itemStatusObservation?.invalidate()

    emit("buffering", true)
    emit("error", nil)

    guard let url = URL(string: urlString) else {
      emit("buffering", false)
      emit("error", "رابط القناة غير صالح")
      return
    }

    let item = makePlayerItem(url: url, headers: headers)
    observe(item, originalURL: urlString, generation: currentItemGeneration)
    player.replaceCurrentItem(with: item)
    player.play()
  }

  private func makePlayerItem(url: URL, headers: [String: String]) -> AVPlayerItem {
    var effectiveHeaders = headers
    if effectiveHeaders["User-Agent"] == nil {
      effectiveHeaders["User-Agent"] = "VLC/3.0.20 LibVLC/3.0.20"
    }
    let asset = AVURLAsset(
      url: url,
      options: ["AVURLAssetHTTPHeaderFieldsKey": effectiveHeaders]
    )
    let item = AVPlayerItem(asset: asset)

    // Attach video output so we can catch audio-only HEVC/TS feeds fast.
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    ])
    item.add(output)
    videoOutput = output

    // Shorter forward buffer = much faster channel zapping.
    item.preferredForwardBufferDuration = 2.0
    item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
    return item
  }

  private func observe(_ item: AVPlayerItem, originalURL: String, generation: Int) {
    itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      guard let self, generation == self.currentItemGeneration else { return }

      if item.status == .failed {
        if !self.tryFallback(reason: item.error?.localizedDescription) {
          self.emit("buffering", false)
          self.emit("error", "تعذر تشغيل هذه القناة حالياً. جرّب جودة أخرى أو إعادة المحاولة.")
        }
        return
      }

      if item.status == .readyToPlay {
        self.emit("buffering", false)
        self.startDecodedFrameProbe(for: item, originalURL: originalURL, generation: generation)
      }
    }

    // Don't leave the user staring at a black screen: switch to fallback after 3.0s if not ready.
    let work = DispatchWorkItem { [weak self, weak item] in
      guard let self, let item,
            generation == self.currentItemGeneration,
            self.currentURL == originalURL else { return }
      if item.status != .readyToPlay {
        if !self.tryFallback(reason: "timeout") {
          self.emit("buffering", false)
          self.emit("error", "انتهت مهلة الاتصال بالبث المباشر.")
        }
      }
    }
    fallbackWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
  }

  private func startDecodedFrameProbe(
    for item: AVPlayerItem,
    originalURL: String,
    generation: Int
  ) {
    frameProbeTimer?.invalidate()

    let tracks = item.asset.tracks(withMediaType: .video)
    let hasVideoTrack = !tracks.isEmpty
    let isHEVC = tracks.contains(where: isHevcTrack)
    let isRawTS = URL(string: originalURL)?.pathExtension.lowercased() == "ts"

    guard isHEVC || isRawTS || !hasVideoTrack else { return }

    var attempts = 0
    let maxAttempts = 10 // ~2.5s after readyToPlay.
    frameProbeTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak item] timer in
      guard let self, let item,
            generation == self.currentItemGeneration,
            self.currentURL == originalURL else {
        timer.invalidate()
        return
      }

      attempts += 1
      if let output = self.videoOutput {
        let time = self.player.currentTime()
        if output.hasNewPixelBuffer(forItemTime: time) {
          timer.invalidate()
          return
        }
      }

      if attempts >= maxAttempts {
        timer.invalidate()
        _ = self.tryFallback(reason: "no_video_frames")
      }
    }
  }

  private func isHevcTrack(_ track: AVAssetTrack) -> Bool {
    for case let description as CMFormatDescription in track.formatDescriptions {
      let subtype = CMFormatDescriptionGetMediaSubType(description)
      if subtype == kCMVideoCodecType_HEVC || subtype == fourCC("hev1") {
        return true
      }
    }
    return false
  }

  private func fourCC(_ value: String) -> FourCharCode {
    var result: FourCharCode = 0
    for scalar in value.unicodeScalars.prefix(4) {
      result = (result << 8) + FourCharCode(scalar.value)
    }
    return result
  }

  private func alternateStreamURL(of urlString: String) -> String? {
    guard var components = URLComponents(string: urlString) else { return nil }
    let path = components.path
    let ext = (path as NSString).pathExtension.lowercased()
    if ext == "ts" {
      components.path = (path as NSString).deletingPathExtension + ".m3u8"
      return components.string
    } else if ext == "m3u8" {
      components.path = (path as NSString).deletingPathExtension + ".ts"
      return components.string
    }
    return nil
  }

  @discardableResult
  private func tryFallback(reason: String?) -> Bool {
    guard !didTryFallback else { return false }
    let nextURL = currentFallbackURL ?? alternateStreamURL(of: currentURL)
    guard let target = nextURL, target != currentURL, let url = URL(string: target) else {
      return false
    }

    didTryFallback = true
    currentURL = target
    currentItemGeneration += 1
    let generation = currentItemGeneration

    fallbackWorkItem?.cancel()
    frameProbeTimer?.invalidate()
    itemStatusObservation?.invalidate()

    emit("buffering", true)
    let item = makePlayerItem(url: url, headers: currentHeaders)
    observe(item, originalURL: target, generation: generation)
    player.replaceCurrentItem(with: item)
    player.play()
    return true
  }

  private func startPictureInPicture() {
    guard let controller = pipController,
          AVPictureInPictureController.isPictureInPictureSupported(),
          !controller.isPictureInPictureActive
    else { return }

    if controller.isPictureInPicturePossible {
      controller.startPictureInPicture()
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak controller] in
        guard let controller,
              controller.isPictureInPicturePossible,
              !controller.isPictureInPictureActive
        else { return }
        controller.startPictureInPicture()
      }
    }
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    emit("pipChanged", true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }
}
