import AVFoundation
import Combine
import CoreImage
import ImageIO
import Dependencies
import SwiftUI
import UIKit

// MARK: - Backend

/// Where an inline video reads its bytes once the server has said what it can do.
nonisolated enum InlineVideoSource: Sendable {
  /// Range by range, as it plays.
  case stream(ViewerFile, URLRequest, AgentFileProbe)
  /// A copy in Caches, the same one the full-screen viewer opens.
  case file(URL)
}

/// What `InlineVideoPlayerController` asks of the server and AVFoundation.
/// Tests stand in for both.
nonisolated struct InlineVideoBackend: Sendable {
  struct Request: Sendable {
    var file: ViewerFile
    var server: OpenCodeServer
    var allowsStreaming = true
    /// The person saw how large it is and asked for it anyway.
    var isSizeConfirmed = false
  }

  typealias Progress = @Sendable (_ received: Int64, _ expected: Int64?) -> Void

  /// Throws `AgentFileError.exceededLimit` for one to ask about first.
  var open: @Sendable (Request, @escaping Progress) async throws -> InlineVideoSource
  /// The whole file, to save or share. Playback goes on beside it.
  var fetch: @Sendable (Request, @escaping Progress) async throws -> URL
  var makePlayer: @MainActor @Sendable (InlineVideoSource, OpenCodeServer) throws -> (AVPlayer, StreamingFileLoader?)

  static let live = Self(
    open: { try await openLive($0, progress: $1) },
    fetch: { try await fetchLive($0, progress: $1) },
    makePlayer: { source, server in
      switch source {
      case let .file(url):
        return (AVPlayer(url: url), nil)
      case let .stream(file, request, probe):
        let duration = VideoPosterLoader.remembered(file.reference, server: server, directory: file.directory)?.duration
        let loader = file.streamingLoader(
          request: request, server: server, probe: probe, mode: .playback, trustsMetadata: true, durationHint: duration
        )
        guard let asset = loader.makeAsset() else {
          loader.invalidate()
          throw AgentFileError.unreadable
        }
        return (AVPlayer(playerItem: AVPlayerItem(asset: asset)), loader)
      }
    }
  )

  @concurrent
  private static func openLive(_ request: Request, progress: @escaping Progress) async throws -> InlineVideoSource {
    @Dependency(\.openCodeClient) var client
    @Dependency(\.videoStreamCache) var cache
    let server = request.server
    // What a hash names never changes, so a copy of it is always current.
    if request.file.reference.movieBlob != nil, let copy = request.file.downloadedCopy(server: server) { return .file(copy) }
    let (expanded, direct) = try await request.file.resolveRequest(server: server, client: client)
    // Reuse a probe just completed by poster loading to save a full startup RTT;
    // `StreamingFileLoader` still sends `If-Range` on the first network read.
    let file: ViewerFile
    let read: URLRequest
    let probe: AgentFileProbe
    if request.allowsStreaming, cache.isEnabled,
       let fresh = VideoPosterLoader.freshProbe(expanded.reference, server: server, directory: expanded.directory) {
      (file, read, probe) = (expanded, direct, fresh)
    } else {
      (file, read, probe) = try await expanded.probeWithFallback(request: direct, server: server, client: client)
    }
    try Task.checkCancellation()
    if request.allowsStreaming, probe.supportsRanges {
      if let complete = file.completeStreamURL(server: server, probe: probe) { return .file(complete) }
      return .stream(file, read, probe)
    }
    let limit = request.isSizeConfirmed ? nil : AgentFileLoader.confirmationBytes
    let size = [file.reference.movieBlob?.byteCount, probe.size].compactMap { $0 }.max()
    if let limit, let size, size > limit { throw AgentFileError.exceededLimit(bytes: size) }
    return .file(try await file.download(server: server, maxBytes: limit) { received, expected in
      progress(received, expected ?? size)
    })
  }

  @concurrent
  private static func fetchLive(_ request: Request, progress: @escaping Progress) async throws -> URL {
    @Dependency(\.openCodeClient) var client
    let server = request.server
    if request.file.reference.movieBlob != nil, let copy = request.file.downloadedCopy(server: server) { return copy }
    let (file, direct) = try await request.file.resolveRequest(server: server, client: client)
    do {
      return try await file.download(server: server, maxBytes: nil, reuseStreamCache: true, progress: progress)
    } catch AgentFileError.notFound where file.reference.isRelativeForFallback {
      let found = try await file.probeWithFallback(request: direct, server: server, client: client)
      return try await found.file.download(server: server, maxBytes: nil, reuseStreamCache: true, progress: progress)
    }
  }
}

/// Cancels its task as it's let go, on whichever thread that happens.
nonisolated final class InlineVideoJob: Sendable {
  private let task: Task<Void, Never>
  init(_ task: Task<Void, Never>) { self.task = task }
  deinit { task.cancel() }
}

