import AVFoundation
import Combine
import Dependencies
import SwiftUI

nonisolated enum MediaPlaybackSpeed: Float, CaseIterable, Identifiable, Sendable {
  case half = 0.5
  case normal = 1
  case oneQuarter = 1.25
  case oneHalf = 1.5
  case double = 2

  var id: Float { rawValue }

  var title: String {
    switch self {
    case .half: "0.5×"
    case .normal: "1×"
    case .oneQuarter: "1.25×"
    case .oneHalf: "1.5×"
    case .double: "2×"
    }
  }
}

// MARK: - Playback observer

/// One `AVPlayer`'s transport, for controls drawn over it: what it's doing,
/// where it is, and the commands that change either. Grown from
/// @hearnadam's observer in #363.
///
/// It borrows the player and never owns its lifetime: `detach()` stops
/// watching and leaves it as it is. Speed and looping live on the player
/// (`defaultRate`, `actionAtItemEnd`), so they come along when an inline
/// video's player opens full screen under another observer. Only one
/// observer should watch a player at a time.
///
/// `wantsPlayback` is what was asked for and `phase` what's happening: a
/// stalled video is `.buffering`, still asked to play. A pause from elsewhere
/// (Draw capturing a frame, Control Center, a call) clears it.
@MainActor @Observable
final class MediaPlaybackObserver {
  nonisolated enum Phase: Equatable, Sendable {
    /// Nothing to play.
    case idle
    /// Asked to play and waiting: starting, stalled, or seeking.
    case buffering
    case playing, paused
    /// Played to the end; Play starts over.
    case ended
  }

