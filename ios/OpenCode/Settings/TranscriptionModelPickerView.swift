import ComposableArchitecture
import SwiftUI

/// One provider's models in the picker, in first-seen order.
nonisolated private struct TranscriptionProviderGroup: Identifiable {
  let title: String
  var entries: [TranscriptionModel]
  var id: String { title }
}

/// Settings › Sessions › Model: picks the model Remote Dictation sends audio
/// to: a dedicated transcription model or an audio-capable chat model.
struct TranscriptionModelPickerView: View {
  let store: StoreOf<TranscriptionSettingsFeature>
  @State private var query = ""
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let settings = store.settingsByServer[store.server.persistenceID] ?? TranscriptionSettings()
    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let defaultModel = resolveTranscription(TranscriptionSettings(), models: store.models).model
    let candidates = modelCandidates(for: settings)
    let ranked = rankedCandidates(candidates, query: trimmedQuery)
    let groups = Self.groups(ranked)
    let isUnsupported = store.support == .unsupported
    let contentReady = !isUnsupported && (!store.models.isEmpty || (!store.isLoading && store.loadError == nil))
    List {
      if contentReady {
        if trimmedQuery.isEmpty, let defaultModel {
          Section {
            Button {
              store.send(.modelPicked(nil))
              dismiss()
            } label: {
              HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("Default")
                  Text(transcriptionModelDisplayName(defaultModel, models: store.models))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if settings.model == nil {
                  Image(systemName: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                }
              }
              .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
              .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("transcription-default")
            .accessibilityAddTraits(settings.model == nil ? .isSelected : [])
          }
        }
        ForEach(groups) { group in
          Section(group.title) {
            ForEach(group.entries) { entry in
              row(entry, saved: settings.model)
            }
          }
        }
      }
    }
    .listSectionSpacing(.compact)
    .overlay {
      if store.isLoading && store.models.isEmpty {
        ProgressView()
      } else if isUnsupported {
        ContentUnavailableView {
          Label("Remote Dictation", systemImage: "exclamationmark.triangle")
        } description: {
          Text(TranscriptionCopy.unsupportedServer)
        } actions: {
          Button("Try Again") { store.send(.task) }
        }
      } else if let loadError = store.loadError, store.models.isEmpty {
        ContentUnavailableView {
          Label("Couldn’t Load Models", systemImage: "exclamationmark.triangle")
        } description: {
          Text(loadError)
        } actions: {
          Button("Try Again") { store.send(.task) }
        }
      } else if candidates.isEmpty && trimmedQuery.isEmpty {
        ContentUnavailableView {
          Label("No Compatible Models", systemImage: "waveform")
        } description: {
          Text("Connect a transcription model or an audio-capable model on this server.")
        } actions: {
          Button("Try Again") { store.send(.task) }
        }
      } else if !trimmedQuery.isEmpty && ranked.isEmpty {
        ContentUnavailableView("No Matching Models", systemImage: "magnifyingglass")
      }
    }
    .searchable(text: $query, prompt: "Search Models")
    .navigationTitle("Model")
    .screenName("Settings › Sessions › Model")
    .navigationBarTitleDisplayMode(.inline)
    .task {
      if !store.isLoading && store.models.isEmpty && store.loadError == nil && store.support != .unsupported {
        store.send(.task)
      }
    }
  }

  private func modelCandidates(for settings: TranscriptionSettings) -> [TranscriptionModel] {
    var candidates = store.models
    if let saved = settings.model, store.models.findModel(saved) == nil {
      let placeholderModel = OpenCodeModel(
        modelID: saved.id,
        providerID: saved.providerID,
        name: saved.id,
        variants: [saved.variant].compactMap { $0 }
      )
      candidates.append(TranscriptionModel(model: placeholderModel, isDedicated: false))
    }
    return candidates
  }

  private func rankedCandidates(_ candidates: [TranscriptionModel], query: String) -> [TranscriptionModel] {
    guard !query.isEmpty else { return candidates }
    let byID = Dictionary(candidates.map { ($0.model.id, $0) }, uniquingKeysWith: { first, _ in first })
    return ModelSearch.rank(candidates.map(\.model), query: query).compactMap { byID[$0.id] }
  }

  @ViewBuilder
  private func row(_ entry: TranscriptionModel, saved: OpenCodeModelRef?) -> some View {
    let isSelected = saved.map { entry.model.matches($0) || (entry.model.providerID == $0.providerID && entry.model.modelID == $0.id) } ?? false
    Button {
      store.send(.modelPicked(entry.model.ref(variant: entry.defaultPickedVariant)))
      dismiss()
    } label: {
      HStack(spacing: 10) {
        ProviderIcon(providerID: entry.model.providerID, canonical: entry.model.canonicalProviderID)
          .frame(width: 20, height: 20)
          .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(entry.model.name)
          if TranscriptionSettings.isRecommendedDefault(entry.model) {
            Text("Recommended")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 4)
        if isSelected {
          Image(systemName: "checkmark")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
        }
      }
      .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("transcription-option-\(entry.model.id)")
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private static func groups(_ entries: [TranscriptionModel]) -> [TranscriptionProviderGroup] {
    var groups: [TranscriptionProviderGroup] = []
    var indexByTitle: [String: Int] = [:]
    for entry in entries {
      let title = entry.model.providerTitle
      if let index = indexByTitle[title] {
        groups[index].entries.append(entry)
      } else {
        indexByTitle[title] = groups.count
        groups.append(TranscriptionProviderGroup(title: title, entries: [entry]))
      }
    }
    return groups
  }
}