/// What's remembered of the last clips used, such as where each was left. A
/// session can name thousands; only the latest `limit` are kept.
nonisolated struct ClipMemory<Key: Hashable, Value> {
  static var limit: Int { 256 }
  private var clips = RecencyMap<Key, Value>()

  var count: Int { clips.count }

  /// Reading doesn't count as a use: a card reads while it draws.
  subscript(key: Key) -> Value? {
    get { clips.peek(key) }
    set {
      guard let newValue else {
        clips.remove(key)
        return
      }
      clips.set(newValue, forKey: key)
      while clips.count > Self.limit { clips.removeOldest() }
    }
  }

  mutating func removeValue(forKey key: Key) { clips.remove(key) }
}

/// A save or share that didn't work, for the alert.
nonisolated struct MediaSaveAlert: Equatable, Identifiable, Sendable {
  let id = UUID()
  let title: String
  /// Photos is turned off for OpenCode: offer Open Settings.
  let isPermissionDenied: Bool
}

// MARK: - Controller

/// Plays the transcript's videos where they are, one at a time: at most one
/// `AVPlayer` for the whole session list, however many videos it shows.
///
/// Every other card is a poster. Starting one records where the last was left
/// and frees its player; so does scrolling away from it, a moment later. Full
/// screen borrows the same player (`lendPlayback`) and gives it back
/// (`returnPlayback`), so the picture and sound never restart in between.
///
/// Cards read what they show by key, and only the active one reads
/// `observer`: a clip playing redraws no other card.
@MainActor @Observable
final class InlineVideoPlayerController {
  fileprivate static let shared = InlineVideoPlayerController()

  nonisolated static let errorMessage = "Couldn’t play video"
  /// Controls leave this long after they were last used, while it plays.
  static let autoHideDelay: Duration = .seconds(3)
  /// A clip scrolled away keeps its player this long, in case it comes back.
  static let releaseDelay: Duration = .seconds(3)

  nonisolated enum Phase: Equatable, Sendable {
    case idle
    /// Finding the file and what the server can do with it.
    case loading
    case downloading(received: Int64, expected: Int64?)
    /// Can't stream and is large: waits for another tap.
    case confirmLarge(Int64?)
    /// `observer` says the rest.
    case ready
    case failed(String)
  }

  /// A clip lent to the full-screen viewer, still playing if it was.
  nonisolated struct Handoff: Equatable, Sendable {
    let key: String
    let playback: FilePlayback
    /// The downloaded copy, for Share; nil while streaming.
    let localURL: URL?
    let poster: UIImage?
    let wasPlaying: Bool
  }

  /// What the active clip has under way, one of each at most.
  private enum Job { case opening, spinner, hiding, release, frame }

  /// Where a clip was left, and how it was playing.
  private struct Place: Equatable {
    var time: TimeInterval = 0
    var speed: MediaPlaybackSpeed = .normal
    var isLooping = false
  }

  /// What the active clip was opened from.
  private struct Clip {
    var file: AgentFileReference
    /// `file` where it was found, when that's somewhere else.
    var found: ViewerFile
    var server: OpenCodeServer
    var directory: String?
    var place = Place()
    /// Play it once it opens. Off once something paused it meanwhile.
    var wantsPlayback = true
    var isOnScreen = true
    /// Streaming failed once: it's being read whole.
    var didFallBack = false
  }

  // What cards show. `activeKey` is apart from `observer`, whose time moves
  // 30 times a second.
  private(set) var activeKey: String?
  private(set) var phase: Phase = .idle
  private(set) var controlsVisible = true
  private(set) var isLentToViewer = false
  /// Kept until the app quits: muting one clip mutes the next.
  private(set) var isMuted = false
  /// The frame the active clip was paused on.
  private(set) var pausedFrame: UIImage?
  private(set) var playback: FilePlayback?
  /// Opening has taken long enough to show a spinner, which then stays until it plays.
  private var isSlowToStart = false
  private var places = ClipMemory<String, Place>()
  private var allowedOutside = ClipMemory<String, Bool>()
  var savePhases: [String: MediaSavePhase] = [:]
  var pendingSaveError: MediaSaveAlert?

  let observer: MediaPlaybackObserver

  /// Paths the session's tools used, for a name that isn't where the reply
  /// says. Asked for only when a clip opens.
  @ObservationIgnored var fallbackPathsProvider: (@MainActor () -> [String])?

  @ObservationIgnored let backend: InlineVideoBackend
  @ObservationIgnored let clock: any Clock<Duration>
  @ObservationIgnored let haptics: HapticsClient
  @ObservationIgnored let mediaExport: MediaExportClient
  @ObservationIgnored private let audio: MediaPlaybackAudio
  @ObservationIgnored private let audioOwner: AudioSessionOwner
  @ObservationIgnored private let inlineAudio: InlineAudioPlayerClient
  @ObservationIgnored private let isAssistiveRunning: @MainActor () -> Bool
  @ObservationIgnored private var active: Clip?
  @ObservationIgnored private(set) var localURL: URL?
  @ObservationIgnored private var pausedFrameTime: TimeInterval?
  /// Reads the live decoded frame synchronously during inline↔fullscreen
  /// handoff so the opening/closing flight never flashes the 0:00 poster.
  @ObservationIgnored private var videoOutput: AVPlayerItemVideoOutput?
  @ObservationIgnored private var videoOrientation: CGImagePropertyOrientation = .up
  private static let snapshotContext = CIContext(options: [.cacheIntermediates: false])
  @ObservationIgnored private(set) var controlsChangedAt: TimeInterval = 0
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var visibleCards: [String: Set<UUID>] = [:]
  @ObservationIgnored private var lonePortraits = ClipMemory<String, Bool>()
  /// Letting one go cancels it.
  @ObservationIgnored private var jobs: [Job: InlineVideoJob] = [:]
  @ObservationIgnored var exportJobs: [String: InlineVideoJob] = [:]
  @ObservationIgnored private var notices = Set<AnyCancellable>()
  @ObservationIgnored private let memoryWarning = MemoryWarningObserver()

