import SwiftUI
import UIKit

// MARK: - Frame

/// The one frame every inline image and video sits in: the card's corner, a
/// hairline that holds a pale picture off a pale page, and how tall each may
/// stand. Clip the pixels to `cornerRadius`; never the glass over them.
nonisolated enum MediaFrame {
  /// Follows the card's tunable (14 pt), like code, tables and cards.
  @MainActor static var cornerRadius: CGFloat { TranscriptMetrics.cardCornerRadius }
  static var hairline: Color { Color(.separator).opacity(0.6) }
  static let hairlineWidth: CGFloat = 0.5
  /// Subtle dark tint on floating Liquid Glass playback controls so white
  /// glyphs and times stay >= 3:1 over bright daylight video and pale photos.
  static let controlCircleTint = Color.black.opacity(0.28)
  static let controlCapsuleTint = Color.black.opacity(0.38)
  /// A lone image in a reply: matches tool images and inline video so
  /// 1:1 squares fill a phone column cleanly with no awkward right sliver
  /// and portraits sit at a balanced, edge-hugging size.
  static let inlineImageMaxHeight: CGFloat = 420
  /// A lone image a tool returned.
  static let toolImageMaxHeight: CGFloat = 420

  /// A lone image's size in its column, leading-aligned at its own shape:
  /// the width it's given unless that would stand it past `maxHeight`.
  /// Shapes are held to `JustifiedImageRows.aspects`, so a stranger one gets
  /// a frame at that edge rather than a sliver. Zero with no column yet.
  static func fittedImageSize(
    aspect: CGFloat,
    columnWidth: CGFloat,
    maxHeight: CGFloat = inlineImageMaxHeight
  ) -> CGSize {
    guard columnWidth.isFinite, columnWidth > 0, maxHeight > 0 else { return .zero }
    let limits = JustifiedImageRows.aspects
    let shape = aspect.isFinite && aspect > 0 ? min(max(aspect, limits.lowerBound), limits.upperBound) : 1
    let height = min(columnWidth / shape, maxHeight)
    return CGSize(width: min(columnWidth, height * shape), height: height)
  }
}

/// How large a video stands in a reply. Phone recordings are the likeliest
/// agent video, so it may stand taller than an image: at 360 pt one would be
/// 166 pt wide, too tight for its controls.
nonisolated enum InlineVideoLayout {
  static let maxHeight: CGFloat = 420
  /// On a column `wideColumn` or wider (iPad).
  static let wideMaxHeight: CGFloat = 480
  static let wideColumn: CGFloat = 600
  /// Fits the 36 pt top and bottom glass bars plus the 44 pt centre circle
  /// (and three non-overlapping 44 pt hit rows) while letting 21:9 clips
  /// stay at their true aspect ratio with zero letterbox bars.
  static let minHeight: CGFloat = 148
  /// Three 44 pt actions and their 8 pt insets still fit.
  static let minWidth: CGFloat = 164
  /// Narrower than this is portrait, and can share a row.
  static let portraitAspect: CGFloat = 0.85
  static let pairedMaxHeight: CGFloat = 380
  static let widePairedMaxHeight: CGFloat = 420
  /// A frame this close to the video's shape is filled; past it the video
  /// is fitted on black.
  static let cropTolerance: CGFloat = 0.06
  /// Stands in for a shape that isn't known or makes no sense.
  static let fallbackAspect: CGFloat = 16.0 / 9.0

  /// The video's own shape within the height limits, on whole points and
  /// never wider than its column. Zero with no column yet.
  static func size(aspect: CGFloat, column: CGFloat) -> CGSize {
    guard column.isFinite, column > 0 else { return .zero }
    let shape = valid(aspect)
    let tallest = column >= wideColumn ? wideMaxHeight : maxHeight
    let width = min(column, tallest * shape)
    let height = width / shape
    return CGSize(
      width: min(column, max(width, minWidth).rounded()),
      height: min(max(height, minHeight), tallest).rounded()
    )
  }

  /// Two portrait videos side by side at one height, such as a before and an
  /// after; nil when either is landscape or would be narrower than its
  /// controls need, and they stack instead.
  static func pairedPortraitSize(
    leftAspect: CGFloat,
    rightAspect: CGFloat,
    column: CGFloat,
    spacing: CGFloat = 8
  ) -> (left: CGSize, right: CGSize)? {
    guard column.isFinite, column > spacing,
          isPortrait(leftAspect), isPortrait(rightAspect)
    else { return nil }
    let tallest = column >= wideColumn ? widePairedMaxHeight : pairedMaxHeight
    let height = min((column - spacing) / (leftAspect + rightAspect), tallest)
    // Rounded down, so the pair never outgrows its column.
    let left = CGSize(width: (height * leftAspect).rounded(.down), height: height.rounded(.down))
    let right = CGSize(width: (height * rightAspect).rounded(.down), height: height.rounded(.down))
    guard left.width >= minWidth, right.width >= minWidth else { return nil }
    return (left, right)
  }

  /// Whether the limits bent the video's shape little enough to fill the
  /// frame. Otherwise fit it, on black.
  static func shouldCropToFill(aspect: CGFloat, fitted: CGSize) -> Bool {
    guard fitted.width > 0, fitted.height > 0 else { return false }
    return abs(fitted.width / fitted.height / valid(aspect) - 1) <= cropTolerance
  }

  private static func isPortrait(_ aspect: CGFloat) -> Bool {
    aspect.isFinite && aspect > 0 && aspect < portraitAspect
  }

  private static func valid(_ aspect: CGFloat) -> CGFloat {
    aspect.isFinite && aspect > 0 ? aspect : fallbackAspect
  }
}

