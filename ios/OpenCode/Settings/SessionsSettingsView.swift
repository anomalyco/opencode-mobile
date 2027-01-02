import Sharing
import SwiftUI

/// Settings › Sessions: Open at Launch, New Sessions (where they start) and
/// Composer (Return Key Sends, Agent Selection and the default agent).
struct SessionsSettingsView: View {
  /// The folder the connected server was started in, once it has said.
  var defaultDirectory: String?
  /// This server's Open at Launch, and its chosen session's title.
  var openAtLaunch: OpenAtLaunch = OpenAtLaunch.defaultBase.choice
  var openAtLaunchTitle: String?
  /// The connected server, for per-server Remote Dictation settings.
  var server: OpenCodeServer? = nil
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Shared(.returnKeySends) private var returnKeySends = false
  @Shared(.agentSelection) private var agentSelection
  @Shared(.sendVoiceAsAudio) private var sendVoiceAsAudio = false
  @Shared(.remoteDictation) private var remoteDictation = false
  @Shared(.dictationShortcut) private var dictationShortcut = .default
  @Shared(.newSessionStart) private var newSessionStart = .defaultDirectory

  var body: some View {
    List {
      Section {
        Picker("Open at Launch", selection: Binding(get: { openAtLaunch }, set: { send(.openAtLaunchChanged($0)) })) {
          Text("New Session").tag(OpenAtLaunch.newSession)
          Text("Last Session").tag(OpenAtLaunch.lastSession)
          if openAtLaunch.sessionID != nil {
            Text(openAtLaunchTitle ?? "Session").tag(openAtLaunch)
          }
        }
        .accessibilityIdentifier("settings-open-at-launch")
      } footer: {
        Text("What the app shows when you open it, or come back after an hour away.")
      }
      Section {
        Picker("Start In", selection: Binding(get: { newSessionStart }, set: { send(.newSessionStartChanged($0)) })) {
          ForEach(NewSessionStart.allCases) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("settings-new-session-start")
      } header: {
        Text("New Sessions")
      } footer: {
        Text(startFooter)
      }
      Section {
        Toggle("Return Key Sends", isOn: Binding(get: { returnKeySends }, set: { send(.returnKeySendsChanged($0)) }))
          .accessibilityIdentifier("settings-return-key-sends")
      } header: {
        Text("Composer")
      } footer: {
        Text("⌘↩\u{FE0E} always sends.")
      }
      Section {
        Toggle("Agent Selection", isOn: Binding(get: { agentSelection }, set: { send(.agentSelectionChanged($0)) }))
          .accessibilityIdentifier("settings-agent-selection")
      }
      RemoteDictationSettingsSection(server: server, isEnabled: remoteDictation) { send(.remoteDictationChanged($0)) }
      Section {
        Toggle("Send Voice as Audio", isOn: Binding(get: { sendVoiceAsAudio }, set: { send(.sendVoiceAsAudioChanged($0)) }))
          .accessibilityIdentifier("settings-send-voice-as-audio")
      } footer: {
        Text("Compatible models hear your recording. Stop before sending to edit the text instead.")
      }
      Section {
        NavigationLink {
          DictationShortcutSettingsView(shortcut: dictationShortcut) { send(.dictationShortcutChanged($0)) }
        } label: {
          LabeledContent("Dictation Key", value: dictationShortcut.compactLabel)
        }
        .accessibilityIdentifier("settings-dictation-shortcut")
      } footer: {
        Text("Hold on a hardware keyboard to dictate into your message.")
      }
      if agentSelection {
        DefaultAgentSection { send(.defaultAgentChanged($0)) }
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Sessions")
    .screenName("Settings › Sessions")
    .navigationBarTitleDisplayMode(.inline)
  }

  private var startFooter: String {
    switch (newSessionStart, defaultDirectory) {
    case let (.defaultDirectory, directory?): "New sessions start in \(directory), where the server was started."
    case (.defaultDirectory, nil): "New sessions start in the folder the server was started in."
    case (.recentProject, _): "New sessions start in the project you used most recently."
    }
  }
}
