import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// The composer follows the keyboard's layout guide frame by frame
/// (`ComposerKeyboardProgress`). With no keyboard on screen or on its way and
/// the field not asking for one, a launch, a session appearing or the app
/// coming back samples once instead of holding a 120 Hz link for 30 frames.
@MainActor
@Suite(.serialized)
struct ComposerKeyboardProgressTests {
  private func pump(until done: () -> Bool, seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, !done() {
      CATransaction.flush()
      RunLoop.main.run(until: Date().addingTimeInterval(0.004))
    }
  }

  /// A marker resting on the guide with the keys down, as the probe lays it.
  private func restingMarker(in window: UIWindow) -> UIView {
    let marker = UIView()
    marker.frame = CGRect(x: 0, y: window.bounds.maxY - window.safeAreaInsets.bottom, width: 1, height: 1)
    window.addSubview(marker)
    return marker
  }

  @Test func noKeyboardSamplesOnce() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let marker = restingMarker(in: hosted.window)
    defer { marker.removeFromSuperview() }
    let progress = ComposerKeyboardProgress()
    progress.marker = marker
    progress.window = hosted.window
    defer { progress.stop() }

    // The probe appearing (a launch, a session screen) and the app coming back.
    for wake in [{ progress.wake(endFrame: DockedKeyboard.frameInScreen) }, { progress.appBecameActive() }] {
      wake()
      #expect(progress.isSampling)
      pump(until: { !progress.isSampling }, seconds: 1)
      #expect(!progress.isSampling)
      #expect(progress.ticks <= 2, "Frames sampled with no keyboard: \(progress.ticks)")
      #expect(progress.progress == 0)
    }
  }

  /// Focus asks for the keys before the guide moves: the startup wait stays,
  /// so the first frames of the keyboard's arrival are followed.
  @Test func focusKeepsTheStartupWait() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let marker = restingMarker(in: hosted.window)
    defer { marker.removeFromSuperview() }
    let progress = ComposerKeyboardProgress()
    progress.marker = marker
    progress.window = hosted.window
    defer { progress.stop() }

    progress.focusIntent = true
    progress.wake()
    pump(until: { progress.ticks > 5 || !progress.isSampling }, seconds: 1)
    #expect(progress.isSampling)
    #expect(progress.ticks > 5)
  }

  @Test func keepsSamplingThroughAnimatedUntilAndClearsOnZeroDuration() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let window = hosted.window
    let marker = restingMarker(in: window)
    defer { marker.removeFromSuperview() }
    let progress = ComposerKeyboardProgress()
    progress.marker = marker
    progress.window = window
    defer { progress.stop() }

    let restY = window.bounds.maxY - window.safeAreaInsets.bottom
    let fullInWindow = CGRect(x: 0, y: restY - 300, width: window.bounds.width, height: 300)
    let full = window.convert(fullInWindow, to: window.screen.coordinateSpace)
    progress.wake(endFrame: full, duration: 0.5)
    #expect(progress.progress == 1)

    // Even past 31 quiet ticks (0.26 s at 120 Hz), sampling stays alive until
    // `animatedUntil` elapses and does not snap back to the resting marker.
    for _ in 0..<40 {
      #expect(progress.sample() == .continue)
    }
    #expect(progress.progress == 1)

    // An unanimated/interactive change clears `animatedUntil` and `isAnimating`
    // without overwriting `travel`, so sampling follows the marker immediately.
    let halfInWindow = CGRect(x: 0, y: restY - 150, width: window.bounds.width, height: 150)
    let half = window.convert(halfInWindow, to: window.screen.coordinateSpace)
    marker.frame.origin.y = restY - 150
    CATransaction.flush()
    progress.wake(endFrame: half, duration: 0)
    #expect(!progress.isAnimating)
    _ = progress.sample()
    #expect(abs(progress.progress - 0.5) < 0.01)
  }
}
