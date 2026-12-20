import ComposableArchitecture
import Foundation
import GameController
import SwiftUI
import UIKit

/// Which physical side of a modifier key a hold-to-dictate shortcut requires.
nonisolated enum DictationModifierSide: String, Codable, Equatable, Hashable, Sendable {
  case left
  case right
  case either
  case both
}

/// A hardware-keyboard modifier shortcut that holds to dictate (like Hex).
///
/// Bare modifiers and modifier-only chords insert no characters when held and
/// released because `GCKeyboard` observes HID transitions passively without
/// swallowing text input. Defaults to either Option key (`⌥`).
nonisolated struct DictationShortcut: Equatable, Hashable, Codable, Sendable, RawRepresentable {
  struct Preset: Equatable, Identifiable, Sendable {
    var id: String { shortcut.rawValue }
    var title: String
    var shortcut: DictationShortcut
  }

  var control: DictationModifierSide?
  var option: DictationModifierSide?
  var shift: DictationModifierSide?
  var command: DictationModifierSide?

  init(
    control: DictationModifierSide? = nil,
    option: DictationModifierSide? = nil,
    shift: DictationModifierSide? = nil,
    command: DictationModifierSide? = nil
  ) {
    self.control = control
    self.option = option
    self.shift = shift
    self.command = command
  }

  /// Either Option key (`⌥`), matching Hex's macOS default.
  static let `default` = Self(option: .either)
  static let off = Self()

  static let presets: [Preset] = [
    Preset(title: "Option (Either)", shortcut: Self(option: .either)),
    Preset(title: "Left Option", shortcut: Self(option: .left)),
    Preset(title: "Right Option", shortcut: Self(option: .right)),
    Preset(title: "Both Options", shortcut: Self(option: .both)),
    Preset(title: "Control (Either)", shortcut: Self(control: .either)),
    Preset(title: "Left Control", shortcut: Self(control: .left)),
    Preset(title: "Right Control", shortcut: Self(control: .right)),
    Preset(title: "Right Command", shortcut: Self(command: .right)),
    Preset(title: "Control + Option", shortcut: Self(control: .either, option: .either)),
    Preset(title: "Option + Command", shortcut: Self(option: .either, command: .either)),
    Preset(title: "Option + Shift", shortcut: Self(option: .either, shift: .either)),
    Preset(title: "Off", shortcut: .off),
  ]

  static let allModifierKeys: Set<UIKeyboardHIDUsage> = [
    .keyboardLeftControl, .keyboardRightControl,
    .keyboardLeftAlt, .keyboardRightAlt,
    .keyboardLeftShift, .keyboardRightShift,
    .keyboardLeftGUI, .keyboardRightGUI,
  ]

  var isEmpty: Bool {
    control == nil && option == nil && shift == nil && command == nil
  }

  private var modifierCount: Int {
    [control, option, shift, command].compactMap { side -> Int? in
      switch side {
      case nil: nil
      case .both: 2
      case .left, .right, .either: 1
      }
    }.reduce(0, +)
  }

  private var familyCount: Int {
    [control, option, shift, command].compactMap { $0 }.count
  }

  var rawValue: String {
    guard !isEmpty else { return "off" }
    let parts = [
      Self.encode("control", control),
      Self.encode("option", option),
      Self.encode("shift", shift),
      Self.encode("command", command),
    ].compactMap { $0 }
    return parts.joined(separator: "+")
  }

  init?(rawValue: String) {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed.isEmpty || trimmed == "off" {
      self = .off
      return
    }
    var result = Self()
    for token in trimmed.split(separator: "+").map(String.init) {
      let side: DictationModifierSide
      let name: String
      if token.hasPrefix("left-") {
        side = .left
        name = String(token.dropFirst(5))
      } else if token.hasPrefix("right-") {
        side = .right
        name = String(token.dropFirst(6))
      } else if token.hasPrefix("both-") {
        side = .both
        name = String(token.dropFirst(5))
      } else {
        side = .either
        name = token
      }
      switch name {
      case "control":
        guard result.control == nil else { return nil }
        result.control = side
      case "option":
        guard result.option == nil else { return nil }
        result.option = side
      case "shift":
        guard result.shift == nil else { return nil }
        result.shift = side
      case "command":
        guard result.command == nil else { return nil }
        result.command = side
      default:
        return nil
      }
    }
    self = result
  }

  /// Full label for Settings detail rows (e.g. `Option (⌥)`, `Left Option (⌥)`, `⌃⌥`, `Off`).
  var label: String {
    guard !isEmpty else { return "Off" }
    if familyCount == 1 {
      return Self.singleFamilyLabel(control: control, option: option, shift: shift, command: command)
    }
    return compactLabel
  }

  /// Compact label for summary values (e.g. `⌥`, `Left ⌥`, `⌥⌥`, `⌃⌥`, `Off`).
  var compactLabel: String {
    guard !isEmpty else { return "Off" }
    if familyCount == 1 {
      if let side = control { return Self.compactSide(side, symbol: "⌃") }
      if let side = option { return Self.compactSide(side, symbol: "⌥") }
      if let side = shift { return Self.compactSide(side, symbol: "⇧") }
      if let side = command { return Self.compactSide(side, symbol: "⌘") }
    }
    let parts = [
      control.map { Self.chordSymbol($0, symbol: "⌃") },
      option.map { Self.chordSymbol($0, symbol: "⌥") },
      shift.map { Self.chordSymbol($0, symbol: "⇧") },
      command.map { Self.chordSymbol($0, symbol: "⌘") },
    ].compactMap { $0 }
    return parts.joined()
  }

  /// Builds a shortcut from the peak set of modifier keys held while recording.
  ///
  /// Matches Hex's `recorded_sides` rule: a single modifier keeps its physical
  /// side (use presets to widen to Either), both sides of one stay `.both`, and
  /// single-sided modifiers inside a multi-modifier chord widen to `.either`.
  static func fromRecordedPeak(_ peak: Set<UIKeyboardHIDUsage>) -> Self? {
    var result = Self(
      control: Self.side(in: peak, left: .keyboardLeftControl, right: .keyboardRightControl),
      option: Self.side(in: peak, left: .keyboardLeftAlt, right: .keyboardRightAlt),
      shift: Self.side(in: peak, left: .keyboardLeftShift, right: .keyboardRightShift),
      command: Self.side(in: peak, left: .keyboardLeftGUI, right: .keyboardRightGUI)
    )
    guard !result.isEmpty else { return nil }
    if result.modifierCount == 1 { return result }
    let widen: (DictationModifierSide?) -> DictationModifierSide? = { side in
      guard let side else { return nil }
      return side == .both ? .both : .either
    }
    result.control = widen(result.control)
    result.option = widen(result.option)
    result.shift = widen(result.shift)
    result.command = widen(result.command)
    return result
  }

  func containsNonModifier(_ pressed: Set<UIKeyboardHIDUsage>) -> Bool {
    pressed.contains { !Self.allModifierKeys.contains($0) }
  }

  func hasUnexpectedModifier(_ pressed: Set<UIKeyboardHIDUsage>) -> Bool {
    for key in pressed where Self.allModifierKeys.contains(key) {
      if !allows(key) { return true }
    }
    return false
  }

  func matchesExact(_ pressed: Set<UIKeyboardHIDUsage>) -> Bool {
    guard !isEmpty, !containsNonModifier(pressed), !hasUnexpectedModifier(pressed) else { return false }
    return Self.satisfies(control, in: pressed, left: .keyboardLeftControl, right: .keyboardRightControl)
      && Self.satisfies(option, in: pressed, left: .keyboardLeftAlt, right: .keyboardRightAlt)
      && Self.satisfies(shift, in: pressed, left: .keyboardLeftShift, right: .keyboardRightShift)
      && Self.satisfies(command, in: pressed, left: .keyboardLeftGUI, right: .keyboardRightGUI)
  }

  func hasAnyRequiredKey(_ pressed: Set<UIKeyboardHIDUsage>) -> Bool {
    pressed.contains { allows($0) }
  }

  private func allows(_ key: UIKeyboardHIDUsage) -> Bool {
    switch key {
    case .keyboardLeftControl: control == .left || control == .either || control == .both
    case .keyboardRightControl: control == .right || control == .either || control == .both
    case .keyboardLeftAlt: option == .left || option == .either || option == .both
    case .keyboardRightAlt: option == .right || option == .either || option == .both
    case .keyboardLeftShift: shift == .left || shift == .either || shift == .both
    case .keyboardRightShift: shift == .right || shift == .either || shift == .both
    case .keyboardLeftGUI: command == .left || command == .either || command == .both
    case .keyboardRightGUI: command == .right || command == .either || command == .both
    default: false
    }
  }

  private static func satisfies(
    _ required: DictationModifierSide?,
    in pressed: Set<UIKeyboardHIDUsage>,
    left: UIKeyboardHIDUsage,
    right: UIKeyboardHIDUsage
  ) -> Bool {
    guard let required else { return true }
    let hasLeft = pressed.contains(left)
    let hasRight = pressed.contains(right)
    switch required {
    case .left: return hasLeft && !hasRight
    case .right: return hasRight && !hasLeft
    case .either: return hasLeft || hasRight
    case .both: return hasLeft && hasRight
    }
  }

  private static func side(
    in pressed: Set<UIKeyboardHIDUsage>,
    left: UIKeyboardHIDUsage,
    right: UIKeyboardHIDUsage
  ) -> DictationModifierSide? {
    switch (pressed.contains(left), pressed.contains(right)) {
    case (true, true): .both
    case (true, false): .left
    case (false, true): .right
    case (false, false): nil
    }
  }

  private static func encode(_ name: String, _ side: DictationModifierSide?) -> String? {
    guard let side else { return nil }
    switch side {
    case .either: return name
    case .left: return "left-\(name)"
    case .right: return "right-\(name)"
    case .both: return "both-\(name)"
    }
  }

  private static func singleFamilyLabel(
    control: DictationModifierSide?,
    option: DictationModifierSide?,
    shift: DictationModifierSide?,
    command: DictationModifierSide?
  ) -> String {
    let (side, singular, plural, symbol): (DictationModifierSide, String, String, String)
    if let s = control { (side, singular, plural, symbol) = (s, "Control", "Controls", "⌃") }
    else if let s = option { (side, singular, plural, symbol) = (s, "Option", "Options", "⌥") }
    else if let s = shift { (side, singular, plural, symbol) = (s, "Shift", "Shifts", "⇧") }
    else if let s = command { (side, singular, plural, symbol) = (s, "Command", "Commands", "⌘") }
    else { return "Off" }
    switch side {
    case .either: return "\(singular) (\(symbol))"
    case .left: return "Left \(singular) (\(symbol))"
    case .right: return "Right \(singular) (\(symbol))"
    case .both: return "Both \(plural) (\(symbol)\(symbol))"
    }
  }

  private static func compactSide(_ side: DictationModifierSide, symbol: String) -> String {
    switch side {
    case .either: symbol
    case .left: "Left \(symbol)"
    case .right: "Right \(symbol)"
    case .both: "\(symbol)\(symbol)"
    }
  }

  private static func chordSymbol(_ side: DictationModifierSide, symbol: String) -> String {
    side == .both ? "\(symbol)\(symbol)" : symbol
  }
}

