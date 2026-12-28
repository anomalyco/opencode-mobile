import AVFoundation
import Combine
import SwiftUI
import UIKit

/// One video, zoomed and dismissed the way a photo is, with its play controls
/// over it at their own size. It borrows the page's player; the transport bar,
/// the menu and picture in picture are the viewer's.
struct VideoPage: View {
  let player: AVPlayer
  let playback: MediaPlaybackObserver
  /// Until the first frame is ready to draw.
  var poster: UIImage?
  var label = "Video"
  var identifier = "agent-file-player"
  var isSelected = true
  var showsControls = false
  /// The flight above draws it for now.
  var isHidden = false
  var pipController: VideoPiPCoordinator?
  var onSingleTap: () -> Void = {}
  var onZoomChange: (Bool) -> Void = { _ in }
  var onFrame: (CGRect) -> Void = { _ in }
  var onReadyForDisplay: (Bool) -> Void = { _ in }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var showsTransport: Bool { isSelected && showsControls }

  var body: some View {
    ZStack {
      VideoZoomView(
        player: player,
        poster: poster,
        label: label,
        identifier: identifier,
        isSelected: isSelected,
        isHidden: isHidden,
        reducesMotion: reduceMotion,
        pipController: pipController,
        onSingleTap: onSingleTap,
        onZoomChange: onZoomChange,
        onFrame: onFrame,
        onReadyForDisplay: onReadyForDisplay
      )
      // Beside the zoomed picture, not in it: the buttons keep their size and
      // turn with the page.
      if showsTransport {
        MediaCenterTransport(playback: playback)
          .transition(.opacity)
      }
    }
    .animation(Motion.swap.animation(showsTransport ? .enter : .exit, reduceMotion: reduceMotion), value: showsTransport)
    .ignoresSafeArea()
  }
}

private struct VideoZoomView: UIViewRepresentable {
  let player: AVPlayer
  let poster: UIImage?
  let label: String
  let identifier: String
  let isSelected: Bool
  let isHidden: Bool
  let reducesMotion: Bool
  let pipController: VideoPiPCoordinator?
  let onSingleTap: () -> Void
  let onZoomChange: (Bool) -> Void
  let onFrame: (CGRect) -> Void
  let onReadyForDisplay: (Bool) -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> MediaZoomScrollView {
    let view = MediaZoomScrollView()
    let surface = PlayerLayerView()
    surface.videoGravity = .resizeAspect
    // Its poster's shape until the player says: usually the same.
    if let size = poster?.size, size.width > 0, size.height > 0 { view.videoSize = size }
    view.video = surface
    return view
  }

  func updateUIView(_ view: MediaZoomScrollView, context: Context) {
    view.isSelected = isSelected
    view.onSingleTap = onSingleTap
    view.onZoomChange = onZoomChange
    view.onFrame = onFrame
    view.reducesMotion = reducesMotion
    view.accessibilityLabel = label
    view.accessibilityIdentifier = identifier
    view.imageView.alpha = isHidden ? 0 : 1
    if let surface = view.video {
      surface.onReadyForDisplay = onReadyForDisplay
      surface.poster = poster
      surface.player = player
      surface.pipController = pipController
    }
    context.coordinator.follow(player, in: view)
    if !isSelected { view.resetZoom() }
    view.reportFrame()
  }

  static func dismantleUIView(_ view: MediaZoomScrollView, coordinator: Coordinator) {
    coordinator.stop()
    view.video?.release()
  }

  /// Gives the page the video's shape once the player knows it.
  @MainActor
  final class Coordinator {
    private weak var player: AVPlayer?
    private var observations = Set<AnyCancellable>()
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

    func follow(_ player: AVPlayer, in view: MediaZoomScrollView) {
      guard self.player !== player else { return }
      stop()
      self.player = player
      player.publisher(for: \.currentItem)
        .map { @Sendable item in
          item?.publisher(for: \.presentationSize).eraseToAnyPublisher() ?? Just(.zero).eraseToAnyPublisher()
        }
        .switchToLatest()
        .sink { @Sendable [weak self, weak view] _ in
          Task { @MainActor [weak self, weak view] in
            guard let self, let view, let size = self.player?.currentItem?.presentationSize,
                  size.width > 0, size.height > 0 else { return }
            view.videoSize = size
          }
        }
        .store(in: &observations)
    }

    func stop() {
      observations.removeAll()
      player = nil
    }
  }
}

@MainActor
enum VideoFrameCapture {
  enum Failure: Error, Equatable { case unavailable }

  /// Pause first; extract the item's upright pixels, not its poster or the
  /// cropped AVKit surface. The caller owns cancellation when selection moves.
  static func capture(from player: AVPlayer) async throws -> UIImage {
    try Task.checkCancellation()
    guard let item = player.currentItem, item.status == .readyToPlay else { throw Failure.unavailable }
    player.pause()
    guard let time = sampleTime(item.currentTime(), duration: item.duration) else { throw Failure.unavailable }

    let generator = AVAssetImageGenerator(asset: item.asset)
    generator.appliesPreferredTrackTransform = true
    generator.videoComposition = item.videoComposition
    let limit = CGFloat(SharedImageEncoder.maxPixelSize)
    generator.maximumSize = CGSize(width: limit, height: limit)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let frame = try await generator.image(at: time).image
    try Task.checkCancellation()
    guard player.currentItem === item else { throw CancellationError() }
    return UIImage(cgImage: frame)
  }

  static func sampleTime(_ time: CMTime, duration: CMTime) -> CMTime? {
    guard time.isNumeric else { return nil }
    if duration.isNumeric {
      guard duration > .zero else { return nil }
      if time >= duration {
        // The end is exclusive. Stay within the final frame even when the
        // duration is represented in whole seconds rather than media ticks.
        return CMTimeMaximum(.zero, duration - CMTime(value: 1, timescale: max(600, duration.timescale)))
      }
    }
    return CMTimeMaximum(.zero, time)
  }
}

/// PhotoKit can return an edited composition rather than a usable file URL.
/// Materialize it only for Share and retain the temporary file through dismissal.
nonisolated final class SharedMovie: Equatable, Sendable {
  let url: URL
  private init(url: URL) { self.url = url }
  static func == (lhs: SharedMovie, rhs: SharedMovie) -> Bool { lhs === rhs }

  @MainActor static func export(_ item: AVPlayerItem) async throws -> SharedMovie {
    guard let session = AVAssetExportSession(asset: item.asset, presetName: AVAssetExportPresetHighestQuality),
          session.supportedFileTypes.contains(.mov) else { throw AgentFileError.unreadable }
    session.videoComposition = item.videoComposition
    session.audioMix = item.audioMix
    let movie = SharedMovie(url: FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".mov"))
    try await session.export(to: movie.url, as: .mov)
    return movie
  }

  deinit {
    do { try FileManager.default.removeItem(at: url) }
    catch { AppLog.app.error("Movie export cleanup failed: code=\((error as NSError).code)") }
  }
}
