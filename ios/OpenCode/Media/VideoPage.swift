import AVFoundation
import SwiftUI
import UIKit

/// Borrows the selected page's player. `FullscreenViewer` owns the unified
/// playback controls; a single tap toggles them, and pinch or double tap
/// switches between fit and fill without scaling the controls.
struct VideoPage: View {
  let player: AVPlayer
  var onSingleTap: () -> Void = {}
  var onZoomChange: (Bool) -> Void = { _ in }
  @State private var fillsPage = false

  var body: some View {
    AgentFilePlayer(player: player, isAudio: false, name: "", isClear: true,
                    videoGravity: fillsPage ? .resizeAspectFill : .resizeAspect)
      .allowsHitTesting(false)
      .contentShape(.rect)
      .simultaneousGesture(MagnifyGesture().onChanged { pinch in
        if pinch.magnification > 1.05 { fillsPage = true }
        else if pinch.magnification < 0.95 { fillsPage = false }
      })
      .gesture(
        TapGesture(count: 2)
          .onEnded { fillsPage.toggle() }
          .exclusively(before: TapGesture(count: 1).onEnded { onSingleTap() })
      )
      .onChange(of: fillsPage) { _, fills in onZoomChange(fills) }
      .onChange(of: player) { fillsPage = false }
      .onDisappear {
        if fillsPage { fillsPage = false; onZoomChange(false) }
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