  nonisolated struct SubtitleOption: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
  }

  /// A wait shorter than this never shows a spinner.
  static let spinnerDelay: Duration = .milliseconds(250)
  /// This close to the end counts as the end.
  private static let endTolerance: TimeInterval = 0.15

  private(set) var phase: Phase = .idle
  private(set) var wantsPlayback = false
  /// `.buffering` has lasted `spinnerDelay`.
  private(set) var showsBufferingSpinner = false
  private(set) var currentTime: TimeInterval = 0
  private(set) var duration: TimeInterval?
  /// How far past the current position has loaded, of the whole.
  private(set) var bufferedFraction: Double = 0
  private(set) var isScrubbing = false
  private(set) var isItemReady = false
  /// False until the item's tracks are known, and for a silent recording.
  private(set) var hasAudioTrack = false
  private(set) var isMuted = false
  private(set) var playbackRate: MediaPlaybackSpeed = .normal
  private(set) var isLooping = false
  private(set) var subtitleOptions: [SubtitleOption] = []
  private(set) var selectedSubtitleID: String?

  var isPlaying: Bool { phase == .playing }
  var isBuffering: Bool { phase == .buffering }
  var didReachEnd: Bool { phase == .ended }
  var fraction: Double { Self.fraction(time: currentTime, duration: duration) }

  /// What the play circle shows now.
  var glyph: PlaybackGlyph.Phase {
    switch phase {
    case .ended: .replay
    case .idle, .paused: .play
    case .playing: .pause
    case .buffering: showsBufferingSpinner ? .buffering : .pause
    }
  }

  /// Whether `currentTime` follows playback, 30 times a second. Turn it off
  /// while no control shows it.
  @ObservationIgnored var isObservingTime = true {
    didSet {
      guard isObservingTime != oldValue else { return }
      updateTimeObservation()
    }
  }

  /// Starts the player. Replace it to take the audio session first; check
  /// `wantsPlayback` and `isScrubbing` again if that takes a while.
  @ObservationIgnored var startPlayback: @MainActor (AVPlayer) -> Void = { $0.play() }
  /// Playback was asked for (true) or given up (false): hold or release the
  /// audio session. Stays true through a stall, a seek and a scrub.
  @ObservationIgnored var onPlayStateChanged: ((Bool) -> Void)?
  /// A control was used or `phase` changed: restart the auto-hide timer.
  @ObservationIgnored var onPlaybackActivity: (() -> Void)?

  @ObservationIgnored private let clock: any Clock<Duration>
  @ObservationIgnored private var player: AVPlayer?
  @ObservationIgnored private var item: AVPlayerItem?
  @ObservationIgnored private weak var loader: StreamingFileLoader?
  @ObservationIgnored private var playerObservations = Set<AnyCancellable>()
  @ObservationIgnored private var itemObservations = Set<AnyCancellable>()
  @ObservationIgnored private var timeObservation: TimeObservation?
  @ObservationIgnored private var subtitles: (group: AVMediaSelectionGroup, options: [AVMediaSelectionOption])?
  @ObservationIgnored private var spinnerTask: Task<Void, Never>?
  @ObservationIgnored private var hasEnded = false
  /// The player has moved since it was last started. Until then, `.paused`
  /// is an old report, not someone else's pause.
  @ObservationIgnored private var hasStarted = false
  /// Where an exact seek is heading; position reports wait until it lands.
  @ObservationIgnored private var seekTarget: TimeInterval?
  @ObservationIgnored private var isPreviewSeekInFlight = false
  @ObservationIgnored private var nextPreviewTime: TimeInterval?
  /// Bumped to disown seeks still in flight.
  @ObservationIgnored private var seekGeneration = 0

  init(clock: (any Clock<Duration>)? = nil) {
    @Dependency(\.continuousClock) var continuousClock
    self.clock = clock ?? continuousClock
  }

  // Everything it holds cleans up as it's freed (`AnyCancellable`,
  // `TimeObservation`), on whichever thread that is.
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  // MARK: Attaching

  func attach(to player: AVPlayer, loader: StreamingFileLoader? = nil) {
    guard self.player !== player else {
      self.loader = loader
      return
    }
    detach()
    self.player = player
    self.loader = loader
    if loader != nil {
      let bufferTask = Task { [weak self, clock] in
        while !Task.isCancelled {
          do { try await clock.sleep(for: .milliseconds(500)) } catch { return }
          guard let self, self.loader != nil else { return }
          self.bufferChanged()
        }
      }
      AnyCancellable { bufferTask.cancel() }.store(in: &playerObservations)
    }
    playbackRate = MediaPlaybackSpeed(rawValue: player.defaultRate) ?? .normal
    isLooping = player.actionAtItemEnd == .none
    isMuted = player.isMuted
    itemChanged()
    syncTime()
    hasEnded = player.timeControlStatus == .paused && isAtEnd
    statusChanged()
    observe(player, \.timeControlStatus) { $0.statusChanged() }.store(in: &playerObservations)
    observe(player, \.currentItem) { $0.itemChanged() }.store(in: &playerObservations)
    observe(player, \.isMuted) { $0.muteChanged() }.store(in: &playerObservations)
    updateTimeObservation()
  }

  /// Stops watching the player, leaving it playing or paused as it is.
  func detach() {
    guard player != nil else { return }
    disownSeeks()
    playerObservations.removeAll()
    timeObservation = nil
    loader = nil
    player = nil
    itemChanged()
    hasEnded = false
    hasStarted = false
    isScrubbing = false
    wantsPlayback = false
    isMuted = false
    playbackRate = .normal
    isLooping = false
    refreshPhase()
  }

  /// Reports arrive on any thread and read the player's state on the next
  /// main turn, so a late one can't bring back an old state.
  private func observe<Root: NSObject, Value>(
    _ object: Root,
    _ keyPath: KeyPath<Root, Value>,
    _ changed: @escaping @MainActor @Sendable (MediaPlaybackObserver) -> Void
  ) -> AnyCancellable {
    object.publisher(for: keyPath, options: [.new]).sink { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in
        if let self { changed(self) }
      }
    }
  }

  private func itemChanged() {
    let current = player?.currentItem
    guard current !== item else { return }
    disownSeeks()
    itemObservations.removeAll()
    item = current
    subtitles = nil
    hasEnded = false
    currentTime = 0
    duration = nil
    bufferedFraction = 0
    isItemReady = false
    hasAudioTrack = false
    subtitleOptions = []
    selectedSubtitleID = nil
    guard let current else { return refreshPhase() }
    observe(current, \.status) { $0.itemUpdated() }.store(in: &itemObservations)
    observe(current, \.duration) { $0.itemUpdated() }.store(in: &itemObservations)
    observe(current, \.tracks) { $0.itemUpdated() }.store(in: &itemObservations)
    observe(current, \.loadedTimeRanges) { $0.bufferChanged() }.store(in: &itemObservations)
    NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: current)
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.playedToEnd() }
      }
      .store(in: &itemObservations)
    itemUpdated()
    bufferChanged()
  }

  private func itemUpdated() {
    guard let item else { return }
    let length = Self.validDuration(item.duration)
    if duration != length {
      duration = length
      bufferChanged()
    }
    let hasAudio = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
    if hasAudioTrack != hasAudio { hasAudioTrack = hasAudio }
    let ready = item.status == .readyToPlay
    if isItemReady != ready {
      isItemReady = ready
      if ready {
        loadSubtitles(of: item)
        // Asked for before the item could seek.
        if let seekTarget { seekExactly(to: seekTarget) }
      }
    }
    if item.status == .failed { setWantsPlayback(false) }
    refreshPhase()
  }

  private func bufferChanged() {
    guard let item, let duration else { return }
    let now = currentTime
    let end = item.loadedTimeRanges.map(\.timeRangeValue)
      .first { $0.start.seconds <= now + 0.5 && $0.end.seconds >= now }?
      .end.seconds ?? 0
    let avLoaded = Self.fraction(time: end, duration: duration)
    let diskLoaded = loader?.cachedEndFraction(from: Self.fraction(time: now, duration: duration)) ?? 0
    let loaded = max(avLoaded, diskLoaded)
    if abs(bufferedFraction - loaded) >= 0.005 || (loaded == 1 && bufferedFraction != 1) { bufferedFraction = loaded }
  }

  private func muteChanged() {
    guard let player, isMuted != player.isMuted else { return }
    isMuted = player.isMuted
  }

  // MARK: Transport

  func togglePlayPause() {
    if wantsPlayback { pause() } else { play() }
  }

  /// Plays from here, or from the start once it has ended.
  func play() {
    guard player != nil else { return }
    onPlaybackActivity?()
    let startsOver = hasEnded || (isAtEnd && seekTarget == nil)
    hasEnded = false
    setWantsPlayback(true)
    if startsOver {
      seekExactly(to: 0)
    } else if !isScrubbing, seekTarget == nil {
      start()
    }
    refreshPhase()
  }

  func pause() {
    guard let player else { return }
    onPlaybackActivity?()
    hasStarted = false
    player.pause()
    setWantsPlayback(false)
    if seekTarget == nil, !isScrubbing { syncTime() }
    refreshPhase()
  }

  /// Back (negative) or forward, from where the last skip is heading.
  func skip(by seconds: Double) {
    guard player != nil else { return }
    onPlaybackActivity?()
    jump(to: (seekTarget ?? playerTime) + seconds)
  }

  /// Works before the item is ready, to pick a video up where it was left.
  func seek(to seconds: TimeInterval) {
    guard player != nil else { return }
    onPlaybackActivity?()
    jump(to: seconds)
  }

  /// A tap on the bar.
  func seek(toFraction fraction: Double) {
    guard let duration else { return }
    onPlaybackActivity?()
    jump(to: fraction * duration)
  }

  /// VoiceOver's swipe up or down on the bar, in the audio card's steps.
  func stepAccessibility(direction: AccessibilityAdjustmentDirection) {
    guard let duration else { return }
    let step = InlineAudioPlayerController.accessibilityStep(for: duration)
    switch direction {
    case .increment: skip(by: step)
    case .decrement: skip(by: -step)
    @unknown default: break
    }
  }

  func toggleMute() {
    guard let player else { return }
    player.isMuted.toggle()
    muteChanged()
    onPlaybackActivity?()
  }

  func setRate(_ rate: MediaPlaybackSpeed) {
    guard let player else { return }
    if playbackRate != rate { playbackRate = rate }
    player.defaultRate = rate.rawValue
    if player.rate != 0 { player.rate = rate.rawValue }
    onPlaybackActivity?()
  }

  func toggleLoop() {
    guard let player else { return }
    isLooping.toggle()
    // The player keeps going at the end, so the loop has no pause in it.
    player.actionAtItemEnd = isLooping ? .none : .pause
    onPlaybackActivity?()
  }

  /// nil turns subtitles off.
  func selectSubtitle(_ id: String?) {
    guard let item, let subtitles else { return }
    let index = subtitleOptions.firstIndex { $0.id == id }
    item.select(index.map { subtitles.options[$0] }, in: subtitles.group)
    selectedSubtitleID = index.map { subtitleOptions[$0].id }
    onPlaybackActivity?()
  }

  // MARK: Scrubbing

  /// Holds playback at `fraction` while a finger moves it.
  func beginScrub(_ fraction: Double) {
    guard let player, let duration else { return }
    onPlaybackActivity?()
    disownSeeks()
    isScrubbing = true
    hasEnded = false
    hasStarted = false
    player.pause()
    currentTime = Self.clampedTime(fraction * duration, duration: duration)
    refreshPhase()
  }

  /// Moves the picture with the finger, one seek at a time.
  func updateScrub(_ fraction: Double) {
    guard isScrubbing, let duration else { return }
    onPlaybackActivity?()
    currentTime = Self.clampedTime(fraction * duration, duration: duration)
    previewFrame(at: currentTime)
  }

  /// Lands exactly on `fraction` and carries on as before the scrub.
  func endScrub(_ fraction: Double) {
    guard isScrubbing, let duration else { return cancelScrub() }
    onPlaybackActivity?()
    isScrubbing = false
    jump(to: fraction * duration)
  }

  /// The gesture was taken away: carry on from the frame on screen.
  func cancelScrub() {
    guard isScrubbing else { return }
    isScrubbing = false
    disownSeeks()
    syncTime()
    hasEnded = isAtEnd
    if hasEnded { setWantsPlayback(false) }
    resumeIfWanted()
    refreshPhase()
  }

  // MARK: Phase

  private func statusChanged() {
    guard let player, !isScrubbing else { return }
    if player.timeControlStatus == .paused {
      if wantsPlayback, hasStarted {
        hasStarted = false
        if isAtEnd, !isLooping {
          finish()
        } else {
          setWantsPlayback(false)
          syncTime()
        }
      }
    } else if player.rate != 0 {
      hasStarted = true
      hasEnded = false
      // Started elsewhere: the file's own autoplay, or picture in picture.
      setWantsPlayback(true)
    }
    refreshPhase()
  }

  private func playedToEnd() {
    guard player != nil, !isScrubbing, !hasEnded, seekTarget == nil, duration == nil || isAtEnd else { return }
    if isLooping { seekExactly(to: 0) } else { finish() }
  }

  private func finish() {
    hasEnded = true
    hasStarted = false
    if let duration, currentTime != duration { currentTime = duration }
    setWantsPlayback(false)
    refreshPhase()
  }

  private func setWantsPlayback(_ wants: Bool) {
    guard wantsPlayback != wants else { return }
    wantsPlayback = wants
    onPlayStateChanged?(wants)
  }

  private func start() {
    guard let player else { return }
    hasStarted = false
    player.defaultRate = playbackRate.rawValue
    startPlayback(player)
    if player.timeControlStatus != .paused { hasStarted = true }
  }

  private func resumeIfWanted() {
    if wantsPlayback, player?.timeControlStatus == .paused { start() }
  }

  private func refreshPhase() {
    let next: Phase = if item == nil {
      .idle
    } else if hasEnded {
      .ended
    } else if !wantsPlayback {
      .paused
    } else if isScrubbing || player?.timeControlStatus == .playing {
      .playing
    } else {
      .buffering
    }
    guard phase != next else { return }
    phase = next
    updateSpinner()
    onPlaybackActivity?()
  }

  private func updateSpinner() {
    spinnerTask?.cancel()
    spinnerTask = nil
    guard phase == .buffering else {
      if showsBufferingSpinner { showsBufferingSpinner = false }
      return
    }
    spinnerTask = Task { [weak self, clock] in
      do { try await clock.sleep(for: Self.spinnerDelay) } catch { return }
      guard let self, !Task.isCancelled, phase == .buffering else { return }
      showsBufferingSpinner = true
    }
  }

  // MARK: Position

  private var playerTime: TimeInterval {
    guard let time = player?.currentTime(), time.isNumeric else { return 0 }
    return Self.clampedTime(time.seconds, duration: duration)
  }

  private var isAtEnd: Bool {
    guard let duration else { return false }
    return playerTime >= duration - Self.endTolerance
  }

  private func syncTime() {
    let now = playerTime
    if currentTime != now { currentTime = now }
  }

  private func updateTimeObservation() {
    guard isObservingTime, let player else {
      timeObservation = nil
      return
    }
    guard timeObservation == nil else { return }
    if seekTarget == nil, !isScrubbing, !hasEnded { syncTime() }
    timeObservation = TimeObservation(player: player) { @Sendable [weak self] time in
      MainActor.assumeIsolated { self?.timeMoved(to: time) }
    }
  }

  private func timeMoved(to time: CMTime) {
    guard !isScrubbing, seekTarget == nil, !hasEnded, time.isNumeric else { return }
    let now = Self.clampedTime(time.seconds, duration: duration)
    if abs(currentTime - now) >= 0.01 { currentTime = now }
  }

  private func jump(to seconds: TimeInterval) {
    guard let player else { return }
    let target = Self.clampedTime(seconds, duration: duration)
    if let duration, target >= duration - Self.endTolerance {
      if isLooping, wantsPlayback {
        seekExactly(to: 0)
      } else {
        hasStarted = false
        player.pause()
        seekExactly(to: duration)
        finish()
      }
    } else {
      hasEnded = false
      seekExactly(to: target)
    }
    refreshPhase()
  }

  private func disownSeeks() {
    seekGeneration &+= 1
    seekTarget = nil
    isPreviewSeekInFlight = false
    nextPreviewTime = nil
  }

  private func seekExactly(to target: TimeInterval) {
    guard let player else { return }
    disownSeeks()
    seekTarget = target
    if currentTime != target { currentTime = target }
    // AVFoundation raises on a seek with a completion before then;
    // `itemUpdated` picks it up.
    guard item?.status == .readyToPlay else { return }
    let generation = seekGeneration
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, seekGeneration == generation else { return }
        seekTarget = nil
        resumeIfWanted()
        bufferChanged()
        refreshPhase()
      }
    }
  }

  /// A quick, nearby frame while scrubbing. One seek runs at a time and the
  /// newest position waits behind it, so a fast drag never piles them up.
  private func previewFrame(at target: TimeInterval) {
    guard let player, item?.status == .readyToPlay else { return }
    guard !isPreviewSeekInFlight else {
      nextPreviewTime = target
      return
    }
    isPreviewSeekInFlight = true
    let generation = seekGeneration
    // Slightly wider preview tolerance while dragging a streamed video cuts
    // cold 4K seek latency; releasing still seeks with zero tolerance.
    let tolerance = CMTime(seconds: loader != nil ? 0.25 : 0.08, preferredTimescale: 600)
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, seekGeneration == generation else { return }
        isPreviewSeekInFlight = false
        guard let next = nextPreviewTime else { return }
        nextPreviewTime = nil
        previewFrame(at: next)
      }
    }
  }

  // MARK: Subtitles

  private func loadSubtitles(of item: AVPlayerItem) {
    Task { [weak self] in
      guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
            let self, self.item === item
      else { return }
      let options = AVMediaSelectionGroup.mediaSelectionOptions(
        from: group.options, withoutMediaCharacteristics: [.containsOnlyForcedSubtitles]
      )
      guard !options.isEmpty else { return }
      subtitles = (group, options)
      subtitleOptions = options.enumerated().map { index, option in
        SubtitleOption(id: "\(index)-\(option.extendedLanguageTag ?? "")", title: option.displayName)
      }
      let selected = item.currentMediaSelection.selectedMediaOption(in: group)
      selectedSubtitleID = options.firstIndex { $0 == selected }.map { subtitleOptions[$0].id }
    }
  }

  // MARK: Math

  nonisolated static func validDuration(_ time: CMTime?) -> TimeInterval? {
    guard let time, time.isNumeric, time.seconds.isFinite, time.seconds > 0 else { return nil }
    return time.seconds
  }

  nonisolated static func clampedTime(_ seconds: TimeInterval, duration: TimeInterval?) -> TimeInterval {
    guard seconds.isFinite else { return 0 }
    return min(max(seconds, 0), duration ?? .infinity)
  }

  nonisolated static func fraction(time: TimeInterval, duration: TimeInterval?) -> Double {
    guard let duration, duration > 0 else { return 0 }
    return InlineAudioPlayerController.clampedFraction(time / duration)
  }
}