  init(
    backend: InlineVideoBackend = .live,
    audioOwner: AudioSessionOwner? = nil,
    audio: MediaPlaybackAudio? = nil,
    clock: (any Clock<Duration>)? = nil,
    notifications: NotificationCenter = .default,
    observesSystem: Bool = true,
    isAssistiveRunning: @escaping @MainActor () -> Bool = {
      UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }
  ) {
    @Dependency(\.audioSessionOwner) var defaultOwner
    @Dependency(\.mediaPlaybackAudio) var defaultAudio
    @Dependency(\.continuousClock) var defaultClock
    @Dependency(\.haptics) var haptics
    @Dependency(\.mediaExport) var mediaExport
    @Dependency(\.inlineAudioPlayer) var inlineAudio
    self.backend = backend
    self.audioOwner = audioOwner ?? defaultOwner
    self.audio = audio ?? defaultAudio
    let clock = clock ?? defaultClock
    self.clock = clock
    self.haptics = haptics
    self.mediaExport = mediaExport
    self.inlineAudio = inlineAudio
    self.isAssistiveRunning = isAssistiveRunning
    observer = MediaPlaybackObserver(clock: clock)
    observer.startPlayback = { [weak self] in self?.start($0) }
    observer.onPlayStateChanged = { [weak self] in self?.playStateChanged($0) }
    observer.onPlaybackActivity = { [weak self] in self?.noteActivity() }
    if observesSystem { observe(notifications) }
  }

