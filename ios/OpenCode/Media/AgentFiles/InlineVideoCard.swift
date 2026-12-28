import AVFoundation
import SwiftUI
import UIKit

/// One video a reply names, and what's been found out about it.
nonisolated struct InlineVideoItem: Equatable, Identifiable, Sendable {
  var file: AgentFileReference
  var resolved: ResolvedMedia? = nil
  var id: String { file.id }
}

/// The size a card gives its video, in the column it's offered.
nonisolated enum InlineVideoFrame {
  /// A video the person sent, beside their words rather than across the page.
  static let sentMaxWidth: CGFloat = 280
  static let sentMaxHeight: CGFloat = 320
  /// Where nothing says how wide the column is.
  static let fallbackColumn: CGFloat = 360

  static func size(aspect: CGFloat, column: CGFloat, isUserSent: Bool) -> CGSize {
    guard isUserSent else { return InlineVideoLayout.size(aspect: aspect, column: column) }
    guard column.isFinite, column > 0 else { return .zero }
    let shape = aspect.isFinite && aspect > 0 ? aspect : InlineVideoLayout.fallbackAspect
    let widest = min(column, sentMaxWidth)
    let width = min(widest, sentMaxHeight * shape)
    return CGSize(
      width: min(widest, max(width, InlineVideoLayout.minWidth)).rounded(),
      height: min(max(width / shape, InlineVideoLayout.minHeight), sentMaxHeight).rounded()
    )
  }

  /// Extreme shapes are fitted on black; everything else fills its frame, as
  /// does a video the person sent, which they know.
  static func fits(aspect: CGFloat, in size: CGSize, isExact: Bool, isUserSent: Bool) -> Bool {
    guard isExact else { return true }
    return !isUserSent && !InlineVideoLayout.shouldCropToFill(aspect: aspect, fitted: size)
  }
}

// MARK: - Card

/// A video in the transcript: its poster until it's played, then the video
/// itself with its controls, at the same size throughout.
///
/// It takes no room until its shape is known, then enters once at that size.
/// The player lives in `InlineVideoPlayerController`; at rest a card is an
/// image view and one glass circle, so a session can hold a thousand.
struct InlineVideoCard: View {
  let file: AgentFileReference
  let server: OpenCodeServer
  let directory: String?
  let controller: InlineVideoPlayerController
  var resolved: ResolvedMedia? = nil
  var isUserSent: Bool = false
  var userCorners: UserSurfaceCorners? = nil
  /// The exact size to take, when what's around it has decided.
  var fixedSize: CGSize? = nil
  var onOpenFullscreen: (AgentFileReference) -> Void
  /// It's proposed its exact size (`InlineVideoPairLayout`).
  var fillsProposal = false

  @State private var loaded: Loaded?
  /// Nil until the list says where the card is.
  @State private var isNear: Bool?
  /// Bumped by a tap to load that found nothing the first time.
  @State private var attempt = 0
  /// The shape it entered with. A better answer waits for the next visit, so
  /// nothing already on screen changes height.
  @State private var pinned: PinnedShape?
  @State private var place = Place()
  @State private var row = AgentImageRowAnchor()

  /// What a poster read learned, for the file it was read for: a reused cell
  /// never shows another video's.
  private struct Loaded {
    var key: String
    var result: VideoPosterResult?
    /// When the picture arrived, for its fade; 0 when it was already there.
    var arrivedAt: TimeInterval = 0
  }

  private struct Shape: Equatable {
    var aspect: CGFloat
    /// False for a stand-in, until the video says otherwise.
    var isExact = true
  }

  private struct PinnedShape: Equatable {
    var key: String
    var shape: Shape
  }

  /// Where the card is, for callbacks: never drawn from.
  private final class Place {
    let card = UUID()
    var isVisible = false
    var size = CGSize.zero
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  }

  private enum Content {
    /// Nothing drawn: its shape isn't known yet.
    case held
    case tapToLoad(isLoading: Bool)
    case notFound
    case video(Shape)

    var shape: Shape? { if case let .video(shape) = self { shape } else { nil } }
  }