/// A periodic time observer that removes itself from its player as it's
/// freed, on any thread. A player still holding one when it goes is an error.
private nonisolated final class TimeObservation: @unchecked Sendable {
  private let player: AVPlayer
  private let token: Any

  /// 30 Hz: on a short clip and a phone-width bar, about half a point a step.
  init(player: AVPlayer, moved: @escaping @Sendable (CMTime) -> Void) {
    self.player = player
    token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main, using: moved)
  }

  deinit { player.removeTimeObserver(token) }
}

private extension MediaPlaybackObserver {
  /// The play button's VoiceOver label.
  var toggleLabel: String {
    wantsPlayback ? "Pause" : didReachEnd ? "Replay" : "Play"
  }
}

// MARK: - Center transport

/// Play or pause in the middle of a full-screen video, with 10 seconds back
/// and forward beside it once there's enough video to skip through.
struct MediaCenterTransport: View {
  let playback: MediaPlaybackObserver
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var taps = 0

  static let skipSeconds: Double = 10
  static let minimumSkipDuration: TimeInterval = 30

  private var showsSkips: Bool { (playback.duration ?? 0) >= Self.minimumSkipDuration }

  var body: some View {
    HStack(spacing: 28) {
      if showsSkips {
        skip("gobackward.10", by: -Self.skipSeconds, label: "Skip Backward 10 Seconds", id: "media-player-skip-back")
      }
      Button {
        taps += 1
        playback.togglePlayPause()
      } label: {
        PlaybackGlyph(phase: playback.glyph, style: .fullscreen)
          .openCodeGlassCircle(PlaybackGlyph.Style.fullscreen.circle, tint: MediaFrame.controlCircleTint)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(playback.toggleLabel)
      .accessibilityValue(playback.showsBufferingSpinner ? "Loading" : "")
      .accessibilityIdentifier("media-player-play-pause")
      if showsSkips {
        skip("goforward.10", by: Self.skipSeconds, label: "Skip Forward 10 Seconds", id: "media-player-skip-forward")
      }
    }
    .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: showsSkips)
    .environment(\.colorScheme, .dark)
    .haptic(.tap, trigger: taps)
  }

