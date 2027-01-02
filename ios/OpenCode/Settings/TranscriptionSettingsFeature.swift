import ComposableArchitecture
import Foundation
import Sharing

/// Remote Dictation's Settings › Sessions state: server transcription models,
/// route support, and this server's saved model, language and prompt.
@Reducer
struct TranscriptionSettingsFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var models: [TranscriptionModel] = []
    var support: TranscriptionSupport = .unknown
    var isLoading = false
    var loadError: String? = nil
    @Shared(.transcriptionSettingsByServer) var settingsByServer: [String: TranscriptionSettings] = [:]

    init(server: OpenCodeServer) {
      self.server = server
    }
  }

  enum Action: Equatable, Sendable {
    case task
    case loaded(support: TranscriptionSupport, models: Result<[TranscriptionModel], OpenCodeClientError>)
    case modelPicked(OpenCodeModelRef?)
    case variantPicked(String?)
    case languageChanged(String)
    case promptChanged(String)
  }

  @Dependency(\.openCodeClient) var openCodeClient

  nonisolated private enum CancelID { case load }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        state.isLoading = true
        state.loadError = nil
        let server = state.server
        return .run { [openCodeClient] send in
          async let support: TranscriptionSupport = openCodeClient.transcriptionSupport(server)
          let models: Result<[TranscriptionModel], OpenCodeClientError>
          do throws(OpenCodeClientError) {
            models = .success(try await openCodeClient.transcriptionModels(server, nil))
          } catch {
            models = .failure(error)
          }
          let resolvedSupport = await support
          guard !Task.isCancelled else { return }
          await send(.loaded(support: resolvedSupport, models: models))
        }
        .cancellable(id: CancelID.load, cancelInFlight: true)

      case let .loaded(support, models):
        state.isLoading = false
        state.support = support
        if support == .unsupported {
          state.models = []
          state.loadError = nil
        } else {
          switch models {
          case let .success(models):
            state.models = models
            state.loadError = nil
          case let .failure(error):
            state.loadError = error.message.isEmpty ? "Couldn’t Load Models" : error.message
          }
        }
        return .none

      case let .modelPicked(model):
        return updateSettings(&state) { current in
          var next = current
          next.model = model
          return next
        }

      case let .variantPicked(variant):
        let models = state.models
        return updateSettings(&state) { current in
          var next = current
          if var saved = current.model {
            saved.variant = variant
            next.model = saved
            return next
          }
          guard let resolved = resolveTranscription(current, models: models).model else { return current }
          let base = models.findModel(resolved)?.model.ref ?? resolved
          next.model = OpenCodeModelRef(id: base.id, providerID: base.providerID, variant: variant)
          return next
        }

      case let .languageChanged(value):
        return updateSettings(&state) { current in
          var next = current
          next.language = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
          return next
        }

      case let .promptChanged(value):
        return updateSettings(&state) { current in
          var next = current
          next.prompt = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
          return next
        }
      }
    }
  }

  private func updateSettings(
    _ state: inout State,
    _ transform: (TranscriptionSettings) -> TranscriptionSettings
  ) -> Effect<Action> {
    let id = state.server.persistenceID
    let current = state.settingsByServer[id] ?? TranscriptionSettings()
    let next = transform(current)
    guard next != current else { return .none }
    state.$settingsByServer.withLock { map in
      if next.isEmpty {
        _ = map.removeValue(forKey: id)
      } else {
        map[id] = next
      }
    }
    return .none
  }
}

/// The model's display name with its chosen variant: the catalogue's name,
/// else the stored ref's ID.
nonisolated func transcriptionModelDisplayName(_ ref: OpenCodeModelRef, models: [TranscriptionModel]) -> String {
  let entry = models.findModel(ref)
  let base = entry?.model.name ?? ref.id
  guard let variant = ref.variant else { return base }
  return "\(base) · \(ModelVariant.label(variant))"
}