  private nonisolated struct PosterRequest: Equatable {
    var key: String
    var isNear: Bool
    var isAllowed: Bool
    var tag: String?
    var attempt: Int
  }

  private var key: String { InlineVideoPlayerController.key(for: file, server: server, directory: directory) }
  /// The file where it was found, which its pixels and shape are kept under.
  private var media: AgentFileReference { resolved?.reference ?? file }

  var body: some View {
    let key = key
    let read = loaded?.key == key ? loaded : nil
    let facts = facts(read?.result)
    let shape = pinned.flatMap { $0.key == key ? $0.shape : nil }
    let content = shape.map(Content.video) ?? content(facts, after: read, for: key)
    Group {
      switch content {
      case .held:
        Color.clear.frame(height: 0)
      case let .tapToLoad(isLoading):
        tapToLoad(isLoading: isLoading, key: key)
      case .notFound:
        AgentImageStatusCard(file: file, status: .notFound)
      case let .video(shape):
        InlineVideoFrameLayout(aspect: shape.aspect, isUserSent: isUserSent, fixedSize: fixedSize, fillsProposal: fillsProposal) {
          GeometryReader { proxy in
            face(shape, facts: facts, size: proxy.size, key: key)
          }
        }
        // A stand-in gives way to the video's own shape when that's read.
        .onChange(of: PinnedShape(key: key, shape: shape), initial: true) { _, new in
          if new.shape.isExact, pinned?.key != key { pinned = new }
        }
      }
    }
    .frame(maxWidth: isSizedByParent ? nil : .infinity, alignment: isUserSent ? .trailing : .leading)
    .onGeometryChange(for: CGSize.self, of: { $0.size }) { place.size = $0 }
    .background { AgentImageRowAnchor.Placement(anchor: row) }
    .onMediaVisibilityChange { isVisible, isNear in moved(isVisible: isVisible, isNear: isNear, key: key) }
    .onChange(of: key) { old, new in
      controller.setCardVisible(false, for: old, card: place.card)
      controller.setCardVisible(place.isVisible, for: new, card: place.card)
    }
    .task(id: PosterRequest(
      key: key, isNear: isNear ?? false, isAllowed: controller.isAllowed(key), tag: resolved?.entityTag, attempt: attempt
    )) { await loadPoster(key) }
  }

  private var isSizedByParent: Bool { fixedSize != nil || fillsProposal }

  // MARK: What's known

  /// The reply's own check first, then what a read here learned, then what's
  /// remembered from before.
  private func facts(_ read: VideoPosterResult?) -> VideoPosterResult {
    let known = VideoPosterLoader.cached(media, server: server, directory: directory)
    var facts = VideoPosterResult()
    facts.image = isNear == false ? nil : read?.image ?? known?.image
    facts.size = resolved?.pixelSize ?? read?.size ?? known?.size
    facts.duration = resolved?.duration ?? read?.duration ?? known?.duration
    facts.isPlayable = resolved?.isPlayable ?? read?.isPlayable ?? known?.isPlayable
    facts.byteCount = resolved?.byteCount ?? read?.byteCount ?? known?.byteCount
    facts.supportsRanges = resolved?.supportsRanges ?? read?.supportsRanges ?? known?.supportsRanges
    facts.isMissing = read?.isMissing ?? false
    return facts
  }

  private func content(_ facts: VideoPosterResult, after read: Loaded?, for key: String) -> Content {
    let isAllowed = controller.isAllowed(key)
    guard isAllowed || VideoPosterLoader.isReadable(media, directory: directory) else { return .tapToLoad(isLoading: false) }
    if facts.isMissing { return isAllowed ? .notFound : .held }
    if facts.isPlayable == false, !isAllowed, !isUserSent { return .held }
    if let size = facts.size, size.width > 0, size.height > 0 { return .video(Shape(aspect: size.width / size.height)) }
    let standIn = Shape(aspect: InlineVideoLayout.fallbackAspect, isExact: false)
    if isSizedByParent || isUserSent || VideoPosterLoader.isOutOfReach(byteCount: facts.byteCount, supportsRanges: facts.supportsRanges) {
      return .video(standIn)
    }
    // It's there, and has no frame to give: it still plays.
    if let read, resolved != nil || read.result != nil { return .video(standIn) }
    if isAllowed { return .tapToLoad(isLoading: read == nil) }
    return VideoPosterLoader.isDeferred ? .tapToLoad(isLoading: false) : .held
  }