  private func skip(_ symbol: String, by seconds: Double, label: String, id: String) -> some View {
    Button {
      taps += 1
      playback.skip(by: seconds)
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(.white)
        // Its arrow's tip makes the box taller than the ring looks.
        .offset(y: -0.9)
        .openCodeGlassCircle(48, tint: MediaFrame.controlCircleTint)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .accessibilityIdentifier(id)
    .transition(.opacity)
  }
}

// MARK: - Transport bar

/// Where playback is and the bar that moves it, in one glass capsule. Full
/// screen adds mute, and Play for audio, which has no picture to put it on.
/// The glass isn't interactive: scrubbing shouldn't flex it.
struct MediaTransportBar: View {
  nonisolated enum Style: Equatable, Sendable {
    case fullscreen
    /// Over a video in a reply, showing what a card this wide has room for.
    case inline(cardWidth: CGFloat)
  }

  let playback: MediaPlaybackObserver
  var style: Style = .fullscreen
  var isAudio = false

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var taps = 0
  @State private var mutes = 0

  /// Narrower cards drop the time left.
  static let remainingMinimumWidth: CGFloat = 260

  var body: some View {
    Group {
      switch style {
      case .fullscreen: fullscreen
      case let .inline(cardWidth): inline(cardWidth: cardWidth)
      }
    }
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .environment(\.colorScheme, .dark)
  }