/// Pure state machine for hold-to-dictate over raw HID key transitions.
///
/// Waits `armDelay` before starting capture so stray taps and normal Option
/// chords (`⌥⌫`, `⌥←`, `⌥e`, `⌥⌘↑`) never open the microphone or blip Bluetooth
/// audio. Any other key joining mid-hold discards the recording and suppresses
/// re-triggering until the shortcut's modifiers are released.
nonisolated struct DictationKeyMachine: Equatable, Sendable {
  static let armDelay: Duration = .milliseconds(200)

  enum State: Equatable, Sendable {
    case idle
    case arming
    case recording
    case suppressed
  }

  enum Output: Equatable, Sendable {
    case none
    case scheduleArm
    case cancelArm
    case start
    case finish
    case cancel
  }

  private(set) var state: State = .idle
  private(set) var pressedKeys: Set<UIKeyboardHIDUsage> = []

  mutating func handle(key: UIKeyboardHIDUsage, isPressed: Bool, shortcut: DictationShortcut) -> Output {
    if isPressed {
      pressedKeys.insert(key)
    } else {
      pressedKeys.remove(key)
    }
    guard !shortcut.isEmpty else { return reset(clearKeys: false) }
    let hasOtherKey = shortcut.containsNonModifier(pressedKeys) || shortcut.hasUnexpectedModifier(pressedKeys)
    switch state {
    case .idle:
      if isPressed, shortcut.matchesExact(pressedKeys) {
        state = .arming
        return .scheduleArm
      }
      if isPressed, hasOtherKey, shortcut.hasAnyRequiredKey(pressedKeys) {
        state = .suppressed
      }
      return .none

    case .arming:
      if isPressed, hasOtherKey {
        state = .suppressed
        return .cancelArm
      }
      if !isPressed, !shortcut.matchesExact(pressedKeys) {
        state = shortcut.hasAnyRequiredKey(pressedKeys) ? .suppressed : .idle
        return .cancelArm
      }
      return .none

    case .recording:
      if isPressed, hasOtherKey {
        state = .suppressed
        return .cancel
      }
      if !isPressed, !shortcut.matchesExact(pressedKeys) {
        state = shortcut.hasAnyRequiredKey(pressedKeys) ? .suppressed : .idle
        return .finish
      }
      return .none

    case .suppressed:
      if !shortcut.hasAnyRequiredKey(pressedKeys) {
        state = .idle
      }
      return .none
    }
  }

  mutating func armTimerFired(shortcut: DictationShortcut) -> Output {
    guard state == .arming, !shortcut.isEmpty, shortcut.matchesExact(pressedKeys) else {
      if state == .arming { state = .idle }
      return .none
    }
    state = .recording
    return .start
  }

  /// Called when the host declined to start (for example, a mic-button
  /// recording or voice call is already active), so releasing won't stop it.
  mutating func abortStart() {
    if state == .recording { state = .suppressed }
  }

  mutating func reset(clearKeys: Bool = true) -> Output {
    if clearKeys { pressedKeys.removeAll() }
    switch state {
    case .arming:
      state = .idle
      return .cancelArm
    case .recording:
      state = .idle
      return .finish
    case .idle, .suppressed:
      state = .idle
      return .none
    }
  }
}