  private func moved(isVisible: Bool, isNear: Bool, key: String) {
    place.isVisible = isVisible
    if self.isNear != isNear { self.isNear = isNear }
    controller.setCardVisible(isVisible, for: key, card: place.card)
    if isVisible, loaded?.key != key { VideoPosterLoader.bringForward(media, server: server, directory: directory) }
  }

  private func loadPoster(_ key: String) async {
    guard isNear == true else {
      if isNear == false, loaded?.result?.image != nil { loaded?.result?.image = nil }
      return
    }
    let isAllowed = controller.isAllowed(key)
    guard isAllowed || VideoPosterLoader.isReadable(media, directory: directory) else { return }
    let wasThere = VideoPosterLoader.cached(media, server: server, directory: directory)?.image != nil
    let result = await VideoPosterLoader.load(
      file, server: server, directory: directory, resolved: resolved, isVisible: place.isVisible, allowOutside: isAllowed
    )
    guard !Task.isCancelled else { return }
    // A read that failed takes nothing back.
    if result == nil, loaded?.key == key, pinned?.key == key { return }
    let next = Loaded(key: key, result: result, arrivedAt: wasThere ? 0 : Date.timeIntervalSinceReferenceDate)
    if pinned?.key != key, !isSizedByParent, let shape = content(facts(result), after: next, for: key).shape {
      // The row is about to grow: whoever reads below it stays on their line.
      let size = InlineVideoFrame.size(aspect: shape.aspect, column: place.size.width, isUserSent: isUserSent)
      if abs(size.height - place.size.height) > 0.5 { row.revised(delta: size.height - place.size.height) }
    }
    loaded = next
  }

  private func face(_ shape: Shape, facts: VideoPosterResult, size: CGSize, key: String) -> some View {
    let radius = MediaFrame.cornerRadius
    return InlineVideoFace(
      file: file, media: media, server: server, directory: directory, controller: controller, resolved: resolved,
      key: key, facts: facts, arrivedAt: loaded?.key == key ? loaded?.arrivedAt ?? 0 : 0, isFar: isNear == false, size: size,
      fits: InlineVideoFrame.fits(aspect: shape.aspect, in: size, isExact: shape.isExact, isUserSent: isUserSent),
      outline: (userCorners ?? .round).shape(radius: radius), radius: radius,
      onOpenFullscreen: onOpenFullscreen
    )
  }

  // MARK: Tap to load

  private func tapToLoad(isLoading: Bool, key: String) -> some View {
    Button {
      if controller.isAllowed(key) {
        loaded = nil
        attempt += 1
      } else {
        controller.allow(key)
      }
    } label: {
      AgentImageStatusCard(file: file, status: .outside)
        .overlay(alignment: .trailing) {
          if isLoading {
            ProgressView().controlSize(.small).padding(.trailing, TranscriptMetrics.standard).accessibilityHidden(true)
          }
        }
    }
    .buttonStyle(.plain)
    .disabled(isLoading)
    .accessibilityLabel(file.name)
    .accessibilityValue(isLoading ? "Loading" : AgentImagePlan.outsideAccessibilityValue(for: file, in: directory))
    .accessibilityHint("Loads the video")
    .accessibilityIdentifier("agent-video-outside")
  }
}

/// Gives a card's video its exact size from the width it's offered, in the
/// same pass that asks: the list measures rows once.
private struct InlineVideoFrameLayout: Layout {
  let aspect: CGFloat
  let isUserSent: Bool
  let fixedSize: CGSize?
  let fillsProposal: Bool

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    if let fixedSize { return fixedSize }
    if fillsProposal, let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite {
      return CGSize(width: width, height: height)
    }
    let offered = proposal.width ?? InlineVideoFrame.fallbackColumn
    return InlineVideoFrame.size(
      aspect: aspect, column: offered.isFinite ? offered : InlineVideoFrame.fallbackColumn, isUserSent: isUserSent
    )
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
  }
}