  private var fullscreen: some View {
    // The buttons' 44 pt targets already leave room beside their glyphs.
    HStack(spacing: 0) {
      if isAudio {
        Button {
          taps += 1
          playback.togglePlayPause()
        } label: {
          PlaybackGlyph(phase: playback.glyph)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playback.toggleLabel)
        .accessibilityValue(playback.showsBufferingSpinner ? "Loading" : "")
        .accessibilityIdentifier("media-player-play-pause")
      }
      HStack(spacing: 10) {
        elapsed
        scrubber(identifier: "media-player-scrubber")
        if let duration = playback.duration { remaining(duration) }
      }
      if playback.hasAudioTrack { mute }
    }
    // A button's glyph sits on its end cap's centre, 24 pt in.
    .padding(.leading, isAudio ? 2 : 16)
    .padding(.trailing, playback.hasAudioTrack ? 2 : 16)
    .frame(height: 48)
    .openCodeGlass(in: .capsule, tint: MediaFrame.controlCapsuleTint)
    .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: playback.hasAudioTrack)
    .haptic(.tap, trigger: taps)
    .haptic(.selection, trigger: mutes)
  }

  private func inline(cardWidth: CGFloat) -> some View {
    let isWide = cardWidth >= Self.remainingMinimumWidth
    return HStack(spacing: 8) {
      if isWide || !dynamicTypeSize.isAccessibilitySize { elapsed }
      scrubber(identifier: "inline-video-scrubber")
      if isWide, let duration = playback.duration { remaining(duration) }
    }
    .padding(.horizontal, 12)
    // 36 pt of glass inside the bar's 44 pt target.
    .background {
      Color.clear.frame(height: 36).openCodeGlass(in: .capsule, tint: MediaFrame.controlCapsuleTint)
    }
  }