/// Captures a modifier-only shortcut on key release in Settings.
nonisolated struct DictationShortcutRecorder: Equatable, Sendable {
  enum Output: Equatable, Sendable {
    case none
    case updated(DictationShortcut?)
    case committed(DictationShortcut)
    case cancelled
    case rejectedNonModifier
  }

  private var held: Set<UIKeyboardHIDUsage> = []
  private var peak: Set<UIKeyboardHIDUsage> = []
  private var sawNonModifier = false

  mutating func reset() {
    held.removeAll()
    peak.removeAll()
    sawNonModifier = false
  }

  mutating func handle(key: UIKeyboardHIDUsage, isPressed: Bool) -> Output {
    if isPressed, key == .keyboardEscape {
      reset()
      return .cancelled
    }
    if isPressed {
      held.insert(key)
      if DictationShortcut.allModifierKeys.contains(key) {
        let heldModifiers = held.intersection(DictationShortcut.allModifierKeys)
        if heldModifiers.count > peak.count {
          peak = heldModifiers
        }
        return sawNonModifier ? .none : .updated(DictationShortcut.fromRecordedPeak(peak))
      }
      sawNonModifier = true
      return .rejectedNonModifier
    }
    held.remove(key)
    guard held.isEmpty else { return .none }
    let captured = sawNonModifier ? nil : DictationShortcut.fromRecordedPeak(peak)
    reset()
    if let captured { return .committed(captured) }
    return .none
  }
}