// MARK: - Face

/// The card once it has a size: pixels, the video as one big button, and the
/// controls. A view of its own, so what the player does redraws only this.
private struct InlineVideoFace: View {
  let file: AgentFileReference
  let media: AgentFileReference
  let server: OpenCodeServer
  let directory: String?
  let controller: InlineVideoPlayerController
  let resolved: ResolvedMedia?
  let key: String
  let facts: VideoPosterResult
  let arrivedAt: TimeInterval
  /// Far from the screen, only the cache keeps pixels.
  let isFar: Bool
  let size: CGSize
  let fits: Bool
  let outline: UnevenRoundedRectangle
  let radius: CGFloat
  let onOpenFullscreen: (AgentFileReference) -> Void

  var body: some View {
    let player = controller.player(for: key)
    let isInFlight = controller.isInFlight(file)
    // Keep `.contextMenu` and `.transcriptDragSource` strictly on the video
    // surface so a slow press-and-scrub or button hold never opens the menu.
    // Never fade an ancestor of `MediaThumbnail` (`MediaZoomSources.isShown`
    // skips transparent ancestors); hide only the overlay controls in flight.
    ZStack {
      InlineVideoPixels(
        zoomID: file.zoomSourceID,
        poster: poster,
        arrivedAt: arrivedAt,
        player: player,
        isInFlight: isInFlight,
        fits: fits, outline: outline, radius: radius
      )
      surface
    }
    .frame(width: size.width, height: size.height)
    .contentShape(.contextMenuPreview, outline)
    .transcriptDragSource(
      .agentFile(file: media, server: server, directory: directory, cachedImage: facts.image), cornerRadius: radius
    )
    .contextMenu {
      InlineVideoMenu(
        key: key, controller: controller,
        path: file.movieBlob == nil ? media.target(in: directory)?.absolutePath ?? media.path : nil,
        play: play, openFullscreen: openFullscreen, save: save,
        share: { controller.share(file: file, server: server, directory: directory, resolved: resolved) }
      )
    }
    .overlay {
      InlineVideoControls(
        file: file, key: key, facts: facts, size: size, controller: controller,
        play: play, save: save, openFullscreen: openFullscreen
      )
      .opacity(isInFlight ? 0 : 1)
      .allowsHitTesting(!isInFlight)
      .accessibilityHidden(isInFlight)
    }
    .accessibilityElement(children: .contain)
  }

  /// The frame it's paused on; at rest the cache's, which is the frame it was
  /// last left on, before the one read when it came near.
  private var poster: UIImage? {
    if let frame = controller.pausedFrame(for: key) { return frame }
    guard !isFar else { return nil }
    return VideoPosterLoader.cached(media, server: server, directory: directory)?.image ?? facts.image
  }

  /// The video itself: a tap plays it, and once it plays shows or hides the
  /// controls. While it loads only the circle cancels, so a second tap in the
  /// wrong place never does.
  private var surface: some View {
    Button {
      switch controller.phase(for: key) {
      case .idle, .confirmLarge, .failed: play()
      case .ready: controller.toggleControls()
      case .loading, .downloading: break
      }
    } label: {
      Color.clear.contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(file.name)
    .accessibilityValue(facts.duration.map { "Video, \(MediaTimeFormat.duration($0))" } ?? "Video")
    .accessibilityAction(named: "Open Full Screen") { openFullscreen() }
    .accessibilityIdentifier("inline-video-card")
  }

  private func play() {
    controller.togglePlayPause(
      file: file, server: server, directory: directory, resolved: resolved,
      isSizeShown: InlineVideoPlayerController.sizeToConfirm(byteCount: facts.byteCount, supportsRanges: facts.supportsRanges) != nil
    )
  }

  private func save() { controller.saveToPhotos(file: file, server: server, directory: directory, resolved: resolved) }

  private func openFullscreen() { onOpenFullscreen(file) }
}

// MARK: - Pixels

/// The poster, and over it the player while there is one: no card at rest has
/// a video layer. Only this is clipped, never the glass over it.
private struct InlineVideoPixels: View {
  let zoomID: String
  let poster: UIImage?
  let arrivedAt: TimeInterval
  let player: AVPlayer?
  let isInFlight: Bool
  let fits: Bool
  let outline: UnevenRoundedRectangle
  let radius: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// Bars beside a fitted picture are black; a card still waiting for its
  /// picture is a quiet tile like any other.
  private var isBlack: Bool { fits && (poster != nil || player != nil) }