  private var elapsed: MediaTimeLabel {
    MediaTimeLabel(
      text: MediaTimeFormat.duration(playback.currentTime),
      widest: MediaTimeFormat.duration(playback.duration ?? 0),
      opacity: 1.0, alignment: .leading
    )
  }

  private func remaining(_ duration: TimeInterval) -> MediaTimeLabel {
    MediaTimeLabel(
      text: MediaTimeFormat.remaining(elapsed: playback.currentTime, duration: duration),
      widest: MediaTimeFormat.remaining(elapsed: 0, duration: duration),
      opacity: 0.92, alignment: .trailing
    )
  }

  private func scrubber(identifier: String) -> MediaScrubber {
    MediaScrubber(
      fraction: playback.fraction,
      isInteractive: playback.duration != nil,
      isActive: playback.duration != nil,
      isDragging: playback.isScrubbing,
      colorScheme: .dark,
      contrast: contrast,
      reduceMotion: reduceMotion,
      accessibilityValue: MediaTimeFormat.position(elapsed: playback.currentTime, duration: playback.duration),
      height: 44,
      trackOpacity: playback.isScrubbing || contrast == .increased ? 0.38 : 0.24,
      fillOpacity: playback.isScrubbing || contrast == .increased ? 1 : 0.9,
      bufferedFraction: playback.bufferedFraction,
      bufferedOpacity: contrast == .increased ? 0.48 : 0.36,
      accessibilityLabel: isAudio ? "Audio position" : "Video position",
      accessibilityIdentifier: identifier,
      onBegin: { playback.beginScrub($0) },
      onChanged: { playback.updateScrub($0) },
      onEnded: { playback.endScrub($0) },
      onCancel: { playback.cancelScrub() },
      onTap: { playback.seek(toFraction: $0) },
      onAdjust: { playback.stepAccessibility(direction: $0) }
    )
  }