/// Hardware keyboard HID transition source backed by `GCKeyboard.coalesced`.
nonisolated struct DictationKeyClient: Sendable {
  var isKeyboardConnected: @MainActor @Sendable () -> Bool
  var monitor: @Sendable (
    _ onKey: @escaping @MainActor (UIKeyboardHIDUsage, Bool) -> Void,
    _ onDisconnect: @escaping @MainActor () -> Void
  ) async -> Void

  /// True when `window` belongs to the foreground-active scene receiving keys.
  @MainActor static func isFrontWindow(_ window: UIWindow?) -> Bool {
    guard let window, let scene = window.windowScene, scene.activationState == .foregroundActive else {
      return false
    }
    guard UIApplication.shared.supportsMultipleScenes else { return true }
    if let current = ActiveScene.current { return current === scene }
    return window.isKeyWindow
  }
}

nonisolated extension DictationKeyClient: DependencyKey {
  static let liveValue = Self(
    isKeyboardConnected: { GCKeyboard.coalesced != nil },
    monitor: { onKey, onDisconnect in
      let id = UUID()
      await MainActor.run {
        HardwareKeyboardHub.shared.add(id: id, onKey: onKey, onDisconnect: onDisconnect)
      }
      await withTaskCancellationHandler {
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
      } onCancel: {
        Task { @MainActor in HardwareKeyboardHub.shared.remove(id: id) }
      }
    }
  )

  static let testValue = Self(
    isKeyboardConnected: { false },
    monitor: { _, _ in }
  )
}