  var body: some View {
    ZStack {
      isBlack ? Color.black : Color(.secondarySystemBackground)
      if let poster {
        PerFrameFade(start: arrivedAt, duration: Motion.dim.curve(reduceMotion: reduceMotion).duration) { opacity in
          MediaThumbnail(image: poster, ids: [zoomID], fits: fits, cornerRadius: fits ? 0 : radius)
            .opacity(opacity)
        }
      } else {
        Color.clear.mediaZoomSource(id: zoomID, cornerRadius: radius)
      }
      if let player {
        VideoSurfaceView(
          player: player, poster: poster, videoGravity: fits ? .resizeAspect : .resizeAspectFill,
          backgroundColor: isBlack ? .black : .secondarySystemBackground, isHiddenForFlight: isInFlight
        )
      }
    }
    .clipShape(outline)
    .overlay { outline.strokeBorder(MediaFrame.hairline, lineWidth: MediaFrame.hairlineWidth) }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

// MARK: - Controls

/// What's drawn over the video, coming and going together. The circle keeps
/// its place through every state; the length sits in the corner until there's
/// a bar to show it.
private struct InlineVideoControls: View {
  let file: AgentFileReference
  let key: String
  let facts: VideoPosterResult
  let size: CGSize
  let controller: InlineVideoPlayerController
  let play: () -> Void
  let save: () -> Void
  let openFullscreen: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let isShown = controller.showsControls(for: key)
    PerFrameFade(
      start: controller.controlsFadeStart(for: key),
      duration: Motion.swap.curve(isShown ? .enter : .exit, reduceMotion: reduceMotion).duration
    ) { progress in
      InlineVideoControlLayers(
        file: file, key: key, facts: facts, size: size, controller: controller,
        play: play, save: save, openFullscreen: openFullscreen
      )
      .opacity(isShown ? progress : 1 - progress)
    }
    .allowsHitTesting(isShown)
    .accessibilityHidden(!isShown)
    .environment(\.colorScheme, .dark)
  }

}

/// The controls themselves, whatever their fade is doing.
private struct InlineVideoControlLayers: View {
  let file: AgentFileReference
  let key: String
  let facts: VideoPosterResult
  let size: CGSize
  let controller: InlineVideoPlayerController
  let play: () -> Void
  let save: () -> Void
  let openFullscreen: () -> Void

  /// The glass's distance from the edges. Its 44 pt targets reach 4 pt past
  /// the 36 pt glass, above and below.
  private var inset: CGFloat { size.width >= 480 ? 12 : 8 }
  private var targetOverhang: CGFloat { 4 }

  var body: some View {
    ZStack {
      circle
      if controller.showsTransport(for: key) {
        InlineVideoActions(key: key, controller: controller, save: save, openFullscreen: openFullscreen)
          .padding(.trailing, inset)
          .padding(.top, inset - targetOverhang)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        MediaTransportBar(playback: controller.observer, style: .inline(cardWidth: size.width))
          .padding(.horizontal, inset)
          .padding(.bottom, inset - targetOverhang)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      } else if let text = pillText {
        MediaDurationPill(text: text)
          .padding(inset)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
          .accessibilityHidden(true)
      }
    }
  }

  private var glyph: PlaybackGlyph.Phase {
    sizeToConfirm != nil && controller.phase(for: key) == .idle ? .download : controller.glyph(for: key)
  }

