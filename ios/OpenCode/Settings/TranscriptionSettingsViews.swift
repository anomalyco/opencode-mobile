import ComposableArchitecture
import SwiftUI

/// Settings › Sessions: the Remote Dictation switch and, while on with a
/// server, its model, variant and advanced prompt controls.
struct RemoteDictationSettingsSection: View {
  let server: OpenCodeServer?
  let isEnabled: Bool
  let onToggle: (Bool) -> Void

  var body: some View {
    if isEnabled, let server {
      TranscriptionSettingsSection(server: server, isEnabled: isEnabled, onToggle: onToggle)
        .id(server.persistenceID)
    } else {
      Section {
        Toggle("Remote Dictation", isOn: Binding(get: { isEnabled }, set: { onToggle($0) }))
          .accessibilityIdentifier("settings-remote-dictation")
      } footer: {
        if isEnabled {
          Text("Connect to a server to configure remote dictation.")
        }
      }
    }
  }
}

/// The rows under Remote Dictation while it is on and a server is available.
private struct TranscriptionSettingsSection: View {
  let server: OpenCodeServer
  let isEnabled: Bool
  let onToggle: (Bool) -> Void
  @State private var storeSlot = MadeOnce<StoreOf<TranscriptionSettingsFeature>>()
  @State private var showsAdvanced = false

  private var store: StoreOf<TranscriptionSettingsFeature> {
    storeSlot.make {
      Store(initialState: TranscriptionSettingsFeature.State(server: server)) {
        TranscriptionSettingsFeature()
      }
    }
  }

  var body: some View {
    let store = store
    let settings = store.settingsByServer[server.persistenceID] ?? TranscriptionSettings()
    let resolved = resolveTranscription(settings, models: store.models)
    let resolvedEntry = resolved.model.flatMap { store.models.findModel($0) }
    let resolvedModel = resolved.model
    let modelSummary = modelRowSummary(settings: settings, resolved: resolved)
    let sortedVariants = ModelVariant.sorted(resolvedEntry?.model.variants ?? [])
    let currentVariant = resolvedModel?.variant
    let lowestChatVariant: String? = if let entry = resolvedEntry, !entry.isDedicated {
      sortedVariants.first
    } else {
      nil
    }
    Section {
      Toggle("Remote Dictation", isOn: Binding(get: { isEnabled }, set: { onToggle($0) }))
        .accessibilityIdentifier("settings-remote-dictation")
      if store.support == .unsupported {
        Text(TranscriptionCopy.unsupportedServer)
          .font(.footnote)
          .foregroundStyle(.secondary)
        Button("Try Again") { store.send(.task) }
          .accessibilityIdentifier("transcription-try-again")
      } else {
        NavigationLink {
          TranscriptionModelPickerView(store: store)
        } label: {
          LabeledContent("Model", value: modelSummary)
        }
        .accessibilityIdentifier("transcription-model-row")
        if !sortedVariants.isEmpty || currentVariant != nil {
          SettingsMenuRow(
            "Variant",
            value: currentVariant.map { ModelVariant.label($0) } ?? "Default",
            selection: Binding<String?>(
              get: { currentVariant },
              set: { store.send(.variantPicked($0)) }
            )
          ) {
            Text("Default").tag(String?.none)
            ForEach(sortedVariants, id: \.self) { variant in
              Text(variant == lowestChatVariant ? "\(ModelVariant.label(variant)) · Recommended" : ModelVariant.label(variant))
                .tag(Optional(variant))
            }
            if let currentVariant, !sortedVariants.contains(currentVariant) {
              Text(ModelVariant.label(currentVariant)).tag(Optional(currentVariant))
            }
          }
          .accessibilityIdentifier("transcription-variant-row")
        }
        if let loadError = store.loadError {
          LabeledContent("Couldn’t Load Models", value: loadError)
          Button("Try Again") { store.send(.task) }
            .accessibilityIdentifier("transcription-load-try-again")
        }
        DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
          VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Language") {
              TextField("Auto", text: Binding(
                get: { settings.language ?? "" },
                set: { store.send(.languageChanged($0)) }
              ))
              .multilineTextAlignment(.trailing)
              .autocorrectionDisabled()
              .textInputAutocapitalization(.never)
              .accessibilityIdentifier("transcription-language-field")
            }
            Text("Optional language hint, such as en or zh. Leave blank to detect automatically.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          VStack(alignment: .leading, spacing: 8) {
            Text("Prompt")
            TextField("Names, terms, or context", text: Binding(
              get: { settings.prompt ?? "" },
              set: { store.send(.promptChanged($0)) }
            ), axis: .vertical)
            .lineLimit(3...6)
            .accessibilityIdentifier("transcription-prompt-field")
            Text("Guides spelling and phrasing. Recent session context and your current draft are added automatically.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        .accessibilityIdentifier("transcription-advanced-toggle")
      }
    } footer: {
      if store.support != .unsupported {
        Text("Sends recorded audio to the connected OpenCode server instead of the on-device speech recognizer.")
      }
    }
    .task {
      let saved = store.settingsByServer[server.persistenceID]
      let hasAdvanced = !(saved?.language?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        || !(saved?.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      if hasAdvanced { showsAdvanced = true }
      if !store.isLoading && store.models.isEmpty && store.loadError == nil && store.support != .unsupported {
        store.send(.task)
      }
    }
  }

  private func modelRowSummary(settings: TranscriptionSettings, resolved: ResolvedTranscription) -> String {
    if let savedModel = settings.model {
      return transcriptionModelDisplayName(savedModel, models: store.models)
    }
    if let resolvedModel = resolved.model {
      return "Default (\(transcriptionModelDisplayName(resolvedModel, models: store.models)))"
    }
    if !store.isLoading && store.loadError == nil && resolved.source == .none {
      return "Choose a model"
    }
    return "Default"
  }
}