nonisolated extension DependencyValues {
  var dictationKey: DictationKeyClient {
    get { self[DictationKeyClient.self] }
    set { self[DictationKeyClient.self] = newValue }
  }
}

/// Single owner of `GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler`,
/// fanning out to active subscribers (Home windows and Settings recorder) and
/// uninstalling the handler whenever nobody is listening.
@MainActor
private final class HardwareKeyboardHub {
  fileprivate static let shared = HardwareKeyboardHub()

  private struct Listener {
    var onKey: @MainActor (UIKeyboardHIDUsage, Bool) -> Void
    var onDisconnect: @MainActor () -> Void
  }

  private var listeners: [UUID: Listener] = [:]
  private var observers: [any NSObjectProtocol] = []
  private weak var attachedKeyboard: GCKeyboard?

  func add(
    id: UUID,
    onKey: @escaping @MainActor (UIKeyboardHIDUsage, Bool) -> Void,
    onDisconnect: @escaping @MainActor () -> Void
  ) {
    listeners[id] = Listener(onKey: onKey, onDisconnect: onDisconnect)
    installIfNeeded()
    attach(GCKeyboard.coalesced)
  }

  func remove(id: UUID) {
    listeners.removeValue(forKey: id)
    guard listeners.isEmpty else { return }
    detach()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    observers.removeAll()
  }