  private var sizeToConfirm: Int64? {
    InlineVideoPlayerController.sizeToConfirm(byteCount: facts.byteCount, supportsRanges: facts.supportsRanges)
  }

  private var circle: some View {
    Button(action: play) {
      PlaybackGlyph(phase: glyph, style: .inline)
        .openCodeGlassCircle(PlaybackGlyph.Style.inline.circle, tint: MediaFrame.controlCircleTint)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(circleLabel)
    .accessibilityValue(circleValue)
    .accessibilityIdentifier("inline-video-play")
  }

  private var circleLabel: String {
    switch glyph {
    case .play, .replay: "Play \(file.name)"
    case .download: "Download \(file.name)"
    case .downloading: "Cancel Download"
    case .pause, .buffering: "Pause \(file.name)"
    }
  }

  private var circleValue: String {
    switch controller.phase(for: key) {
    case .idle, .confirmLarge, .failed: return pillText ?? ""
    case .loading: return "Loading"
    case .downloading: return pillText ?? "Loading"
    case .ready:
      if controller.observer.showsBufferingSpinner { return "Loading" }
      // Read only while it stands still: playing, it would redraw this 30 times a second.
      guard controller.observer.phase == .paused else { return "" }
      return "Paused, " + MediaTimeFormat.position(elapsed: controller.observer.currentTime, duration: controller.observer.duration)
    }
  }

  private var pillText: String? {
    // Saving from the menu has no button to show it on.
    switch controller.savePhase(for: key) {
    case .downloading, .saving: return "Saving…"
    case .saved: return "Saved"
    case .idle, .failed: break
    }
    switch controller.phase(for: key) {
    case let .failed(message): return message
    case let .downloading(received, expected): return InlineVideoText.progress(received: received, expected: expected)
    case let .confirmLarge(bytes): return (bytes ?? facts.byteCount).map(InlineVideoText.size)
    case .idle, .loading, .ready: return sizeToConfirm.map(InlineVideoText.size) ?? facts.duration.map(MediaTimeFormat.duration)
    }
  }
}

nonisolated enum InlineVideoText {
  /// “312 MB”.
  static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

  /// “12 of 48 MB”, in the whole's unit; just what's arrived when that isn't known.
  static func progress(received: Int64, expected: Int64?) -> String {
    guard let expected, expected > 0 else { return size(received) }
    let isGigabytes = expected >= 1_000_000_000
    guard isGigabytes || expected >= 1_000_000 else { return size(expected) }
    let unit = isGigabytes ? 1_000_000_000.0 : 1_000_000.0
    let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(isGigabytes ? 1 : 0))
    let done = min(Double(received), Double(expected)) / unit
    return "\(done.formatted(style)) of \((Double(expected) / unit).formatted(style)) \(isGigabytes ? "GB" : "MB")"
  }
}

/// Save, Mute and Full Screen: three full-size targets on one thin capsule,
/// which fits the narrowest card.
private struct InlineVideoActions: View {
  let key: String
  let controller: InlineVideoPlayerController
  let save: () -> Void
  let openFullscreen: () -> Void

  var body: some View {
    let phase = controller.savePhase(for: key)
    HStack(spacing: 0) {
      Button(action: save) {
        MediaSaveGlyph(phase: phase, size: 16)
          .openCodeTapTarget()
      }
      .accessibilityLabel("Save to Photos")
      .accessibilityValue(phase.accessibilityValue ?? "")
      .accessibilityIdentifier("inline-video-save")
      // A silent recording has nothing to mute.
      if controller.observer.hasAudioTrack {
        Button { controller.toggleMute() } label: {
          MotionSwap(controller.isMuted) { isMuted in
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
              .font(.system(size: 16, weight: .medium))
              .foregroundStyle(.white)
          }
          .openCodeTapTarget()
        }
        .accessibilityLabel(controller.isMuted ? "Unmute" : "Mute")
        .accessibilityIdentifier("inline-video-mute")
      }
      Button(action: openFullscreen) {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
          .font(.system(size: 16, weight: .medium))
          .foregroundStyle(.white)
          .openCodeTapTarget()
      }
      .accessibilityLabel("Open Full Screen")
      .accessibilityIdentifier("inline-video-fullscreen")
    }
    .buttonStyle(.plain)
    .background {
      Color.clear.frame(height: 36).openCodeGlass(in: .capsule, tint: MediaFrame.controlCapsuleTint)
    }
  }
}

/// The card's long-press menu.
private struct InlineVideoMenu: View {
  let key: String
  let controller: InlineVideoPlayerController
  /// Nil for a video that has none: one attached to a message.
  let path: String?
  let play: () -> Void
  let openFullscreen: () -> Void
  let save: () -> Void
  let share: () -> Void