// MARK: - Time

/// A clip's length and position, in the app's one clock format.
nonisolated enum MediaTimeFormat {
  /// “0:08”, “12:04”, “1:02:03”.
  static func duration(_ seconds: TimeInterval) -> String {
    ClockText.duration(seconds)
  }

  /// What's left, with a real minus sign: “−0:34”. Counted in the whole
  /// seconds the two labels show, so they tick together and add up to the
  /// clip's length.
  static func remaining(elapsed: TimeInterval, duration: TimeInterval) -> String {
    "\u{2212}" + ClockText.duration(max(0, wholeSeconds(duration) - wholeSeconds(elapsed)))
  }

  /// For VoiceOver: “0:07 of 0:42”, or just the position before the length is known.
  static func position(elapsed: TimeInterval, duration: TimeInterval?) -> String {
    guard let duration else { return ClockText.duration(elapsed) }
    return "\(ClockText.duration(elapsed)) of \(ClockText.duration(duration))"
  }

  private static func wholeSeconds(_ seconds: TimeInterval) -> TimeInterval {
    seconds.isFinite ? max(0, seconds.rounded()) : 0
  }
}

/// A video's length on its corner, or what it's waiting on (“312 MB”).
struct MediaDurationPill: View {
  let text: String
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    Text(text)
      .font(.caption2.weight(.semibold).monospacedDigit())
      .foregroundStyle(.white)
      .lineLimit(1)
      .padding(.horizontal, 5)
      .frame(minHeight: 18)
      .background(
        Color.black.opacity(reduceTransparency || contrast == .increased ? 0.85 : 0.6),
        in: .rect(cornerRadius: 4, style: .continuous)
      )
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
      .allowsHitTesting(false)
  }
}

// MARK: - Playback glyph

/// What the play circle holds: an icon, a spinner, or a download's ring
/// around a stop square. The circle stays where it is and only this changes.
/// White, for glass over a picture; the glass and the target are the
/// caller's (`.openCodeGlassCircle(style.circle)`).
///
/// Give `.buffering` only once it has lasted `MediaPlaybackObserver.spinnerDelay`
/// (`MediaPlaybackObserver.glyph` does), so a quick start never flashes one.
struct PlaybackGlyph: View {
  nonisolated enum Phase: Equatable, Sendable {
    case play, pause, replay, download, buffering
    /// How far along, or nil while the size isn't known.
    case downloading(Double?)
  }