  private func installIfNeeded() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.attach(GCKeyboard.coalesced) }
      },
      center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, GCKeyboard.coalesced == nil else { return }
          self.detach()
          for listener in self.listeners.values { listener.onDisconnect() }
        }
      },
    ]
  }

  private func attach(_ keyboard: GCKeyboard?) {
    guard attachedKeyboard !== keyboard else { return }
    detach()
    guard let keyboard else { return }
    attachedKeyboard = keyboard
    keyboard.handlerQueue = .main
    keyboard.keyboardInput?.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
      MainActor.assumeIsolated {
        guard let self else { return }
        let usage = UIKeyboardHIDUsage(rawValue: keyCode.rawValue) ?? .keyboardErrorUndefined
        for listener in self.listeners.values { listener.onKey(usage, pressed) }
      }
    }
  }

  private func detach() {
    attachedKeyboard?.keyboardInput?.keyChangedHandler = nil
    attachedKeyboard = nil
  }
}

/// Bridges `DictationKeyMachine` and its arm timer inside a SwiftUI view.
@MainActor
final class DictationShortcutController {
  weak var window: UIWindow?
  var shortcut: DictationShortcut = .default
  var onStart: (UIWindow?) -> Int? = { _ in nil }
  var onFinish: (Int) -> Void = { _ in }
  var onCancel: (Int) -> Void = { _ in }

  private var machine = DictationKeyMachine()
  private var armTask: Task<Void, Never>?
  private var ownedRecording: Int?

  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  func handle(key: UIKeyboardHIDUsage, isPressed: Bool) {
    let trackedRelease = !isPressed && machine.pressedKeys.contains(key)
    guard trackedRelease || DictationKeyClient.isFrontWindow(window) || machine.state != .idle else { return }
    apply(machine.handle(key: key, isPressed: isPressed, shortcut: shortcut))
  }

  func reset() {
    apply(machine.reset())
  }

  private func apply(_ output: DictationKeyMachine.Output) {
    switch output {
    case .none:
      break
    case .scheduleArm:
      armTask?.cancel()
      armTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: DictationKeyMachine.armDelay)
        guard let self, !Task.isCancelled else { return }
        self.armTask = nil
        guard DictationKeyClient.isFrontWindow(self.window) else {
          self.reset()
          return
        }
        self.apply(self.machine.armTimerFired(shortcut: self.shortcut))
      }
    case .cancelArm:
      armTask?.cancel()
      armTask = nil
    case .start:
      if let recording = onStart(window) {
        ownedRecording = recording
      } else {
        ownedRecording = nil
        machine.abortStart()
      }
    case .finish:
      armTask?.cancel()
      armTask = nil
      if let recording = ownedRecording {
        ownedRecording = nil
        onFinish(recording)
      }
    case .cancel:
      armTask?.cancel()
      armTask = nil
      if let recording = ownedRecording {
        ownedRecording = nil
        onCancel(recording)
      }
    }
  }
}

/// Listens for the configured hardware-keyboard hold-to-dictate shortcut in its
/// own observation scope so `HomeView.body` stays unaffected by shortcut changes.
struct DictationShortcutMonitorModifier: ViewModifier {
  let isActive: Bool
  let onStart: (UIWindow?) -> Int?
  let onFinish: (Int) -> Void
  let onCancel: (Int) -> Void

  @Shared(.dictationShortcut) private var shortcut = .default
  @Environment(\.dictationKey) private var dictationKey
  @Environment(\.scenePhase) private var scenePhase
  @State private var controller = DictationShortcutController()

  private var listens: Bool {
    !shortcut.isEmpty && isActive && scenePhase == .active
  }

  func body(content: Content) -> some View {
    controller.shortcut = shortcut
    controller.onStart = onStart
    controller.onFinish = onFinish
    controller.onCancel = onCancel

    return content
      .background {
        ShortcutWindowProbe { window in
          controller.window = window
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .task(id: listens) {
        guard listens else { return }
        await dictationKey.monitor(
          { key, pressed in controller.handle(key: key, isPressed: pressed) },
          { controller.reset() }
        )
      }
      .onChange(of: listens) { _, active in
        if !active { controller.reset() }
      }
      .onChange(of: shortcut) { _, _ in
        controller.reset()
      }
      .onDisappear {
        controller.reset()
      }
  }
}