  // What it holds cleans up as it's freed: the player pauses and gives up the
  // audio session, and every job is cancelled.
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  private func observe(_ center: NotificationCenter) {
    center.publisher(for: AVAudioSession.interruptionNotification).sink { @Sendable [weak self] notice in
      let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
      guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began else { return }
      Task { @MainActor [weak self] in self?.pause() }
    }
    .store(in: &notices)
    center.publisher(for: AVAudioSession.routeChangeNotification).sink { @Sendable [weak self] notice in
      let raw = notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
      guard raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable else { return }
      Task { @MainActor [weak self] in self?.pause() }
    }
    .store(in: &notices)
    center.publisher(for: UIApplication.didEnterBackgroundNotification).sink { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in self?.pause() }
    }
    .store(in: &notices)
    for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
      center.publisher(for: name).sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.noteActivity() }
      }
      .store(in: &notices)
    }
    memoryWarning.start(center: center) { [weak self] in
      Task { @MainActor [weak self] in self?.pauseAndRelease() }
    }
  }

  // MARK: What a card shows

  /// One file on one server, however a reply writes its path.
  nonisolated static func key(for file: AgentFileReference, server: OpenCodeServer, directory: String?) -> String {
    "\(server.persistenceID)|\(file.target(in: directory)?.absolutePath ?? file.path)"
  }

  func isActive(_ key: String) -> Bool { activeKey == key }

  func phase(for key: String) -> Phase { activeKey == key ? phase : .idle }

  /// The player to draw, while the clip is this card's and not full screen's.
  func player(for key: String) -> AVPlayer? {
    activeKey == key && !isLentToViewer ? playback?.player : nil
  }

  /// The frame it was paused on, in place of its poster.
  func pausedFrame(for key: String) -> UIImage? { activeKey == key ? pausedFrame : nil }

  /// What the circle in the middle holds.
  func glyph(for key: String) -> PlaybackGlyph.Phase {
    guard activeKey == key else { return .play }
    switch phase {
    case .idle: return .play
    case .loading: return isSlowToStart ? .buffering : .pause
    case let .downloading(received, expected):
      guard isSlowToStart else { return .pause }
      return .downloading(expected.flatMap { $0 > 0 ? Double(received) / Double($0) : nil })
    case .confirmLarge: return .download
    case .failed: return .replay
    case .ready: return isSlowToStart && observer.isBuffering ? .buffering : observer.glyph
    }
  }

  /// Its length is known, so the actions and the bar have something to act on.
  func showsTransport(for key: String) -> Bool {
    activeKey == key && phase == .ready && !isLentToViewer && observer.isItemReady
  }

  /// Everything drawn over the video, the circle included.
  func showsControls(for key: String) -> Bool {
    guard activeKey == key else { return true }
    return !isLentToViewer && (controlsVisible || phase != .ready)
  }

  /// When the controls last came or went, for their fade.
  func controlsFadeStart(for key: String) -> TimeInterval { activeKey == key ? controlsChangedAt : 0 }

  /// The viewer's flight is drawing this file.
  func isInFlight(_ file: AgentFileReference) -> Bool { MediaZoomSources.shared.isHidden([file.zoomSourceID]) }

  /// How large a file is when it can only be downloaded whole and is large
  /// enough to say so first. The size in view is the question; the tap answers.
  nonisolated static func sizeToConfirm(byteCount: Int64?, supportsRanges: Bool?) -> Int64? {
    guard supportsRanges == false, let byteCount, byteCount > AgentFileLoader.confirmationBytes else { return nil }
    return byteCount
  }

  // MARK: Outside the project

  /// The person asked to load this file though it's outside the session's
  /// folder, or in Low Data Mode.
  func isAllowed(_ key: String) -> Bool { allowedOutside[key] != nil }

  func allow(_ key: String) {
    haptics.play(.tap)
    if !isAllowed(key) { allowedOutside[key] = true }
  }

  // MARK: Pairs

  /// A portrait video already shown on a row of its own stays there: one named
  /// after it goes below, so nothing that's been read moves.
  func standsAlone(_ key: String) -> Bool { lonePortraits[key] != nil }

  func keepAlone(_ key: String) { lonePortraits[key] = true }

  // MARK: Playing

  /// The circle, or the video itself at rest: plays, pauses, replays, cancels
  /// or tries again. `isSizeShown` says the card already shows how large a
  /// download this is.
  func togglePlayPause(
    file: AgentFileReference, server: OpenCodeServer, directory: String?, resolved: ResolvedMedia? = nil, isSizeShown: Bool = false
  ) {
    let key = Self.key(for: file, server: server, directory: directory)
    haptics.play(.tap)
    if activeKey == key, !isLentToViewer {
      switch phase {
      case .loading, .downloading: return stopActive()
      case .ready: return observer.togglePlayPause()
      case .confirmLarge:
        guard let clip = active else { return }
        return open(clip, key: key, isSizeConfirmed: true)
      case .idle, .failed: break
      }
    }
    // One lent to full screen stops too: whoever tapped here isn't watching it
    // (another window may be), and there's only one player.
    stopActive()
    let reference = resolved?.reference ?? file
    let fallbacks = reference.isRelativeForFallback ? fallbackPathsProvider?() ?? [] : []
    let clip = Clip(
      file: file, found: ViewerFile(reference: reference, directory: directory, fallbackPaths: fallbacks),
      server: server, directory: directory, place: places[key] ?? Place()
    )
    open(clip, key: key, isSizeConfirmed: isSizeShown)
  }

  /// Pauses the active clip where it is: something else is starting, or the
  /// app is leaving. One lent to full screen is the viewer's to pause.
  func pause() {
    guard activeKey != nil, !isLentToViewer else { return }
    switch phase {
    case .loading: stopActive()
    // The person asked for the file: it arrives, and waits.
    case .downloading: active?.wantsPlayback = false
    case .ready: if observer.wantsPlayback { observer.pause() }
    case .idle, .confirmLarge, .failed: break
    }
  }

  /// Pauses it and lets the player go, keeping its place: the session is left,
  /// or memory is short.
  func pauseAndRelease() {
    guard activeKey != nil, !isLentToViewer else { return }
    stopActive()
  }

  func toggleMute() {
    haptics.play(.selection)
    isMuted.toggle()
    noteActivity()
    guard let playback, !isLentToViewer else { return }
    let player = playback.player
    guard !isMuted, observer.wantsPlayback, hasSound(player.currentItem) else {
      player.isMuted = isMuted
      return playback.setAudioActive(false)
    }
    // Heard only once the session is ours, so music fades instead of clashing.
    playback.setAudioActive(true) { [weak self, weak playback] in
      guard let self, let playback, !isLentToViewer else { return }
      playback.player.isMuted = isMuted
    }
  }

  func speed(for key: String) -> MediaPlaybackSpeed {
    activeKey == key && phase == .ready ? observer.playbackRate : places[key]?.speed ?? .normal
  }

  func setSpeed(_ speed: MediaPlaybackSpeed, for key: String) {
    haptics.play(.selection)
    if activeKey == key { active?.place.speed = speed }
    if activeKey == key, phase == .ready { observer.setRate(speed) }
    change(key) { $0.speed = speed }
  }

  func isLooping(_ key: String) -> Bool {
    activeKey == key && phase == .ready ? observer.isLooping : places[key]?.isLooping ?? false
  }

  func toggleLoop(for key: String) {
    haptics.play(.selection)
    let isLooping = !isLooping(key)
    if activeKey == key { active?.place.isLooping = isLooping }
    if activeKey == key, phase == .ready { observer.toggleLoop() }
    change(key) { $0.isLooping = isLooping }
  }

  // MARK: Opening

  private func open(_ clip: Clip, key: String, isSizeConfirmed: Bool) {
    generation &+= 1
    let generation = generation
    active = clip
    if activeKey != key { activeKey = key }
    phase = .loading
    jobs[.hiding] = nil
    controlsVisible = true
    controlsChangedAt = 0
    isSlowToStart = false
    jobs[.spinner] = InlineVideoJob(Task { [weak self, clock] in
      do { try await clock.sleep(for: MediaPlaybackObserver.spinnerDelay) } catch { return }
      guard let self, self.generation == generation else { return }
      isSlowToStart = true
    })
    let request = InlineVideoBackend.Request(
      file: clip.found, server: clip.server, allowsStreaming: !clip.didFallBack, isSizeConfirmed: isSizeConfirmed
    )
    jobs[.opening] = InlineVideoJob(Task { [weak self, backend] in
      do {
        let source = try await backend.open(request) { [weak self] received, expected in
          Task { @MainActor [weak self] in self?.downloaded(received, of: expected, generation: generation) }
        }
        try Task.checkCancellation()
        self?.opened(source, generation: generation)
      } catch is CancellationError {
        return
      } catch let AgentFileError.exceededLimit(bytes) {
        guard let self, self.generation == generation, !Task.isCancelled else { return }
        phase = .confirmLarge(bytes)
      } catch {
        guard let self, self.generation == generation, !Task.isCancelled else { return }
        AppLog.network.error("Inline video open failed: \(OpenCodeClient.logDescription(error))")
        fail()
      }
    })
  }

  private func downloaded(_ received: Int64, of expected: Int64?, generation: Int) {
    guard self.generation == generation else { return }
    switch phase {
    case .loading: break
    // Reports can overtake each other on the way here.
    case let .downloading(before, _) where received > before: break
    default: return
    }
    phase = .downloading(received: received, expected: expected)
  }

  private func opened(_ source: InlineVideoSource, generation: Int) {
    guard self.generation == generation, let clip = active else { return }
    // It downloaded while nobody watched: the copy is there for the next tap.
    guard clip.isOnScreen else { return stopActive() }
    let player: AVPlayer
    let loader: StreamingFileLoader?
    do {
      (player, loader) = try backend.makePlayer(source, clip.server)
    } catch {
      AppLog.network.error("Inline video player failed: \(OpenCodeClient.logDescription(error))")
      return fail()
    }
    switch source {
    case let .stream(file, _, _): active?.found = file
    case let .file(url):
      // A complete VideoStreamCache file is hash-named; leave localURL nil so
      // Share/Save clones it under its real filename via materialize().
      if url.deletingLastPathComponent().lastPathComponent != "VideoStreams" { localURL = url }
    }
    player.isMuted = isMuted
    player.defaultRate = clip.place.speed.rawValue
    player.actionAtItemEnd = clip.place.isLooping ? .none : .pause
    let playback = FilePlayback(
      player: player, loader: loader, audio: audio, autoplays: false, pausesInlineMedia: false, owner: audioOwner
    )
    adopt(playback)
    phase = .ready
    observer.attach(to: player, loader: loader)
    if clip.place.time > 0 { observer.seek(to: clip.place.time) }
    if clip.wantsPlayback { observer.play() }
    updateTimeObservation()
  }

  private func adopt(_ playback: FilePlayback) {
    playback.onReady = { [weak self, weak playback] in
      guard let self, let playback, self.playback === playback else { return }
      becameReady()
    }
    playback.onFailure = { [weak self, weak playback] error in
      guard let self, let playback, self.playback === playback else { return }
      playbackFailed(error)
    }
    playback.onSuperseded = { [weak self, weak playback] in
      guard let self, let playback, self.playback === playback else { return }
      // Full screen watches the player, and sees it pause.
      if isLentToViewer {
        playback.player.pause()
        playback.setAudioActive(false)
      } else {
        pause()
      }
    }
    self.playback = playback
    attachVideoOutput(to: playback.player.currentItem)
  }

  private func attachVideoOutput(to item: AVPlayerItem?) {
    guard let item else { return }
    if !(videoOutput.map { item.outputs.contains($0) } ?? false) {
      // Native pixel format avoids forcing a 33 MB 32BGRA conversion on 4K
      // 10-bit HEVC frames; CIImage handles native YCbCr/P010 buffers directly.
      let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
      output.suppressesPlayerRendering = false
      item.add(output)
      videoOutput = output
      videoOrientation = .up
    }
    // Tracks populate once the item becomes ready, so check on both calls.
    guard videoOrientation == .up,
          let track = item.tracks.first(where: { $0.assetTrack?.mediaType == .video })?.assetTrack
    else { return }
    let box = TrackTransformBox(track)
    Task { [weak self, weak item] in
      guard let transform = await box.preferredTransform(),
            let self, self.playback?.player.currentItem === item else { return }
      self.videoOrientation = Self.orientation(for: transform)
    }
  }

  private static func orientation(for transform: CGAffineTransform) -> CGImagePropertyOrientation {
    let angle = atan2(transform.b, transform.a)
    if abs(angle - .pi / 2) < 0.1 { return .right }
    if abs(angle + .pi / 2) < 0.1 { return .left }
    if abs(abs(angle) - .pi) < 0.1 { return .down }
    return .up
  }

  /// The frame currently rendered by `player`, or nil if none is buffered yet.
  /// Downscaled to `VideoPosterLoader.cardBucket` so expanding a 4K video never
  /// allocates a 33 MB `CGImage` on the main thread.
  private func snapshotCurrentFrame(of player: AVPlayer) -> UIImage? {
    guard let output = videoOutput, let item = player.currentItem, item.outputs.contains(output) else { return nil }
    let hostTime = output.itemTime(forHostTime: CACurrentMediaTime())
    let time = hostTime.isNumeric ? hostTime : item.currentTime()
    guard time.isNumeric, let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return nil }
    var image = CIImage(cvPixelBuffer: buffer)
    if videoOrientation != .up { image = image.oriented(videoOrientation) }
    let longEdge = max(image.extent.width, image.extent.height)
    let cap = CGFloat(VideoPosterLoader.cardBucket)
    if longEdge > cap, longEdge > 0 {
      let scale = cap / longEdge
      image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }
    guard let cg = Self.snapshotContext.createCGImage(image, from: image.extent.integral) else { return nil }
    return UIImage(cgImage: cg)
  }

  // MARK: Starting and stopping

  /// `observer`'s way to start: the audio session first, and only for a clip
  /// that's heard. A muted or silent one leaves the person's music alone.
  private func start(_ player: AVPlayer) {
    // Until it's ready there's no telling whether it has sound: `becameReady`
    // comes back here.
    guard let playback, playback.player === player, !isLentToViewer, player.currentItem?.status == .readyToPlay else { return }
    inlineAudio.pause()
    // A pause can come before an unmute has taken the audio session.
    if player.isMuted != isMuted { player.isMuted = isMuted }
    guard !isMuted, hasSound(player.currentItem) else { return audio.play(player) }
    playback.setAudioActive(true) { [weak self, weak playback] in
      guard let self, let playback, self.playback === playback, !isLentToViewer,
            observer.wantsPlayback, !observer.isScrubbing
      else { return }
      audio.play(playback.player)
    }
  }

  private func becameReady() {
    attachVideoOutput(to: playback?.player.currentItem)
    // A clip picked up where it was left starts once its seek lands (`observer`).
    guard let playback, !isLentToViewer, observer.wantsPlayback, !observer.isScrubbing, active?.place.time == 0 else { return }
    start(playback.player)
  }

  private func hasSound(_ item: AVPlayerItem?) -> Bool {
    guard let tracks = item?.tracks, !tracks.isEmpty else { return true }
    return tracks.contains { $0.assetTrack?.mediaType == .audio }
  }

  private func playStateChanged(_ isWanted: Bool) {
    guard let playback, !isLentToViewer else { return }
    let item = playback.player.currentItem
    if isWanted {
      active?.wantsPlayback = true
      // Started elsewhere, or handed back playing: `start` never ran.
      guard playback.player.timeControlStatus != .paused else { return }
      inlineAudio.pause()
      if !isMuted, hasSound(item) { playback.setAudioActive(true) }
    } else {
      // Whether to go on after streaming fails is what was asked before it did.
      if item?.status != .failed { active?.wantsPlayback = false }
      playback.setAudioActive(false)
      rememberPlace()
      captureFrame()
    }
  }

  /// A stream that breaks is read whole once, from where it was. Anything
  /// else, and a file that's gone or refused, says it couldn't play.
  private func playbackFailed(_ error: AgentFileError) {
    // The viewer watches `FilePlayback.failure` itself while it has it.
    guard !isLentToViewer, let playback, let key = activeKey, var clip = active else { return }
    guard playback.loader != nil, !clip.didFallBack, InlineAudioPlayerController.canFallbackFromStreaming(error) else { return fail() }
    AppLog.network.notice("Inline video stream failed: downloading it instead")
    rememberPlace()
    clip.didFallBack = true
    clip.place = places[key] ?? clip.place
    releasePlayback()
    open(clip, key: key, isSizeConfirmed: false)
  }

  private func fail() {
    generation &+= 1
    jobs = [:]
    releasePlayback()
    isSlowToStart = false
    controlsVisible = true
    controlsChangedAt = 0
    phase = .failed(Self.errorMessage)
  }

  /// Back to a poster, keeping its place and the frame it was left on.
  private func stopActive() {
    guard let key = activeKey else { return }
    generation &+= 1
    rememberPlace()
    if let clip = active, let pausedFrame, let time = places[key]?.time, time > 0,
       let frameTime = pausedFrameTime, abs(frameTime - time) < 0.5 {
      VideoPosterLoader.storePoster(
        pausedFrame, for: clip.found.reference, server: clip.server, directory: clip.directory, entityTag: nil
      )
    }
    jobs = [:]
    releasePlayback()
    active = nil
    pausedFrame = nil
    pausedFrameTime = nil
    isSlowToStart = false
    isLentToViewer = false
    controlsVisible = true
    controlsChangedAt = 0
    phase = .idle
    activeKey = nil
  }

  private func releasePlayback() {
    observer.detach()
    localURL = nil
    guard let playback else { return }
    playback.onReady = nil
    playback.onFailure = nil
    playback.onSuperseded = nil
    if let output = videoOutput {
      playback.player.currentItem?.remove(output)
      videoOutput = nil
    }
    videoOrientation = .up
    playback.player.pause()
    playback.setAudioActive(false)
    self.playback = nil
  }

  private func rememberPlace() {
    guard let key = activeKey, phase == .ready, let playback else { return }
    // The observer knows where a seek is heading, but stops counting while no
    // control shows the time.
    let time = observer.isObservingTime ? observer.currentTime : playback.player.currentTime().seconds
    let isWorthKeeping = time.isFinite && time > 0.5 && (observer.duration.map { time < $0 - 0.5 } ?? true)
    change(key) { $0.time = isWorthKeeping ? time : 0 }
  }

  private func change(_ key: String, _ body: (inout Place) -> Void) {
    let old = places[key] ?? Place()
    var place = old
    body(&place)
    guard place != old else { return }
    places[key] = place == Place() ? nil : place
  }

  /// Keeps the frame it stopped on: the card shows it once the player is gone.
  private func captureFrame() {
    guard let playback, let item = playback.player.currentItem, item.status == .readyToPlay,
          let time = VideoFrameCapture.sampleTime(item.currentTime(), duration: item.duration)
    else { return }
    if let pausedFrameTime, abs(pausedFrameTime - time.seconds) < 0.05 { return }
    let generator = AVAssetImageGenerator(asset: item.asset)
    generator.appliesPreferredTrackTransform = true
    generator.videoComposition = item.videoComposition
    generator.maximumSize = CGSize(width: VideoPosterLoader.cardBucket, height: VideoPosterLoader.cardBucket)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
    let box = FrameGeneratorBox(generator)
    jobs[.frame] = InlineVideoJob(Task { [weak self, weak playback] in
      guard let image = await box.image(at: time), !Task.isCancelled,
            let self, let playback, self.playback === playback
      else { return }
      pausedFrame = image
      pausedFrameTime = time.seconds
    })
  }

  // MARK: Controls

  /// A tap on the video while it's active.
  func toggleControls() {
    guard phase == .ready, !isLentToViewer else { return }
    if controlsVisible, canHideControls {
      jobs[.hiding] = nil
      setControlsVisible(false)
    } else {
      setControlsVisible(true)
      noteActivity()
    }
  }

  /// Something was used, or what the clip is doing changed: the wait to hide
  /// the controls starts over.
  func noteActivity() {
    jobs[.hiding] = nil
    guard activeKey != nil, phase == .ready, !isLentToViewer else { return }
    guard canHideControls else { return setControlsVisible(true) }
    if observer.isPlaying {
      jobs[.spinner] = nil
      if isSlowToStart { isSlowToStart = false }
    }
    // A short stall leaves them as they are; one that shows a spinner brings them back.
    let isStalled = observer.isBuffering
    guard isStalled || controlsVisible else { return }
    let delay = isStalled ? MediaPlaybackObserver.spinnerDelay : Self.autoHideDelay
    jobs[.hiding] = InlineVideoJob(Task { [weak self, clock] in
      do { try await clock.sleep(for: delay) } catch { return }
      guard let self, !Task.isCancelled, phase == .ready, !isLentToViewer else { return }
      if observer.isBuffering {
        setControlsVisible(true)
      } else if !isStalled, canHideControls {
        setControlsVisible(false)
      }
    })
  }

  private var canHideControls: Bool {
    guard observer.isPlaying || observer.isBuffering, !observer.isScrubbing, !isAssistiveRunning() else { return false }
    #if DEBUG
    // UI tests reach for a control longer than it stays.
    if Self.pinsControls { return false }
    #endif
    return activeKey.map { !savePhase(for: $0).isBusy } ?? false
  }

  #if DEBUG
  private static let pinsControls = ProcessInfo.processInfo.arguments.contains("-lab-pin-video-controls")
  #endif

  private func setControlsVisible(_ isVisible: Bool) {
    guard controlsVisible != isVisible else { return }
    controlsChangedAt = Date.timeIntervalSinceReferenceDate
    controlsVisible = isVisible
    updateTimeObservation()
  }

  /// The clock costs a redraw 30 times a second, so it runs only in view.
  private func updateTimeObservation() {
    observer.isObservingTime = controlsVisible && !isLentToViewer
  }

  // MARK: On and off screen

  /// `card` came into or left what the reader sees. The same file may be named
  /// twice: it's on screen while any of its cards is.
  func setCardVisible(_ isVisible: Bool, for key: String, card: UUID = InlineVideoPlayerController.onlyCard) {
    var cards = visibleCards[key] ?? []
    if isVisible { cards.insert(card) } else { cards.remove(card) }
    visibleCards[key] = cards.isEmpty ? nil : cards
    guard activeKey == key, active?.isOnScreen != !cards.isEmpty else { return }
    active?.isOnScreen = !cards.isEmpty
    guard !isLentToViewer else { return }
    if cards.isEmpty { leftScreen() } else { jobs[.release] = nil }
  }

  nonisolated static let onlyCard = UUID()

  private func leftScreen() {
    switch phase {
    case .loading: stopActive()
    case .downloading: active?.wantsPlayback = false
    case .ready:
      if observer.wantsPlayback { observer.pause() } else { captureFrame() }
      releaseSoon()
    case .idle, .confirmLarge, .failed: break
    }
  }

  private func releaseSoon() {
    jobs[.release] = InlineVideoJob(Task { [weak self, clock] in
      do { try await clock.sleep(for: Self.releaseDelay) } catch { return }
      guard let self, !Task.isCancelled, !isLentToViewer else { return }
      stopActive()
    })
  }

  // MARK: Full screen

  /// Hands the player to the full-screen viewer as it is: position, speed,
  /// sound and buffer come with it. Nil when this file isn't the one open
  /// here; whatever is then stops, as the viewer makes a player of its own.
  func lendPlayback(for file: AgentFileReference, server: OpenCodeServer, directory: String?) -> Handoff? {
    guard !isLentToViewer else { return nil }
    guard let key = activeKey, let clip = active, let playback, phase == .ready, playback.failure == nil,
          [clip.file, clip.found.reference].contains(where: { Self.key(for: $0, server: clip.server, directory: clip.directory)
            == Self.key(for: file, server: server, directory: directory) })
    else {
      stopActive()
      return nil
    }
    let wasPlaying = observer.isPlaying || observer.wantsPlayback
    playback.player.isMuted = isMuted
    rememberPlace()
    let liveFrame = snapshotCurrentFrame(of: playback.player)
    if let liveFrame {
      pausedFrame = liveFrame
      pausedFrameTime = playback.player.currentTime().seconds
    }
    let poster = liveFrame ?? (wasPlaying ? nil : pausedFrame)
    isLentToViewer = true
    jobs[.hiding] = nil
    jobs[.release] = nil
    updateTimeObservation()
    observer.detach()
    return Handoff(
      key: key, playback: playback, localURL: localURL,
      poster: poster ?? VideoPosterLoader.cached(clip.found.reference, server: clip.server, directory: clip.directory)?.image,
      wasPlaying: wasPlaying
    )
  }

  /// Takes the player back as the viewer leaves it: still playing if the card
  /// is there to land on, otherwise paused with its place kept. `frame`, the
  /// picture the viewer left on, covers the moment before the card draws.
  func returnPlayback(_ handoff: Handoff, stillSelected: Bool, frame: UIImage? = nil) {
    guard activeKey == handoff.key, isLentToViewer, playback === handoff.playback else {
      // Another clip took its place meanwhile: nobody else will stop it.
      if playback !== handoff.playback {
        handoff.playback.player.pause()
        handoff.playback.setAudioActive(false)
      }
      return
    }
    isLentToViewer = false
    let player = handoff.playback.player
    if isMuted != player.isMuted { isMuted = player.isMuted }
    if let frame = frame ?? snapshotCurrentFrame(of: player) {
      pausedFrame = frame
      pausedFrameTime = player.currentTime().seconds
    }
    adopt(handoff.playback)
    controlsVisible = true
    controlsChangedAt = 0
    observer.attach(to: player, loader: handoff.playback.loader)
    updateTimeObservation()
    active?.place.speed = observer.playbackRate
    active?.place.isLooping = observer.isLooping
    change(handoff.key) {
      $0.speed = observer.playbackRate
      $0.isLooping = observer.isLooping
    }
    if let failure = handoff.playback.failure { return playbackFailed(failure) }
    if isMuted || !observer.wantsPlayback { handoff.playback.setAudioActive(false) }
    if !observer.wantsPlayback {
      rememberPlace()
      captureFrame()
    }
    if stillSelected, active?.isOnScreen == true { noteActivity() } else { leftScreen() }
  }
}

