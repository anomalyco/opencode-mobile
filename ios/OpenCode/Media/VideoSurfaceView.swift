import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

// MARK: - Surface

/// A video's picture, inline or full screen: its poster until the first frame
/// is ready to draw, so it never shows black in between. One surface shows a
/// player at a time; handing it on is setting `player` there and nil here.
struct VideoSurfaceView: UIViewRepresentable {
  /// nil shows the poster.
  var player: AVPlayer?
  var poster: UIImage?
  var videoGravity: AVLayerVideoGravity = .resizeAspect
  /// Behind a fitted picture.
  var backgroundColor: UIColor = .black
  /// The viewer's flight is drawing it.
  var isHiddenForFlight = false
  /// Full screen only: the layer picture in picture leaves from.
  var pipController: VideoPiPCoordinator?
  /// The video replaced its poster (true) or gave way to it (false). Always
  /// on a later main turn, so it may change observed state.
  var onReadyForDisplay: ((Bool) -> Void)?

  func makeUIView(context: Context) -> PlayerLayerView { PlayerLayerView() }

  func updateUIView(_ view: PlayerLayerView, context: Context) {
    view.onReadyForDisplay = onReadyForDisplay
    view.videoGravity = videoGravity
    view.backgroundColor = backgroundColor
    view.poster = poster
    view.player = player
    view.pipController = pipController
    view.alpha = isHiddenForFlight ? 0 : 1
  }

  static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
    view.release()
  }
}

/// The `AVPlayerLayer` behind `VideoSurfaceView`, with its poster on top.
/// `MediaZoomScrollView` can host it directly, to zoom the video itself.
final class PlayerLayerView: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  // `layerClass` makes it one.
  var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

  var onReadyForDisplay: ((Bool) -> Void)?
  /// The video is drawing, in place of its poster.
  private(set) var isShowingVideo = false

  var player: AVPlayer? {
    get { playerLayer.player }
    set {
      guard playerLayer.player !== newValue else { return }
      showPoster()
      playerLayer.player = newValue
      scheduleReadinessCheck()
    }
  }

  var poster: UIImage? {
    get { posterView.image }
    set { if posterView.image !== newValue { posterView.image = newValue } }
  }

  var videoGravity: AVLayerVideoGravity {
    get { playerLayer.videoGravity }
    set {
      if playerLayer.videoGravity != newValue { playerLayer.videoGravity = newValue }
      posterView.contentMode = switch newValue {
      case .resizeAspectFill: .scaleAspectFill
      case .resize: .scaleToFill
      default: .scaleAspectFit
      }
    }
  }

  weak var pipController: VideoPiPCoordinator? {
    didSet {
      guard pipController !== oldValue else { return }
      pipController?.attach(to: playerLayer)
    }
  }

  private let posterView = UIImageView()
  private var observations = Set<AnyCancellable>()
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  override init(frame: CGRect) {
    super.init(frame: frame)
    clipsToBounds = true
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    videoGravity = .resizeAspect
    posterView.clipsToBounds = true
    posterView.layer.minificationFilter = .trilinear
    posterView.frame = bounds
    posterView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(posterView)
    // Core Animation reports this holding its lock, where touching observed
    // state can deadlock with SwiftUI (`ScreenVisibility.swift`): only
    // schedule the change.
    playerLayer.publisher(for: \.isReadyForDisplay)
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.checkReadiness() }
      }
      .store(in: &observations)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Lets the player go, unless picture in picture is still drawing from
  /// this layer: the picture in picture controller keeps the layer.
  func release() {
    onReadyForDisplay = nil
    guard pipController?.isActive != true else { return }
    player = nil
  }

  private func scheduleReadinessCheck() {
    // A layer already holding a frame reports no change.
    Task { @MainActor [weak self] in self?.checkReadiness() }
  }

  /// Once this player has drawn, the poster stays gone: a seek or a trip to
  /// the background can drop readiness for a moment, and a still from
  /// elsewhere in the video would flash over it.
  private func checkReadiness() {
    guard !isShowingVideo, player != nil, playerLayer.isReadyForDisplay else { return }
    isShowingVideo = true
    let layer = posterView.layer
    if window != nil {
      let from = layer.presentation()?.opacity ?? layer.opacity
      layer.add(Motion.dim.caFade(from: from, to: 0, reduceMotion: MotionReduce.isEnabled), forKey: Self.fadeKey)
    }
    layer.opacity = 0
    onReadyForDisplay?(true)
  }

  private func showPoster() {
    posterView.layer.removeAnimation(forKey: Self.fadeKey)
    posterView.layer.opacity = 1
    guard isShowingVideo else { return }
    isShowingVideo = false
    Task { @MainActor [weak self] in
      guard let self, !isShowingVideo else { return }
      onReadyForDisplay?(false)
    }
  }

  private static let fadeKey = "poster"
}

