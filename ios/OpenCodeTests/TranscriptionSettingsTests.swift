import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Settings › Sessions › Remote Dictation: model list/support loading,
/// persistence per server, and variant selection.
@MainActor
struct TranscriptionSettingsTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let other = OpenCodeServer(url: "http://localhost:10", username: "", password: "")
  private let helium = TranscriptionModel(
    model: OpenCodeModel(
      modelID: "gemini-helium-api",
      providerID: "opencode",
      name: "Gemini Helium",
      catalogID: "gemini-helium",
      variants: ["high", "low"]
    ),
    isDedicated: false
  )
  private let asr = TranscriptionModel(
    model: OpenCodeModel(modelID: "whisper", providerID: "openai", name: "Whisper", variants: ["high", "low"]),
    isDedicated: true
  )

  @Test func loadsModelsAndSupport() async {
    let models = [helium]
    let store = TestStore(initialState: TranscriptionSettingsFeature.State(server: server)) {
      TranscriptionSettingsFeature()
    } withDependencies: {
      $0.openCodeClient.transcriptionSupport = { _ in .supported }
      $0.openCodeClient.transcriptionModels = { _, directory in
        #expect(directory == nil)
        return models
      }
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }

    await store.send(.task) {
      $0.isLoading = true
      $0.loadError = nil
    }
    await store.receive(.loaded(support: .supported, models: .success(models))) {
      $0.isLoading = false
      $0.support = .supported
      $0.models = models
      $0.loadError = nil
    }
    #expect(store.state.models == models)
  }

  @Test func failedLoadRetainsPreviousModels() async {
    let failure = OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
    var initial = TranscriptionSettingsFeature.State(server: server)
    initial.models = [asr]
    initial.support = .supported
    initial.loadError = "Old error"
    let store = TestStore(initialState: initial) {
      TranscriptionSettingsFeature()
    } withDependencies: {
      $0.openCodeClient.transcriptionSupport = { _ in .supported }
      $0.openCodeClient.transcriptionModels = { _, _ throws(OpenCodeClientError) in throw failure }
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }

    await store.send(.task) {
      $0.isLoading = true
      $0.loadError = nil
    }
    await store.receive(.loaded(support: .supported, models: .failure(failure))) {
      $0.isLoading = false
      $0.support = .supported
      $0.loadError = failure.message
    }
    #expect(store.state.models == [asr])
  }

  @Test func failedLoadWithoutAMessageUsesTheFallbackCopy() async {
    let failure = OpenCodeClientError(message: "")
    let store = TestStore(initialState: TranscriptionSettingsFeature.State(server: server)) {
      TranscriptionSettingsFeature()
    } withDependencies: {
      $0.openCodeClient.transcriptionSupport = { _ in .supported }
      $0.openCodeClient.transcriptionModels = { _, _ throws(OpenCodeClientError) in throw failure }
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }

    await store.send(.task) {
      $0.isLoading = true
      $0.loadError = nil
    }
    await store.receive(.loaded(support: .supported, models: .failure(failure))) {
      $0.isLoading = false
      $0.support = .supported
      $0.loadError = "Couldn’t Load Models"
    }
  }

  @Test func unsupportedServerWipesModelsAndLoadError() async {
    let failure = OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500)
    var initial = TranscriptionSettingsFeature.State(server: server)
    initial.models = [asr]
    initial.support = .supported
    initial.loadError = "Old error"
    let store = TestStore(initialState: initial) {
      TranscriptionSettingsFeature()
    } withDependencies: {
      $0.openCodeClient.transcriptionSupport = { _ in .unsupported }
      $0.openCodeClient.transcriptionModels = { _, _ throws(OpenCodeClientError) in throw failure }
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }

    await store.send(.task) {
      $0.isLoading = true
      $0.loadError = nil
    }
    await store.receive(.loaded(support: .unsupported, models: .failure(failure))) {
      $0.isLoading = false
      $0.support = .unsupported
      $0.models = []
      $0.loadError = nil
    }
    #expect(store.state.models.isEmpty)
    #expect(store.state.loadError == nil)
  }

  @Test func settingsPersistPerServerAndPruneEmptyEntries() async {
    let otherSaved = TranscriptionSettings(language: "fr")
    let initial = TranscriptionSettingsFeature.State(server: server)
    initial.$settingsByServer.withLock { $0 = [other.persistenceID: otherSaved] }
    let store = TestStore(initialState: initial) {
      TranscriptionSettingsFeature()
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }
    let id = server.persistenceID
    let savedModel = OpenCodeModelRef(id: "gemini-helium", providerID: "opencode", variant: "low")

    await store.send(.modelPicked(savedModel)) {
      $0.$settingsByServer.withLock {
        $0 = [other.persistenceID: otherSaved, id: TranscriptionSettings(model: savedModel)]
      }
    }
    await store.send(.languageChanged("en")) {
      $0.$settingsByServer.withLock {
        $0 = [other.persistenceID: otherSaved, id: TranscriptionSettings(model: savedModel, language: "en")]
      }
    }
    await store.send(.promptChanged("vocab")) {
      $0.$settingsByServer.withLock {
        $0 = [other.persistenceID: otherSaved, id: TranscriptionSettings(model: savedModel, language: "en", prompt: "vocab")]
      }
    }
    await store.send(.languageChanged("   ")) {
      $0.$settingsByServer.withLock {
        $0 = [other.persistenceID: otherSaved, id: TranscriptionSettings(model: savedModel, prompt: "vocab")]
      }
    }
    await store.send(.promptChanged("  ")) {
      $0.$settingsByServer.withLock {
        $0 = [other.persistenceID: otherSaved, id: TranscriptionSettings(model: savedModel)]
      }
    }
    await store.send(.modelPicked(nil)) {
      $0.$settingsByServer.withLock { $0 = [other.persistenceID: otherSaved] }
    }
    await store.send(.modelPicked(nil))
    #expect(store.state.settingsByServer[other.persistenceID] == otherSaved)
  }

  @Test func variantPickedOnImplicitFallbackSavesExplicitRef() async {
    var initial = TranscriptionSettingsFeature.State(server: server)
    initial.models = [helium]
    initial.support = .supported
    let store = TestStore(initialState: initial) {
      TranscriptionSettingsFeature()
    }
    defer { store.state.$settingsByServer.withLock { $0 = [:] } }
    let id = server.persistenceID

    await store.send(.variantPicked("low")) {
      $0.$settingsByServer.withLock {
        $0 = [id: TranscriptionSettings(model: OpenCodeModelRef(id: "gemini-helium", providerID: "opencode", variant: "low"))]
      }
    }
    await store.send(.variantPicked(nil)) {
      $0.$settingsByServer.withLock {
        $0[id]?.model?.variant = nil
      }
    }
    #expect(store.state.settingsByServer[id]?.model == OpenCodeModelRef(id: "gemini-helium", providerID: "opencode", variant: nil))
  }
}