/// Owns one `AVAssetImageGenerator` exclusively after configuration on the main
/// actor, so `image(at:)` runs on AVFoundation's queue and cancels promptly
/// without tripping Swift 6 region isolation on `AVPlayerItem.asset`.
private nonisolated final class FrameGeneratorBox: @unchecked Sendable {
  private let generator: AVAssetImageGenerator
  init(_ generator: AVAssetImageGenerator) { self.generator = generator }

  func image(at time: CMTime) async -> UIImage? {
    await withTaskCancellationHandler {
      guard let cg = try? await generator.image(at: time).image else { return nil }
      return UIImage(cgImage: cg)
    } onCancel: {
      generator.cancelAllCGImageGeneration()
    }
  }
}

private nonisolated final class TrackTransformBox: @unchecked Sendable {
  private let track: AVAssetTrack
  init(_ track: AVAssetTrack) { self.track = track }
  func preferredTransform() async -> CGAffineTransform? { try? await track.load(.preferredTransform) }
}

// MARK: - Dependency registration & environment

nonisolated struct InlineVideoPlayerClient: Sendable {
  var controller: @MainActor @Sendable () -> InlineVideoPlayerController
  var pause: @MainActor @Sendable () -> Void = {}
}

nonisolated extension InlineVideoPlayerClient: DependencyKey {
  static let liveValue = Self(
    controller: { InlineVideoPlayerController.shared },
    pause: { InlineVideoPlayerController.shared.pause() }
  )
  static let testValue = Self(
    controller: { InlineVideoPlayerController(observesSystem: false) },
    pause: {}
  )
}

nonisolated extension DependencyValues {
  var inlineVideoPlayer: InlineVideoPlayerClient {
    get { self[InlineVideoPlayerClient.self] }
    set { self[InlineVideoPlayerClient.self] = newValue }
  }
}

extension EnvironmentValues {
  /// The transcript's one video player, for `InlineVideoCard`.
  @Entry var inlineVideoPlayer: InlineVideoPlayerController? = nil
}