  var body: some View {
    let isPlaying = controller.glyph(for: key) == .pause
    Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill", action: play)
    Button("Open Full Screen", systemImage: "arrow.up.left.and.arrow.down.right", action: openFullscreen)
    Divider()
    Button("Save to Photos", systemImage: "square.and.arrow.down", action: save)
    Button("Share…", systemImage: "square.and.arrow.up", action: share)
    Divider()
    Picker(selection: speed) {
      ForEach(MediaPlaybackSpeed.allCases) { Text($0.title).tag($0) }
    } label: {
      Label("Playback Speed", systemImage: "gauge.with.dots.needle.67percent")
    }
    .pickerStyle(.menu)
    Toggle("Loop", systemImage: "repeat", isOn: loops)
    if let path {
      Button("Copy Path", systemImage: "link") { controller.copyPath(path) }
    }
  }

  private var speed: Binding<MediaPlaybackSpeed> {
    Binding { controller.speed(for: key) } set: { controller.setSpeed($0, for: key) }
  }

  private var loops: Binding<Bool> {
    Binding { controller.isLooping(key) } set: { _ in controller.toggleLoop(for: key) }
  }
}

// MARK: - Several videos

/// The videos one block names, in its order: at most four, then a row that
/// opens the rest. Two portrait ones in a row (a before and an after) sit side
/// by side.
struct InlineVideoStack: View {
  static let maxInlineVideos = 4
  let items: [InlineVideoItem]
  let server: OpenCodeServer
  let directory: String?
  let controller: InlineVideoPlayerController
  var isUserSent: Bool = false
  var onOpenFullscreen: (AgentFileReference) -> Void

  private nonisolated struct Group: Identifiable {
    var first: InlineVideoItem
    var firstAspect: CGFloat?
    var second: InlineVideoItem?
    var secondAspect: CGFloat?
    var id: String { first.id }
  }

  var body: some View {
    let videos = Self.unique(items)
    InlineVideoStackLayout(spacing: TranscriptMetrics.clustered) {
      ForEach(groups(Array(videos.prefix(Self.maxInlineVideos)))) { group in
        if let second = group.second, let left = group.firstAspect, let right = group.secondAspect {
          InlineVideoPairLayout(leftAspect: left, rightAspect: right, spacing: TranscriptMetrics.clustered) {
            card(group.first, fillsProposal: true)
            card(second, fillsProposal: true)
          }
        } else {
          card(group.first)
            .onAppear { if group.firstAspect != nil { controller.keepAlone(key(group.first)) } }
        }
      }
      if videos.count > Self.maxInlineVideos {
        more(videos.count - Self.maxInlineVideos, opening: videos[Self.maxInlineVideos].file)
      }
    }
  }

  private func card(_ item: InlineVideoItem, fillsProposal: Bool = false) -> some View {
    InlineVideoCard(
      file: item.file, server: server, directory: directory, controller: controller, resolved: item.resolved,
      isUserSent: isUserSent, onOpenFullscreen: onOpenFullscreen, fillsProposal: fillsProposal
    )
  }

  private func key(_ item: InlineVideoItem) -> String {
    InlineVideoPlayerController.key(for: item.file, server: server, directory: directory)
  }

  private nonisolated static func unique(_ items: [InlineVideoItem]) -> [InlineVideoItem] {
    var seen = Set<String>()
    return items.filter { seen.insert($0.id).inserted }
  }