// MARK: - Picture in picture

/// Picture in picture for a full-screen video. Whoever presents the viewer
/// keeps it, so the video outlives the viewer while it's floating.
@MainActor @Observable
final class VideoPiPCoordinator: NSObject {
  /// The current video can float now: show the control.
  private(set) var isPossible = false
  private(set) var isActive = false
  /// Bring the viewer back on the video's page.
  @ObservationIgnored var onRestore: (() -> Void)?
  /// It ended, whether back to the viewer or closed.
  @ObservationIgnored var onStop: (() -> Void)?

  @ObservationIgnored private var controller: AVPictureInPictureController?
  @ObservationIgnored private var observations = Set<AnyCancellable>()
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

  /// Floats out of `layer` from now on, and by itself when the app goes to
  /// the background mid-video. A video already floating keeps its own layer.
  func attach(to layer: AVPlayerLayer) {
    guard Self.isSupported, !isActive, controller?.playerLayer !== layer else { return }
    observations.removeAll()
    controller = AVPictureInPictureController(playerLayer: layer)
    controller?.delegate = self
    controller?.canStartPictureInPictureAutomaticallyFromInline = true
    controller?.publisher(for: \.isPictureInPicturePossible)
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.possibilityChanged() }
      }
      .store(in: &observations)
  }

  func toggle() {
    guard let controller else { return }
    if controller.isPictureInPictureActive {
      controller.stopPictureInPicture()
    } else if controller.isPictureInPicturePossible {
      controller.startPictureInPicture()
    }
  }

  /// Ends it and lets the video go.
  func detach() {
    controller?.stopPictureInPicture()
    controller?.delegate = nil
    controller = nil
    observations.removeAll()
    isPossible = false
    isActive = false
  }

  private func possibilityChanged() {
    let possible = controller?.isPictureInPicturePossible ?? false
    if isPossible != possible { isPossible = possible }
  }
}

extension VideoPiPCoordinator: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    isActive = true
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: any Error
  ) {
    AppLog.app.error("Picture in picture failed to start: code=\((error as NSError).code)")
    isActive = false
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    onRestore?()
    completionHandler(onRestore != nil)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    isActive = false
    onStop?()
  }
}

// MARK: - AirPlay

/// Whether there's anywhere else to play: show `AirPlayRouteButton` only
/// while there is. Looking for routes costs power, so `start()` and `stop()`
/// it with the controls.
@MainActor @Observable
final class AirPlayRouteMonitor {
  private(set) var multipleRoutesDetected = false
  @ObservationIgnored private var detector: AVRouteDetector?
  @ObservationIgnored private var observations = Set<AnyCancellable>()
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  func start() {
    guard detector == nil else { return }
    let detector = AVRouteDetector()
    self.detector = detector
    NotificationCenter.default
      .publisher(for: .AVRouteDetectorMultipleRoutesDetectedDidChange, object: detector)
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.update() }
      }
      .store(in: &observations)
    detector.isRouteDetectionEnabled = true
    update()
  }

  func stop() {
    observations.removeAll()
    detector?.isRouteDetectionEnabled = false
    detector = nil
    update()
  }

  private func update() {
    let detected = detector?.multipleRoutesDetected ?? false
    if multipleRoutesDetected != detected { multipleRoutesDetected = detected }
  }
}

/// The system's AirPlay picker in a glass circle, matching Close.
struct AirPlayRouteButton: View {
  var size: CGFloat = 48

  var body: some View {
    RoutePicker()
      .openCodeGlassCircle(size)
      .environment(\.colorScheme, .dark)
      .accessibilityIdentifier("media-player-airplay")
  }

  private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
      let picker = AVRoutePickerView()
      picker.prioritizesVideoDevices = true
      picker.tintColor = .white
      picker.activeTintColor = .systemBlue
      picker.backgroundColor = .clear
      return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {}
  }
}
