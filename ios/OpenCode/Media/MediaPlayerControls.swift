import AVFoundation
import Combine
import Foundation
import SwiftUI

/// Pure `@MainActor @Observable` transport bridge for one `AVPlayer` inside
/// `FullscreenViewer`, replacing AVKit's built-in chrome so video and audio
/// pages share one set of controls without overlapping the viewer's own bars.
@MainActor @Observable
final class MediaPlaybackObserver {
  private(set) var isPlaying = false
  private(set) var isMuted = false
  private(set) var currentTime: TimeInterval = 0
  private(set) var duration: TimeInterval?

  @ObservationIgnored private weak var player: AVPlayer?
  @ObservationIgnored private var timeObserver: Any?
  @ObservationIgnored private var observations = Set<AnyCancellable>()
  @ObservationIgnored private var endObserver: (any NSObjectProtocol)?
  @ObservationIgnored private var isScrubbing = false
  @ObservationIgnored private var wasPlayingBeforeScrub = false
  @ObservationIgnored private var isSeekInFlight = false
  @ObservationIgnored private var pendingSeekTime: TimeInterval?
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var didReachEnd = false

  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  static func validDuration(_ time: CMTime?) -> TimeInterval? {
    guard let time, time.isNumeric else { return nil }
    let seconds = time.seconds
    guard seconds.isFinite, seconds > 0 else { return nil }
    return seconds
  }

  static func clampedTime(_ seconds: TimeInterval, duration: TimeInterval?) -> TimeInterval {
    guard seconds.isFinite else { return 0 }
    if let duration, duration > 0 {
      return min(max(seconds, 0), duration)
    }
    return max(seconds, 0)
  }

  static func fraction(time: TimeInterval, duration: TimeInterval?) -> Double {
    guard let duration, duration > 0, time.isFinite else { return 0 }
    return min(max(time / duration, 0), 1)
  }

  func attach(to player: AVPlayer) {
    if self.player === player { return }
    detach()
    self.player = player
    sync(from: player)

    let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
      MainActor.assumeIsolated {
        guard let self, !self.isScrubbing else { return }
        if time.isNumeric {
          self.currentTime = Self.clampedTime(time.seconds, duration: self.duration)
        }
        if let updated = Self.validDuration(self.player?.currentItem?.duration), updated != self.duration {
          self.duration = updated
        }
      }
    }

