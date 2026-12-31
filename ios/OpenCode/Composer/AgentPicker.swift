import ComposableArchitecture
import Sharing
import SwiftUI

// Agent Selection (`agentSelection`, OC-511): choose the primary
// agent (Build, Plan, or a custom one) from the composer.

extension SharedKey where Self == AppStorageKey<String>.Default {
  /// The agent new sessions start with (an agent ID); empty is the server's default.
  nonisolated static var defaultAgentID: Self {
    Self[.appStorage("default-agent"), default: ""]
  }
}

extension SharedKey where Self == FileStorageKey<[String: StoredAgentPick]>.Default {
  /// The agent pick each session holds for its next send (session ID → pick).
  nonisolated static var sessionAgents: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "session-agent-picks.json")), default: [:]]
  }
}

extension SharedKey where Self == FileStorageKey<[String: String]>.Default {
  /// The last agent earlier builds picked in each session, kept after it was
  /// applied. Dropped at launch (`AppFeature.State.migrateBeforeRestore`).
  nonisolated static var legacySessionAgents: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "session-agents.json")), default: [:]]
  }
}

extension SharedKey where Self == FileStorageKey<[OpenCodeAutocompleteAgent]>.Default {
  /// The primary agents last listed, for Settings' Default Agent.
  nonisolated static var knownPrimaryAgents: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "primary-agents.json")), default: []]
  }
}

nonisolated extension OpenCodeAutocompleteAgent {
  /// The agents a person can choose: primary (or all-mode) and not hidden.
  static func choosable(_ agents: [OpenCodeAutocompleteAgent]) -> [OpenCodeAutocompleteAgent] {
    agents.filter { !$0.hidden && ($0.mode == "primary" || $0.mode == "all") }
  }

  /// “build” → “Build”: servers name built-in agents in lowercase.
  var displayName: String {
    name == id ? AgentDisplayName.titleCased(name) : name
  }
}

/// The agent chip beside the model chip. The row shows it while Agent
/// Selection is on: a view whose whole body is that check crashes debug
/// builds when the setting changes.
struct ComposerAgentChip: View {
  let store: StoreOf<SessionFeature>
  var isFolded = false

  var body: some View {
    AgentChip(
      name: store.currentAgentName,
      currentID: store.currentAgentID,
      agents: store.primaryAgents,
      onOpen: { store.send(.agentsRequested) },
      onPick: { store.send(.agentPicked($0)) }
    )
    // Two names side by side need more air than + and one, and when both
    // are long the model's is the one that truncates.
    .padding(.trailing, 8)
    .layoutPriority(1)
    .composerHidden(isFolded)
  }
}

/// The composer's agent chip: the current agent's name, opening a menu of
/// the server's primary agents.
struct AgentChip: View {
  var name: String
  var currentID: String?
  var agents: [OpenCodeAutocompleteAgent]
  var onOpen: () -> Void
  var onPick: (String) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 6) {
      // A long name leaves room for the model's.
      CappedWidthLayout(maxWidth: 96) {
        ZStack(alignment: .leading) {
          Text(name)
            .lineLimit(1)
            .foregroundStyle(.primary)
            .id(name)
            .transition(.motionRoll(.up, reduceMotion: reduceMotion))
        }
      }
      Image(systemName: "chevron.down")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
    }
    .font(.subheadline.weight(.medium))
    .geometryGroup()
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: name)
    .frame(minWidth: 44, minHeight: 44)
    .accessibilityElement(children: .ignore)
    .accessibilityHidden(true)
    // A closing menu shows its label at the old name's width, cutting off
    // the new one, so the name is drawn under a clear menu.
    .overlay { menu }
  }

  private var menu: some View {
    Menu {
      if agents.isEmpty {
        Text("Loading Agents…")
      } else {
        ForEach(agents) { agent in
          // A menu's toggle draws the system checkmark.
          Toggle(agent.displayName, isOn: Binding(get: { agent.id == currentID }, set: { _ in onPick(agent.id) }))
        }
      }
    } label: {
      Color.clear.openCodeTapTarget() // tap-target: ok an overlay, so it's offered only the name's own frame
    }
    .menuOrder(.fixed)
    .buttonStyle(.plain)
    .offset(y: ComposerLayout.pickerTargetDrop)
    // Mounted as the composer expands: the list is fresh before it opens.
    .task { onOpen() }
    .accessibilityLabel("Choose agent")
    .accessibilityValue(name)
    .accessibilityIdentifier("composer-agent")
  }
}

/// Settings › Sessions › Default Agent: the agent new sessions start with,
/// only while Agent Selection is on.
struct DefaultAgentSection: View {
  var onChange: (String) -> Void
  @Shared(.defaultAgentID) private var selection = ""
  @Shared(.knownPrimaryAgents) private var agents: [OpenCodeAutocompleteAgent] = []

  var body: some View {
    Section {
      Picker("Default Agent", selection: Binding(get: { selection }, set: onChange)) {
        Text("Server Default").tag("")
        ForEach(agents) { agent in
          Text(agent.displayName).tag(agent.id)
        }
        // A saved agent this server doesn't list stays choosable.
        if !selection.isEmpty, !agents.contains(where: { $0.id == selection }) {
          Text(AgentDisplayName.titleCased(selection)).tag(selection)
        }
      }
      .accessibilityIdentifier("settings-default-agent")
    } footer: {
      Text("New sessions start with this agent. Each session remembers the one you choose.")
    }
  }
}
