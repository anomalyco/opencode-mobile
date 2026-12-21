import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct DictationShortcutTests {
  @Test func rawValueRoundTripsDefaultOffAllPresetsAndRejectsInvalid() {
    #expect(DictationShortcut.default == DictationShortcut(option: .either))
    #expect(DictationShortcut.default.rawValue == "option")
    #expect(DictationShortcut.default.label == "Option (⌥)")
    #expect(DictationShortcut.default.compactLabel == "⌥")

    #expect(DictationShortcut.off.isEmpty)
    #expect(DictationShortcut.off.rawValue == "off")
    #expect(DictationShortcut.off.label == "Off")
    #expect(DictationShortcut(rawValue: "") == .off)

    for preset in DictationShortcut.presets {
      let decoded = DictationShortcut(rawValue: preset.shortcut.rawValue)
      #expect(decoded == preset.shortcut, "Round-trip failed for \(preset.id)")
    }

    let custom = DictationShortcut(control: .either, option: .both, shift: .either)
    #expect(DictationShortcut(rawValue: custom.rawValue) == custom)
    #expect(DictationShortcut(rawValue: "bogus") == nil)
    #expect(DictationShortcut(rawValue: "option+option") == nil)
    #expect(DictationShortcut(rawValue: "middle-option") == nil)
  }

  @Test func labelsFormatSingleAndChordShortcuts() {
    #expect(DictationShortcut(option: .left).label == "Left Option (⌥)")
    #expect(DictationShortcut(option: .left).compactLabel == "Left ⌥")
    #expect(DictationShortcut(option: .right).label == "Right Option (⌥)")
    #expect(DictationShortcut(option: .both).label == "Both Options (⌥⌥)")
    #expect(DictationShortcut(option: .both).compactLabel == "⌥⌥")
    #expect(DictationShortcut(control: .either, option: .either).label == "⌃⌥")
    #expect(DictationShortcut(control: .either, option: .either).compactLabel == "⌃⌥")
    #expect(DictationShortcut(command: .right).compactLabel == "Right ⌘")
  }

  @Test func recordedPeakMatchesHexSideRules() {
    #expect(DictationShortcut.fromRecordedPeak([]) == nil)
    // Lone modifier keeps its physical side.
    #expect(DictationShortcut.fromRecordedPeak([.keyboardLeftAlt]) == DictationShortcut(option: .left))
    #expect(DictationShortcut.fromRecordedPeak([.keyboardRightGUI]) == DictationShortcut(command: .right))
    // Both sides of one modifier stay .both.
    #expect(DictationShortcut.fromRecordedPeak([.keyboardLeftAlt, .keyboardRightAlt]) == DictationShortcut(option: .both))
    // Multi-modifier chord widens single sides to .either, keeping .both.
    #expect(
      DictationShortcut.fromRecordedPeak([.keyboardLeftControl, .keyboardRightAlt])
        == DictationShortcut(control: .either, option: .either)
    )
    #expect(
      DictationShortcut.fromRecordedPeak([.keyboardLeftControl, .keyboardLeftAlt, .keyboardRightAlt])
        == DictationShortcut(control: .either, option: .both)
    )
  }

  @Test func matchingRespectsSidesAndRejectsExtraKeys() {
    let either = DictationShortcut(option: .either)
    #expect(either.matchesExact([.keyboardLeftAlt]))
    #expect(either.matchesExact([.keyboardRightAlt]))
    #expect(either.matchesExact([.keyboardLeftAlt, .keyboardRightAlt]))
    #expect(!either.matchesExact([.keyboardLeftAlt, .keyboardLeftGUI]))
    #expect(!either.matchesExact([.keyboardLeftAlt, .keyboardA]))

    let leftOnly = DictationShortcut(option: .left)
    #expect(leftOnly.matchesExact([.keyboardLeftAlt]))
    #expect(!leftOnly.matchesExact([.keyboardRightAlt]))
    #expect(!leftOnly.matchesExact([.keyboardLeftAlt, .keyboardRightAlt]))

    let both = DictationShortcut(option: .both)
    #expect(!both.matchesExact([.keyboardLeftAlt]))
    #expect(both.matchesExact([.keyboardLeftAlt, .keyboardRightAlt]))
  }

  @Test func keyMachineHandlesHoldReleaseStrayTapChordsAndAbort() {
    var machine = DictationKeyMachine()
    let option = DictationShortcut.default

    // Full hold -> arm -> start -> release -> finish.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.state == .arming)
    #expect(machine.armTimerFired(shortcut: option) == .start)
    #expect(machine.state == .recording)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: option) == .finish)
    #expect(machine.state == .idle)

    // Brief stray tap released before arm delay cancels quietly without starting.
    #expect(machine.handle(key: .keyboardRightAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.handle(key: .keyboardRightAlt, isPressed: false, shortcut: option) == .cancelArm)
    #expect(machine.state == .idle)
    #expect(machine.armTimerFired(shortcut: option) == .none)

    // Chord (Option + Backspace) before arm delay cancels and stays suppressed until release.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.handle(key: .keyboardDeleteOrBackspace, isPressed: true, shortcut: option) == .cancelArm)
    #expect(machine.state == .suppressed)
    #expect(machine.handle(key: .keyboardDeleteOrBackspace, isPressed: false, shortcut: option) == .none)
    #expect(machine.state == .suppressed)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: option) == .none)
    #expect(machine.state == .idle)

    // Escape or another key while actively recording cancels and suppresses until release.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.armTimerFired(shortcut: option) == .start)
    #expect(machine.handle(key: .keyboardEscape, isPressed: true, shortcut: option) == .cancel)
    #expect(machine.state == .suppressed)
    #expect(machine.handle(key: .keyboardEscape, isPressed: false, shortcut: option) == .none)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: option) == .none)
    #expect(machine.state == .idle)

    // Command held first (e.g. ⌥⌘↑) never arms when Option joins.
    #expect(machine.handle(key: .keyboardLeftGUI, isPressed: true, shortcut: option) == .none)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .none)
    #expect(machine.state == .suppressed)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: option) == .none)
    #expect(machine.handle(key: .keyboardLeftGUI, isPressed: false, shortcut: option) == .none)
    #expect(machine.state == .idle)

    // Declined start (e.g. call active or mic-button recording) won't finish on release.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.armTimerFired(shortcut: option) == .start)
    machine.abortStart()
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: option) == .none)
    #expect(machine.state == .idle)

    // Multi-modifier chord waits until all modifiers release after finishing.
    let chord = DictationShortcut(control: .either, option: .either)
    #expect(machine.handle(key: .keyboardLeftControl, isPressed: true, shortcut: chord) == .none)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: chord) == .scheduleArm)
    #expect(machine.armTimerFired(shortcut: chord) == .start)
    #expect(machine.handle(key: .keyboardLeftControl, isPressed: false, shortcut: chord) == .finish)
    #expect(machine.state == .suppressed)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: chord) == .none)
    #expect(machine.state == .idle)

    // Reset cancels arming and finishes active recording.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.reset() == .cancelArm)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: option) == .scheduleArm)
    #expect(machine.armTimerFired(shortcut: option) == .start)
    #expect(machine.reset() == .finish)

    // Off ignores keys.
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: true, shortcut: .off) == .none)
    #expect(machine.handle(key: .keyboardLeftAlt, isPressed: false, shortcut: .off) == .none)
  }

  @Test func recorderCapturesModifiersRejectsNonModifiersAndCancelsOnEscape() {
    var recorder = DictationShortcutRecorder()

    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: true) == .updated(DictationShortcut(option: .left)))
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: false) == .committed(DictationShortcut(option: .left)))

    #expect(recorder.handle(key: .keyboardLeftControl, isPressed: true) == .updated(DictationShortcut(control: .left)))
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: true) == .updated(DictationShortcut(control: .either, option: .either)))
    #expect(recorder.handle(key: .keyboardLeftControl, isPressed: false) == .none)
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: false) == .committed(DictationShortcut(control: .either, option: .either)))

    // Non-modifier is rejected and nothing commits on release.
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: true) == .updated(DictationShortcut(option: .left)))
    #expect(recorder.handle(key: .keyboardA, isPressed: true) == .rejectedNonModifier)
    #expect(recorder.handle(key: .keyboardA, isPressed: false) == .none)
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: false) == .none)

    // Holding Control, tapping Option, then tapping Shift keeps the peak 2-key chord (not a 3-key union).
    #expect(recorder.handle(key: .keyboardLeftControl, isPressed: true) == .updated(DictationShortcut(control: .left)))
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: true) == .updated(DictationShortcut(control: .either, option: .either)))
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: false) == .none)
    #expect(recorder.handle(key: .keyboardLeftShift, isPressed: true) == .updated(DictationShortcut(control: .either, option: .either)))
    #expect(recorder.handle(key: .keyboardLeftShift, isPressed: false) == .none)
    #expect(recorder.handle(key: .keyboardLeftControl, isPressed: false) == .committed(DictationShortcut(control: .either, option: .either)))

    // Escape cancels recording.
    #expect(recorder.handle(key: .keyboardLeftAlt, isPressed: true) == .updated(DictationShortcut(option: .left)))
    #expect(recorder.handle(key: .keyboardEscape, isPressed: true) == .cancelled)
  }

  @MainActor
  @Test func homeSettingsUpdatesDictationShortcutSharedKey() async {
    @Shared(.dictationShortcut) var shortcut = .default
    let previous = shortcut
    defer { $shortcut.withLock { $0 = previous } }

    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server, isSidebarShown: Shared(value: false))) {
      HomeSettingsFeature()
    }
    await store.send(.dictationShortcutChanged(DictationShortcut(option: .right)))
    #expect(shortcut == DictationShortcut(option: .right))
    await store.send(.dictationShortcutChanged(.off))
    #expect(shortcut == .off)
  }
}
