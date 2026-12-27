import Foundation

// The goal glyph's engine: the desktop's goal mark on the orb's 7-wide LED
// disc, the same as Android's `GoalTargetGlyph`.
//
// Following, a ring and a centre dot stand while a pulse travels out from the
// centre. Paused, the centre gives way to pause bars. Reached, the ring
// brightens, the disc flashes and cools into a check; then nothing moves. Each
// dot follows its target through a phosphor, so one state fades into the next.
nonisolated final class GoalTargetGlyph {
  /// One pulse.
  static let period = 2.4
  /// Paused and reached have arrived by now.
  static let arrived = 1.5
  private static let rim = 2.8
  private static let attack = 0.03
  private static let decay = 0.12

  let reduceMotion: Bool
  private(set) var status: OpenCodeGoal.Status
  /// Seconds since the status began.
  private var age = 0.0
  private var glow = 0.0
  private var light: [Double] = []
  private var weights: [ActivityAccent: Double] = [:]
  private var snaps = true
  private var settled = false

  init(_ status: OpenCodeGoal.Status, reduceMotion: Bool = false) {
    self.status = status
    self.reduceMotion = reduceMotion
    set(status, immediate: true)
  }

  /// Nothing moves until the status changes: stepping on draws the same field.
  var isResting: Bool { settled && (reduceMotion || (status != .active && age >= Self.arrived)) }

  /// `immediate` shows the status as it stands, past its arrival.
  func set(_ status: OpenCodeGoal.Status, immediate: Bool = false) {
    self.status = status
    let now = immediate || reduceMotion
    age = now && status != .active ? Self.arrived : 0
    if now { snaps = true }
    settled = false
  }

  func step(_ dt: Double) { age += dt }

  /// The LED field for `cells`, through each dot's phosphor.
  func fill(_ cells: [GyroCell], dt: Double = 1.0 / 60) -> GyroField {
    var pulse = 0.0, radius = 0.0, settle = 0.0, flash = 0.0
    let glowTarget: Double
    let accent: ActivityAccent
    switch status {
    case .active:
      accent = .blue
      if !reduceMotion {
        let p = age.truncatingRemainder(dividingBy: Self.period) / Self.period
        radius = p * 3.8
        pulse = pow(1 - p, 0.7)
      }
      glowTarget = 0.35 + 0.2 * pulse
    case .paused:
      accent = .orange
      settle = Gyro.sstep(0, 0.35, age)
      glowTarget = mix(0.4, 0.16, settle)
    case .complete:
      accent = .green
      flash = Gyro.sstep(0.25, 0.45, age) * (1 - Gyro.sstep(0.5, 1.3, age))
      settle = Gyro.sstep(0.4, 1, age)
      glowTarget = mix(0.45, 0.3, settle) + 0.4 * flash
    }

    let snap = snaps || light.count != cells.count
    snaps = false
    if light.count != cells.count { light = Array(repeating: 0, count: cells.count) }
    var unsettled = 0.0
    for key in ActivityAccent.allCases {
      let target = key == accent ? 1.0 : 0
      let weight = follow(weights[key] ?? 0, target, dt, snap)
      weights[key] = weight
      unsettled = max(unsettled, abs(target - weight))
    }
    glow = follow(glow, glowTarget, dt, snap)
    unsettled = max(unsettled, abs(glowTarget - glow))

    var dots: [GyroField.Dot] = []
    dots.reserveCapacity(cells.count)
    for (i, cell) in cells.enumerated() {
      let x = cell.column - 3, y = cell.row - 3
      let distance = Double(x * x + y * y).squareRoot()
      let onRim = distance >= Self.rim
      let ring = onRim ? 0.42 : 0.03
      let target: Double
      switch status {
      case .active:
        target = x == 0 && y == 0 ? 1 : max(ring, 0.85 * pulse * Gyro.gauss(distance - radius, 0.5))
      case .paused:
        target = isPauseBar(x, y) ? mix(0.3, 0.92, settle) : ring * mix(1, 0.8, settle)
      case .complete:
        target = max(mix(onRim ? 0.9 : 0.2, isCheck(x, y) ? 1 : ring, settle), 0.55 * flash)
      }
      light[i] = follow(light[i], target, dt, snap)
      unsettled = max(unsettled, abs(target - light[i]))
      // A flashing dot leaves its accent for the flash's hot colour and cools back into it.
      dots.append(GyroField.Dot(light: light[i], fresh: 1, accent: 1 - flash, size: cell.size))
    }
    settled = unsettled < 0.001
    return GyroField(dots: dots, glow: glow, weights: weights, heat: flash)
  }

  /// A phosphor: quick to light, slower to fade.
  private func follow(_ value: Double, _ target: Double, _ dt: Double, _ snap: Bool) -> Double {
    if snap { return target }
    return value + (target - value) * (1 - exp(-dt / (target > value ? Self.attack : Self.decay)))
  }

  private func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

  private func isPauseBar(_ x: Int, _ y: Int) -> Bool { abs(x) == 1 && abs(y) <= 1 }

  private func isCheck(_ x: Int, _ y: Int) -> Bool {
    (x == -2 && y == 0) || (x == -1 && y == 1) || (x == 0 && y == 0) || (x == 1 && y == -1) || (x == 2 && y == -2)
  }
}
