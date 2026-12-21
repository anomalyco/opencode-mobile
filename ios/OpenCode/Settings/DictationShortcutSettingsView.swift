import SwiftUI

/// Settings › Sessions › Dictation Key: configure the hardware-keyboard
/// modifier key held to dictate (defaults to Option `⌥`, matching Hex).
struct DictationShortcutSettingsView: View {
  let shortcut: DictationShortcut
  let onChange: (DictationShortcut) -> Void

  @MainActor
  private final class WindowBox {
    weak var window: UIWindow?
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  }

  @Environment(\.dictationKey) private var dictationKey
  @Environment(\.scenePhase) private var scenePhase
  @State private var windowBox = WindowBox()
  @State private var isRecording = false
  @State private var recorder = DictationShortcutRecorder()
  @State private var preview: DictationShortcut?
  @State private var showsModifierOnlyHint = false

  var body: some View {
    List {
      Section {
        Button {
          if isRecording {
            stopRecording()
          } else {
            recorder.reset()
            preview = nil
            showsModifierOnlyHint = false
            isRecording = true
          }
        } label: {
          LabeledContent("Dictation Key") {
            Text(recorderValue)
              .foregroundStyle(isRecording ? Color.accentColor : Color.secondary)
          }
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("dictation-shortcut-recorder")
        if showsModifierOnlyHint {
          Text("Use modifier keys only, such as Option, Control, Shift, or Command.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("Shortcut")
      } footer: {
        Text("Tap and press a modifier key or chord on a hardware keyboard (Esc to cancel). Hold the key while viewing a session to dictate, then let go to insert into your message. Pressing another key while holding cancels it so shortcuts and accented letters keep working.")
      }

      Section {
        ForEach(DictationShortcut.presets) { preset in
          Button {
            stopRecording()
            onChange(preset.shortcut)
          } label: {
            HStack(spacing: 8) {
              Text(preset.title)
                .foregroundStyle(.primary)
              Spacer(minLength: 8)
              if !preset.shortcut.isEmpty {
                Text(preset.shortcut.compactLabel)
                  .foregroundStyle(.secondary)
              }
              if preset.shortcut == shortcut {
                Image(systemName: "checkmark")
                  .font(.body.weight(.semibold))
                  .foregroundStyle(.tint)
                  .accessibilityHidden(true)
              }
            }
          }
          .accessibilityAddTraits(preset.shortcut == shortcut ? .isSelected : [])
          .accessibilityIdentifier("dictation-shortcut-preset-\(preset.id)")
        }
      } header: {
        Text("Presets")
      } footer: {
        Text("On iPad, Full Keyboard Access in Accessibility settings may capture hardware modifier keys before OpenCode sees them.")
      }

      if shortcut != .default {
        Section {
          Button("Reset to Default") {
            stopRecording()
            onChange(.default)
          }
          .accessibilityIdentifier("dictation-shortcut-reset")
        }
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Dictation Key")
    .screenName("Settings › Sessions › Dictation Key")
    .navigationBarTitleDisplayMode(.inline)
    .background {
      ShortcutWindowProbe { window in
        windowBox.window = window
      }
      .frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
    .task(id: isRecording && scenePhase == .active) {
      guard isRecording, scenePhase == .active else { return }
      await dictationKey.monitor(
        { key, pressed in handleRecordedKey(key, isPressed: pressed) },
        { stopRecording() }
      )
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { stopRecording() }
    }
    .onDisappear {
      stopRecording()
    }
  }

  private var recorderValue: String {
    guard isRecording else { return shortcut.label }
    return preview?.label ?? "Press shortcut…"
  }

  private func stopRecording() {
    isRecording = false
    recorder.reset()
    preview = nil
  }

  private func handleRecordedKey(_ key: UIKeyboardHIDUsage, isPressed: Bool) {
    guard DictationKeyClient.isFrontWindow(windowBox.window) else { return }
    switch recorder.handle(key: key, isPressed: isPressed) {
    case .none:
      break
    case let .updated(candidate):
      showsModifierOnlyHint = false
      preview = candidate
    case let .committed(captured):
      showsModifierOnlyHint = false
      stopRecording()
      onChange(captured)
    case .cancelled:
      showsModifierOnlyHint = false
      stopRecording()
    case .rejectedNonModifier:
      preview = nil
      showsModifierOnlyHint = true
    }
  }
}