  private var mute: some View {
    Button {
      mutes += 1
      playback.toggleMute()
    } label: {
      MotionSwap(playback.isMuted) { muted in
        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
          .font(.system(size: 17, weight: .medium))
          .foregroundStyle(.white)
          // The waves are lighter than the speaker, so its ink sits left.
          .offset(x: muted ? 0 : 1.1)
      }
      .openCodeTapTarget()
    }
    .buttonStyle(.plain)
    .accessibilityLabel(playback.isMuted ? "Unmute" : "Mute")
    .accessibilityIdentifier("media-player-mute")
    .transition(.opacity)
  }
}

/// As wide as it will ever get, so the bar keeps its length as digits come
/// and go. The scrubber reads the position to VoiceOver.
///
/// Kept as a concrete `View` (and gated with `if let` at the `HStack` call
/// sites rather than a `@ViewBuilder` `some View` property) so
/// `SWIFT_ENABLE_OPAQUE_TYPE_ERASURE` never nests an erased label inside an
/// erased `Optional<DebugReplaceableView>`, which crashes SwiftUI with a
/// `DebugReplaceableViewStorage` cast failure when `duration` arrives.
private struct MediaTimeLabel: View {
  let text: String
  let widest: String
  let opacity: Double
  let alignment: Alignment
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    Text(widest)
      .hidden()
      .overlay(alignment: alignment) { Text(text).fixedSize() }
      .font(.caption.monospacedDigit())
      .foregroundStyle(.white.opacity(contrast == .increased ? 1 : opacity))
      .lineLimit(1)
      .fixedSize()
      .accessibilityHidden(true)
  }
}