    player.publisher(for: \.timeControlStatus)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] status in
        guard let self else { return }
        let playing = status == .playing || status == .waitingToPlayAtSpecifiedRate
        if !playing, self.isPlaying {
          // An external pause (such as Draw capturing a frame) invalidates any
          // pending seek completion that was going to resume playback.
          self.generation += 1
        }
        if self.isPlaying != playing { self.isPlaying = playing }
      }
      .store(in: &observations)

    player.publisher(for: \.isMuted)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] muted in
        guard let self else { return }
        if self.isMuted != muted { self.isMuted = muted }
      }
      .store(in: &observations)

    player.publisher(for: \.currentItem)
      .map { @Sendable item in
        item?.publisher(for: \.duration).eraseToAnyPublisher() ?? Just(.invalid).eraseToAnyPublisher()
      }
      .switchToLatest()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] time in
        guard let self else { return }
        let valid = Self.validDuration(time)
        if self.duration != valid { self.duration = valid }
      }
      .store(in: &observations)

    endObserver = NotificationCenter.default.addObserver(
      forName: AVPlayerItem.didPlayToEndTimeNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      let endedID = (note.object as AnyObject?).map(ObjectIdentifier.init)
      MainActor.assumeIsolated {
        guard let self,
              let current = self.player?.currentItem,
              ObjectIdentifier(current) == endedID,
              let duration = self.duration
        else { return }
        self.didReachEnd = true
        self.currentTime = duration
      }
    }
  }

  func detach() {
    generation += 1
    if let player, let timeObserver {
      player.removeTimeObserver(timeObserver)
    }
    timeObserver = nil
    observations.removeAll()
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    player = nil
    isScrubbing = false
    wasPlayingBeforeScrub = false
    isSeekInFlight = false
    pendingSeekTime = nil
    didReachEnd = false
    isPlaying = false
    isMuted = false
    currentTime = 0
    duration = nil
  }

  func togglePlayPause() {
    guard let player else { return }
    if isPlaying {
      generation += 1
      player.pause()
      return
    }
    if didReachEnd {
      didReachEnd = false
      currentTime = 0
      seekExact(to: 0, resume: true)
    } else {
      player.play()
    }
  }

  func skip(by delta: TimeInterval) {
    guard player != nil else { return }
    let target = Self.clampedTime(currentTime + delta, duration: duration)
    didReachEnd = false
    currentTime = target
    seekExact(to: target, resume: isPlaying)
  }

  func toggleMute() {
    guard let player else { return }
    player.isMuted.toggle()
  }

  func beginScrub(fraction: Double) {
    guard let player, let duration else { return }
    generation += 1
    isSeekInFlight = false
    pendingSeekTime = nil
    didReachEnd = false
    isScrubbing = true
    wasPlayingBeforeScrub = isPlaying
    player.pause()
    let target = Self.clampedTime(fraction * duration, duration: duration)
    currentTime = target
    enqueueLiveSeek(to: target)
  }

  func updateScrub(fraction: Double) {
    guard isScrubbing, let duration else { return }
    didReachEnd = false
    let target = Self.clampedTime(fraction * duration, duration: duration)
    currentTime = target
    enqueueLiveSeek(to: target)
  }

  func endScrub(fraction: Double) {
    guard isScrubbing, let duration else {
      cancelScrub()
      return
    }
    let resume = wasPlayingBeforeScrub
    isScrubbing = false
    wasPlayingBeforeScrub = false
    pendingSeekTime = nil
    didReachEnd = false
    let target = Self.clampedTime(fraction * duration, duration: duration)
    currentTime = target
    seekExact(to: target, resume: resume)
  }

  func cancelScrub() {
    guard isScrubbing else { return }
    let resume = wasPlayingBeforeScrub
    isScrubbing = false
    wasPlayingBeforeScrub = false
    pendingSeekTime = nil
    if resume { player?.play() }
  }

  func seek(toFraction fraction: Double) {
    guard let duration else { return }
    didReachEnd = false
    let target = Self.clampedTime(fraction * duration, duration: duration)
    currentTime = target
    seekExact(to: target, resume: isPlaying)
  }

  func stepAccessibility(direction: AccessibilityAdjustmentDirection) {
    guard let duration else { return }
    let step = max(5, duration * 0.05)
    skip(by: direction == .increment ? step : -step)
  }

  private func sync(from player: AVPlayer) {
    let status = player.timeControlStatus
    isPlaying = status == .playing || status == .waitingToPlayAtSpecifiedRate
    isMuted = player.isMuted
    duration = Self.validDuration(player.currentItem?.duration)
    let now = player.currentTime()
    currentTime = now.isNumeric ? Self.clampedTime(now.seconds, duration: duration) : 0
  }

  private func enqueueLiveSeek(to target: TimeInterval) {
    guard let player else { return }
    if isSeekInFlight {
      pendingSeekTime = target
      return
    }
    isSeekInFlight = true
    let token = generation
    let tolerance = CMTime(seconds: 0.08, preferredTimescale: 600)
    player.seek(
      to: CMTime(seconds: target, preferredTimescale: 600),
      toleranceBefore: tolerance,
      toleranceAfter: tolerance
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.generation == token else { return }
        self.isSeekInFlight = false
        if let next = self.pendingSeekTime {
          self.pendingSeekTime = nil
          self.enqueueLiveSeek(to: next)
        }
      }
    }
  }

  private func seekExact(to target: TimeInterval, resume: Bool) {
    guard let player else { return }
    generation += 1
    isSeekInFlight = false
    pendingSeekTime = nil
    let token = generation
    player.seek(
      to: CMTime(seconds: target, preferredTimescale: 600),
      toleranceBefore: .zero,
      toleranceAfter: .zero
    ) { [weak self] finished in
      Task { @MainActor [weak self] in
        guard let self, self.generation == token else { return }
        if finished, resume { self.player?.play() }
      }
    }
  }
}

/// Centered skip / play-pause Liquid Glass controls for video pages.
struct MediaPlayerCenterControls: View {
  let state: MediaPlaybackObserver
  @State private var tapTick = 0

