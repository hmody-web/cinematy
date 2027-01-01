import AVFoundation
import AVKit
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

private final class CinematyAvContainerView: UIView {
  let playerLayer = AVPlayerLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true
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

/// Native iOS AVPlayer + AVPictureInPictureController backed by Cinematy's
/// local loopback HLS proxy (127.0.0.1). Provides hardware-accelerated playback
/// and true automatic iOS Picture-in-Picture when leaving the app.
private final class CinematyAvPlayerView: NSObject,
  FlutterPlatformView,
  AVPictureInPictureControllerDelegate
{
  private let container: CinematyAvContainerView
  private let player = AVPlayer()
  private var pipController: AVPictureInPictureController?
  private var channel: FlutterMethodChannel?

  private var timeControlObs: NSKeyValueObservation?
  private var itemStatusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var failedToEndObs: NSObjectProtocol?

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

    setupPictureInPicture()
    setupPlayerObservers()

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
        DispatchQueue.main.async { [weak self] in
          guard let self, let pip = self.pipController else { return }
          if !pip.isPictureInPictureActive {
            pip.startPictureInPicture()
          }
        }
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
    clearItemObservers()
    timeControlObs?.invalidate()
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

  private func setupPictureInPicture() {
    guard AVPictureInPictureController.isPictureInPictureSupported(),
          let controller = AVPictureInPictureController(playerLayer: container.playerLayer)
    else { return }
    controller.delegate = self
    if #available(iOS 14.2, *) {
      controller.canStartPictureInPictureAutomaticallyFromInline = true
    }
    if #available(iOS 15.0, *) {
      controller.requiresLinearPlayback = true
    }
    pipController = controller
  }

  private func setupPlayerObservers() {
    timeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      guard let self else { return }
      switch player.timeControlStatus {
      case .playing:
        self.emit("buffering", false)
        self.emit("playing", true)
        self.emit("error", nil)
      case .waitingToPlayAtSpecifiedRate:
        self.emit("buffering", true)
      case .paused:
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

  private func open(urlString: String, headers: [String: String]) {
    clearItemObservers()
    emit("buffering", true)
    emit("error", nil)

    guard let url = URL(string: urlString) else {
      emit("buffering", false)
      emit("error", "رابط القناة غير صالح.")
      return
    }

    activateAudioSession()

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
    emit("pipChanged", true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    emit("pipChanged", true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    emit("pipChanged", false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }
}