  nonisolated enum Style: Equatable, Sendable {
    case inline, fullscreen

    /// The glass circle it sits in.
    var circle: CGFloat { self == .inline ? 44 : 64 }
    var ring: CGFloat { self == .inline ? 34 : 48 }
    fileprivate var symbol: CGFloat { self == .inline ? 18 : 28 }
    fileprivate var stroke: CGFloat { self == .inline ? 2.5 : 3 }
    fileprivate var stop: CGFloat { self == .inline ? 10 : 14 }
  }

  let phase: Phase
  var style: Style = .inline
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      switch phase {
      case .play: symbol("play.fill")
      case .pause: symbol("pause.fill")
      case .replay: symbol("arrow.clockwise")
      case .download: symbol("arrow.down")
      case .buffering:
        MediaSpinnerRing(diameter: style.ring, lineWidth: style.stroke, reducesMotion: reduceMotion)
          .transition(MediaProgressRing.swap(reduceMotion: reduceMotion))
      case let .downloading(progress):
        MediaProgressRing(progress: progress, diameter: style.ring, lineWidth: style.stroke)
          .overlay {
            RoundedRectangle(cornerRadius: style.stop * 0.22, style: .continuous)
              .fill(.white)
              .frame(width: style.stop, height: style.stop)
          }
          .transition(MediaProgressRing.swap(reduceMotion: reduceMotion))
      }
    }
    // One size whatever it holds, so nothing around it moves.
    .frame(width: style.ring, height: style.ring)
    .accessibilityHidden(true)
  }

  private func symbol(_ name: String) -> some View {
    let nudge = Self.nudge(name, style: style)
    return Image(systemName: name)
      .font(.system(size: style.symbol, weight: .semibold))
      .foregroundStyle(.white)
      .offset(x: nudge.width, y: nudge.height)
      .motionSwapTransition()
  }

  /// Puts each symbol's ink, not its box, on the circle's centre: measured
  /// by rasterising it at the size it's drawn.
  private static func nudge(_ name: String, style: Style) -> CGSize {
    switch (name, style) {
    case ("play.fill", .inline): CGSize(width: 1.2, height: 0)
    case ("play.fill", .fullscreen): CGSize(width: 2, height: 0)
    case ("arrow.clockwise", .inline): CGSize(width: 0.6, height: -1)
    case ("arrow.clockwise", .fullscreen): CGSize(width: 0.9, height: -1.5)
    case ("arrow.down", .inline): CGSize(width: 0, height: -1.5)
    case ("arrow.down", .fullscreen): CGSize(width: 0, height: -2.8)
    default: .zero
    }
  }
}

/// A download's ring: its track and how far it's got, or the spinner until
/// the size is known.
private struct MediaProgressRing: View {
  let progress: Double?
  let diameter: CGFloat
  let lineWidth: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if let progress {
      // Never empty, so it reads as a ring that has begun.
      let drawn = progress.isFinite ? min(max(progress, 0.02), 1) : 0.02
      ZStack {
        Circle().inset(by: lineWidth / 2).stroke(.white.opacity(0.25), lineWidth: lineWidth)
        Circle().inset(by: lineWidth / 2)
          .trim(from: 0, to: drawn)
          .stroke(.white, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
          .rotationEffect(.degrees(-90))
          .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: drawn)
      }
      .frame(width: diameter, height: diameter)
    } else {
      MediaSpinnerRing(diameter: diameter, lineWidth: lineWidth, reducesMotion: reduceMotion)
    }
  }

  /// Rings only fade: the swap's blur can't filter the spinner's UIKit layer.
  static func swap(reduceMotion: Bool) -> AnyTransition {
    .opacity.animation(Motion.swap.animation(reduceMotion: reduceMotion))
  }
}

/// A turning arc over a faint track. It turns on the render server, because
/// a SwiftUI timeline is paused in the transcript's cells, whose `scenePhase`
/// always reads `.background`. Under Reduce Motion it breathes in place.
private struct MediaSpinnerRing: View {
  let diameter: CGFloat
  let lineWidth: CGFloat
  let reducesMotion: Bool

