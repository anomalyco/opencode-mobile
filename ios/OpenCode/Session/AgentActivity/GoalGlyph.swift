import SwiftUI

/// The goal glyph: the desktop's goal mark on the subagent orb's LED disc
/// (`GoalTargetGlyph`). A pulse leaves the centre of a ring while the goal
/// runs, pause bars stand in it when paused, and reaching the goal flashes
/// once and leaves a check. Paused and reached stop their timeline once they
/// have arrived; Reduce Motion shows each status's still pose. It's
/// decorative: the words beside it name the status.
struct GoalGlyph: View {
  let status: OpenCodeGoal.Status
  /// Hidden behind something that stands in for it: hold the pose, draw nothing new.
  var isPaused = false
  static let size: CGFloat = 18
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @State private var model = GoalGlyphModel()
  @State private var isVisible = false
  /// Bumped when the glyph comes to rest, so the timeline pauses.
  @State private var restChecks = 0

  var body: some View {
    let isHeld = isPaused || !isVisible || scenePhase != .active || reducedMotion
    let _ = restChecks
    TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: isHeld || model.isResting(status))) { context in
      let field = model.advance(
        to: context.date.timeIntervalSinceReferenceDate, status: status, reduceMotion: reducedMotion, isHeld: isHeld
      )
      AgentActivityOrb.view(field: field, size: Self.size, dark: colorScheme == .dark, scale: displayScale)
        .onChange(of: model.isResting(status)) { _, resting in
          if resting { restChecks += 1 }
        }
    }
    .frame(width: Self.size, height: Self.size)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
  }
}

/// One goal glyph's simulation, kept across body updates.
@MainActor
final class GoalGlyphModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var glyph: GoalTargetGlyph?
  private var last: TimeInterval?
  private var wasHeld = true

  /// Still, and showing `status`.
  func isResting(_ status: OpenCodeGoal.Status) -> Bool {
    glyph?.status == status && glyph?.isResting == true
  }

  /// First sight and a change while held show the status as it stands; only a
  /// change seen while drawing plays its arrival.
  func advance(to now: TimeInterval, status: OpenCodeGoal.Status, reduceMotion: Bool, isHeld: Bool) -> GyroField {
    let glyph = if let glyph, glyph.reduceMotion == reduceMotion { glyph } else {
      GoalTargetGlyph(status, reduceMotion: reduceMotion)
    }
    self.glyph = glyph
    if glyph.status != status { glyph.set(status, immediate: isHeld || wasHeld) }
    wasHeld = isHeld
    // Resuming from a pause steps on from the held pose, at most 1/30 s.
    let dt = AnimationTimeScale.shared.scaledDelta(min(1.0 / 30, max(0, now - (last ?? now))))
    last = now
    glyph.step(dt)
    return glyph.fill(GyroCell.seven, dt: dt)
  }
}
