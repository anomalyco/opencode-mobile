import Foundation
import SwiftUI

// The side-question glyph's engine, on the orb's 7-wide LED disc.
//
// Answering, three dots lift in turn. An answer flashes the disc once and
// leaves two lines of text; a failure leaves an exclamation mark. Each dot
// follows its target through a phosphor, so one state fades into the next.
nonisolated final class SideQuestionMark {
  enum Shape: Sendable { case answering, answered, failed }

  /// `isUnread`: an answer nobody has opened yet, drawn in blue.
  struct Look: Equatable, Sendable {
    var shape: Shape
    var isUnread = false
  }

  /// An answer or a failure has arrived by now.
  private static let arrived = 1.0
  private static let attack = 0.03
  private static let decay = 0.12

  private(set) var look: Look
  let reduceMotion: Bool
  /// Seconds since the shape began.
  private var age: Double
  private var flashes = false
  private var glow = 0.0
  private var light: [Double] = []
  private var weights = Array(repeating: 0.0, count: ActivityAccent.allCases.count)
  private var snaps = true
  private var settled = false

  init(_ look: Look, reduceMotion: Bool = false) {
    self.look = look
    self.reduceMotion = reduceMotion
    age = look.shape == .answering ? 0 : Self.arrived
  }

  /// Nothing moves until the look changes: stepping on draws the same field.
  var isResting: Bool { settled && (reduceMotion || (look.shape != .answering && age >= Self.arrived)) }

  /// `immediate`: the change wasn't seen, so the new look stands as it ends.
  func set(_ look: Look, immediate: Bool = false) {
    if look.shape != self.look.shape {
      flashes = !immediate && !reduceMotion && self.look.shape == .answering && look.shape == .answered
      age = immediate ? Self.arrived : 0
    }
    if immediate { snaps = true }
    self.look = look
    settled = false
  }

  func step(_ dt: Double) { age += dt }

  /// The LED field for `cells`, through each dot's phosphor.
  func fill(_ cells: [GyroCell], dt: Double = 1.0 / 60) -> GyroField {
    let flash = flashes ? Gyro.sstep(0, 0.06, age) * (1 - Gyro.sstep(0.1, 0.7, age)) : 0
    let snap = snaps || reduceMotion || light.count != cells.count
    snaps = false
    if light.count != cells.count { light = Array(repeating: 0, count: cells.count) }
    var unsettled = 0.0

    let accent: ActivityAccent? = look.shape == .failed ? .red : look.isUnread ? .blue : nil
    var shown: [ActivityAccent: Double] = [:]
    for candidate in ActivityAccent.allCases {
      let target = candidate == accent ? 1.0 : 0
      let weight = follow(weights[candidate.rawValue], target, dt, snap)
      weights[candidate.rawValue] = weight
      unsettled = max(unsettled, abs(target - weight))
      if weight > 1e-3 { shown[candidate] = weight }
    }
    let glowTarget = (accent == nil ? 0.12 : 0.3) + 0.4 * flash
    glow = follow(glow, glowTarget, dt, snap)
    unsettled = max(unsettled, abs(glowTarget - glow))

    var dots: [GyroField.Dot] = []
    dots.reserveCapacity(cells.count)
    for (i, cell) in cells.enumerated() {
      let target = max(lit(cell.column, cell.row), 0.55 * flash)
      light[i] = follow(light[i], target, dt, snap)
      unsettled = max(unsettled, abs(target - light[i]))
      dots.append(GyroField.Dot(light: light[i], fresh: 1, accent: 1 - flash, size: cell.size))
    }
    settled = unsettled < 0.001
    return GyroField(dots: dots, glow: glow, weights: shown, heat: flash)
  }

  private func lit(_ column: Int, _ row: Int) -> Double {
    switch look.shape {
    case .answering:
      guard [1, 3, 5].contains(column), row == 2 || row == 3 else { return 0 }
      // Each dot lifts a row and comes back, one after the other.
      let dot = Double((column - 1) / 2)
      let turn = age * 1.15 - dot * 0.17
      let phase = turn - turn.rounded(.down)
      let lift = reduceMotion || phase >= 0.42 ? 0 : sin(phase / 0.42 * .pi)
      return row == 3 ? 1 - 0.85 * lift : lift
    case .answered:
      return (row == 2 && (1...5).contains(column)) || (row == 4 && (1...3).contains(column)) ? 1 : 0
    case .failed:
      return column == 3 && ((1...3).contains(row) || row == 5) ? 1 : 0
    }
  }

  /// A phosphor: quick to light, slower to fade.
  private func follow(_ value: Double, _ target: Double, _ dt: Double, _ snap: Bool) -> Double {
    if snap { return target }
    return value + (target - value) * (1 - exp(-dt / (target > value ? Self.attack : Self.decay)))
  }
}

/// How a side question stands, as an LED glyph. Decorative: the capsule and
/// the row beside it say it in words.
struct SideQuestionGlyph: View {
  var look: SideQuestionMark.Look
  /// Hidden behind something that stands in for it: hold the pose, draw nothing new.
  var isPaused = false
  private let size: CGFloat = 18
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @State private var model = SideQuestionGlyphModel()
  @State private var isVisible = false
  /// Bumped when the glyph comes to rest, so the timeline pauses.
  @State private var rests = 0

  var body: some View {
    let _ = rests
    let isHeld = isPaused || !isVisible || scenePhase != .active || reducedMotion
    TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: isHeld || model.isResting(look))) { context in
      let field = model.advance(
        to: context.date.timeIntervalSinceReferenceDate, look: look, reduceMotion: reducedMotion, isHeld: isHeld
      )
      AgentActivityOrb.view(field: field, cells: GyroCell.seven, size: size, dark: colorScheme == .dark, scale: displayScale)
        .onChange(of: model.isResting(look)) { _, resting in
          if resting { rests += 1 }
        }
    }
    .frame(width: size, height: size)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
  }
}

@MainActor
private final class SideQuestionGlyphModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var mark: SideQuestionMark?
  private var last: TimeInterval?
  private var wasHeld = true

  func isResting(_ look: SideQuestionMark.Look) -> Bool {
    mark.map { $0.look == look && $0.isResting } ?? false
  }

  func advance(to now: TimeInterval, look: SideQuestionMark.Look, reduceMotion: Bool, isHeld: Bool) -> GyroField {
    if mark?.reduceMotion != reduceMotion { mark = SideQuestionMark(look, reduceMotion: reduceMotion) }
    guard let mark else { return GyroField(dots: [], glow: 0, weights: [:]) }
    if mark.look != look { mark.set(look, immediate: isHeld || wasHeld) }
    wasHeld = isHeld
    // Resuming from a pause steps on from the held pose, at most 1/30 s.
    let dt = AnimationTimeScale.shared.scaledDelta(min(1.0 / 30, max(0, now - (last ?? now))))
    last = now
    mark.step(dt)
    return mark.fill(GyroCell.seven, dt: dt)
  }
}