  var body: some View {
    HStack(spacing: 32) {
      Button {
        tapTick += 1
        state.skip(by: -10)
      } label: {
        Image(systemName: "gobackward.10")
          .font(.title3.weight(.semibold))
          .foregroundStyle(.white)
          .openCodeGlassCircle(48)
      }
      .buttonStyle(.plain)
      .disabled(state.duration == nil)
      .accessibilityLabel("Skip Backward 10 Seconds")
      .accessibilityIdentifier("media-player-skip-back")

      Button {
        tapTick += 1
        state.togglePlayPause()
      } label: {
        Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
          .font(.title.weight(.semibold))
          .foregroundStyle(.white)
          .offset(x: state.isPlaying ? 0 : 2)
          .openCodeGlassCircle(64)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(state.isPlaying ? "Pause" : "Play")
      .accessibilityIdentifier("media-player-play-pause")

      Button {
        tapTick += 1
        state.skip(by: 10)
      } label: {
        Image(systemName: "goforward.10")
          .font(.title3.weight(.semibold))
          .foregroundStyle(.white)
          .openCodeGlassCircle(48)
      }
      .buttonStyle(.plain)
      .disabled(state.duration == nil)
      .accessibilityLabel("Skip Forward 10 Seconds")
      .accessibilityIdentifier("media-player-skip-forward")
    }
    .haptic(.tap, trigger: tapTick)
  }
}

/// Single bottom Liquid Glass transport capsule (scrubber, timestamps, mute,
/// plus play/pause for audio pages so the center artwork stays unobstructed).
struct MediaPlayerScrubberBar: View {
  let state: MediaPlaybackObserver
  let isAudio: Bool

  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isDragging = false
  @State private var scrubFraction: Double?
  @State private var tapTick = 0

  var body: some View {
    let duration = state.duration
    let canScrub = duration != nil
    let fraction = scrubFraction ?? MediaPlaybackObserver.fraction(time: state.currentTime, duration: duration)
    let displayedTime = duration.map { fraction * $0 } ?? state.currentTime

    HStack(spacing: 10) {
      if isAudio {
        Button {
          tapTick += 1
          state.togglePlayPause()
        } label: {
          Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.isPlaying ? "Pause" : "Play")
        .accessibilityIdentifier("media-player-play-pause")
      }

      Text(ClockText.duration(displayedTime))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white.opacity(0.85))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)

      InlineAudioScrubber(
        fraction: fraction,
        isInteractive: canScrub,
        isActive: canScrub,
        isDragging: $isDragging,
        colorScheme: .dark,
        contrast: contrast,
        reduceMotion: reduceMotion,
        accessibilityValue: accessibilityValue(displayedTime: displayedTime, duration: duration),
        height: 44,
        restBarHeight: 4,
        dragBarHeight: 7,
        trackOpacity: isDragging ? 0.38 : 0.24,
        fillOpacity: isDragging ? 1.0 : 0.9,
        accessibilityLabel: isAudio ? "Audio position" : "Video position",
        accessibilityIdentifier: "media-player-scrubber",
        onBegin: { next in
          isDragging = true
          scrubFraction = next
          state.beginScrub(fraction: next)
        },
        onChanged: { next in
          scrubFraction = next
          state.updateScrub(fraction: next)
        },
        onEnded: { next in
          isDragging = false
          scrubFraction = nil
          state.endScrub(fraction: next)
        },
        onCancel: {
          isDragging = false
          scrubFraction = nil
          state.cancelScrub()
        },
        onTap: { next in
          state.seek(toFraction: next)
        },
        onAdjust: { direction in
          state.stepAccessibility(direction: direction)
        }
      )

      if let duration {
        Text("-" + ClockText.duration(max(0, duration - displayedTime)))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.white.opacity(0.65))
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      }

      Button {
        tapTick += 1
        state.toggleMute()
      } label: {
        Image(systemName: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
          .font(.body.weight(.medium))
          .foregroundStyle(.white)
          .openCodeTapTarget()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(state.isMuted ? "Unmute" : "Mute")
      .accessibilityIdentifier("media-player-mute")
    }
    .padding(.leading, isAudio ? 4 : 16)
    .padding(.trailing, 4)
    .frame(height: 48)
    .frame(maxWidth: 680)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .openCodeGlass(in: .capsule) // tap-target: ok individual 44 pt controls
    .haptic(.tap, trigger: tapTick)
    .onDisappear {
      isDragging = false
      scrubFraction = nil
    }
  }

  private func accessibilityValue(displayedTime: TimeInterval, duration: TimeInterval?) -> String {
    guard let duration else { return ClockText.duration(displayedTime) }
    return "\(ClockText.duration(displayedTime)) of \(ClockText.duration(duration))"
  }
}