  /// Pairs only what's portrait and known when it first appears: one already
  /// shown on its own keeps its size.
  private func groups(_ videos: [InlineVideoItem]) -> [Group] {
    var groups: [Group] = []
    var index = 0
    while index < videos.count {
      let first = videos[index]
      let aspect = aspect(first)
      if index + 1 < videos.count, !isUserSent, let aspect, aspect < InlineVideoLayout.portraitAspect,
         let next = self.aspect(videos[index + 1]), next < InlineVideoLayout.portraitAspect,
         !controller.standsAlone(key(first)), !controller.standsAlone(key(videos[index + 1])) {
        groups.append(Group(first: first, firstAspect: aspect, second: videos[index + 1], secondAspect: next))
        index += 2
      } else {
        groups.append(Group(first: first, firstAspect: aspect))
        index += 1
      }
    }
    return groups
  }

  private func aspect(_ item: InlineVideoItem) -> CGFloat? {
    let media = item.resolved?.reference ?? item.file
    guard VideoPosterLoader.isReadable(media, directory: directory) || controller.isAllowed(key(item)) else { return nil }
    let size = item.resolved?.pixelSize ?? VideoPosterLoader.remembered(media, server: server, directory: directory)?.size
    guard let size, size.width > 0, size.height > 0 else { return nil }
    return size.width / size.height
  }

  private func more(_ count: Int, opening file: AgentFileReference) -> some View {
    let title = count == 1 ? "1 More Video" : "\(count) More Videos"
    return Button { onOpenFullscreen(file) } label: {
      HStack(spacing: 10) {
        Image(systemName: "film.stack")
          .foregroundStyle(.secondary)
        Text(title)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, TranscriptMetrics.standard)
      .frame(maxWidth: .infinity, minHeight: 44)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: MediaFrame.cornerRadius, style: .continuous))
      .openCodeTapTarget()
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityIdentifier("inline-video-more")
  }
}

/// Rows down the column, with a gap only between those that take room: a video
/// still waiting for its shape adds nothing at all.
private struct InlineVideoStackLayout: Layout {
  let spacing: CGFloat

  private func heights(_ width: CGFloat, _ subviews: Subviews) -> [CGFloat] {
    subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
  }

  private func width(_ proposal: ProposedViewSize) -> CGFloat {
    let width = proposal.width ?? InlineVideoFrame.fallbackColumn
    return width.isFinite ? max(0, width) : InlineVideoFrame.fallbackColumn
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = width(proposal)
    let taking = heights(width, subviews).filter { $0 > 0 }
    return CGSize(width: width, height: taking.reduce(0, +) + spacing * CGFloat(max(0, taking.count - 1)))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = bounds.minY
    for (view, height) in zip(subviews, heights(bounds.width, subviews)) {
      view.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
      if height > 0 { y += height + spacing }
    }
  }
}

/// Two portrait videos at one height, or one above the other in a column too
/// narrow for their controls.
private struct InlineVideoPairLayout: Layout {
  let leftAspect: CGFloat
  let rightAspect: CGFloat
  let spacing: CGFloat

  private func frames(_ column: CGFloat) -> [CGRect] {
    if let pair = InlineVideoLayout.pairedPortraitSize(leftAspect: leftAspect, rightAspect: rightAspect, column: column, spacing: spacing) {
      return [CGRect(origin: .zero, size: pair.left), CGRect(origin: CGPoint(x: pair.left.width + spacing, y: 0), size: pair.right)]
    }
    let top = InlineVideoLayout.size(aspect: leftAspect, column: column)
    let bottom = InlineVideoLayout.size(aspect: rightAspect, column: column)
    return [CGRect(origin: .zero, size: top), CGRect(origin: CGPoint(x: 0, y: top.height + spacing), size: bottom)]
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let offered = proposal.width ?? InlineVideoFrame.fallbackColumn
    let column = offered.isFinite ? max(0, offered) : InlineVideoFrame.fallbackColumn
    return CGSize(width: column, height: frames(column).map(\.maxY).max() ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (view, frame) in zip(subviews, frames(bounds.width)) {
      view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
    }
  }
}