  var body: some View {
    MediaSpinnerLayer(lineWidth: lineWidth, reducesMotion: reducesMotion)
      .frame(width: diameter, height: diameter)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

private struct MediaSpinnerLayer: UIViewRepresentable {
  let lineWidth: CGFloat
  let reducesMotion: Bool

  func makeUIView(context: Context) -> MediaSpinnerView { MediaSpinnerView() }

  func updateUIView(_ view: MediaSpinnerView, context: Context) {
    view.update(lineWidth: lineWidth, reducesMotion: reducesMotion)
  }
}

private final class MediaSpinnerView: UIView {
  private let track = CAShapeLayer()
  private let arc = CAShapeLayer()
  private lazy var turn = RenderServerLoop.sweep(
    layer: arc, key: "turn", keyPath: "transform.rotation.z", from: 0, to: 2 * CGFloat.pi, fraction: 0.6
  )
  private lazy var breath = RenderServerLoop.breath(layer: arc, key: "breath", keyPath: "opacity", rest: 1, trough: 0.4)
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    for ring in [track, arc] {
      ring.fillColor = nil
      layer.addSublayer(ring)
    }
    track.strokeColor = UIColor.white.withAlphaComponent(0.25).cgColor
    arc.strokeColor = UIColor.white.cgColor
    arc.lineCap = .round
    arc.strokeEnd = 0.28
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(lineWidth: CGFloat, reducesMotion: Bool) {
    if arc.lineWidth != lineWidth {
      track.lineWidth = lineWidth
      arc.lineWidth = lineWidth
      setNeedsLayout()
    }
    turn.isEnabled = !reducesMotion
    breath.isEnabled = reducesMotion
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let inset = arc.lineWidth / 2
    let path = UIBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)).cgPath
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for ring in [track, arc] {
      ring.bounds = bounds
      ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
      ring.path = path
    }
    CATransaction.commit()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    turn.windowChanged(window)
    breath.windowChanged(window)
  }
}

// MARK: - Saving

nonisolated enum MediaSaveError: Error, Equatable, Sendable {
  /// The person hasn't let OpenCode add to Photos: offer Open Settings.
  case permissionDenied
  case failed
}

/// Where a photo or video is on its way to Photos.
nonisolated enum MediaSavePhase: Equatable, Sendable {
  case idle
  /// A streamed video fetching its own copy; nil while the size isn't known.
  case downloading(Double?)
  case saving
  case saved
  case failed(MediaSaveError)

  /// Already on its way: another tap has nothing to start.
  var isBusy: Bool {
    switch self {
    case .downloading, .saving: true
    case .idle, .saved, .failed: false
    }
  }

  /// VoiceOver's value for the Save button; nil when there's nothing to add.
  var accessibilityValue: String? {
    switch self {
    case .idle, .failed: nil
    case .downloading(nil), .saving: "Saving"
    case let .downloading(progress?):
      progress.isFinite ? "Saving, \(Int((min(max(progress, 0), 1) * 100).rounded()))%" : "Saving"
    case .saved: "Saved"
    }
  }
}

/// The Save button's icon: the arrow, a ring while it saves, then a
/// checkmark. White, inside the caller's `.openCodeTapTarget()`.
struct MediaSaveGlyph: View {
  let phase: MediaSavePhase
  var size: CGFloat = 17
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      if phase.isBusy {
        MediaProgressRing(progress: progress, diameter: size + 1, lineWidth: 2)
          .transition(MediaProgressRing.swap(reduceMotion: reduceMotion))
      } else if phase == .saved {
        symbol("checkmark", weight: .semibold)
      } else {
        symbol("square.and.arrow.down", weight: .medium)
      }
    }
    .frame(width: size + 7, height: size + 7)
    .accessibilityHidden(true)
  }

  private var progress: Double? {
    if case let .downloading(progress) = phase { progress } else { nil }
  }

  private func symbol(_ name: String, weight: Font.Weight) -> some View {
    Image(systemName: name)
      .font(.system(size: size, weight: weight))
      .foregroundStyle(.white)
      .motionSwapTransition()
  }
}
