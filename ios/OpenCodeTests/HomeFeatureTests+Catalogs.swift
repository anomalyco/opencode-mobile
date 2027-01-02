import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The server's model, agent or command catalog changed (`model.updated`,
/// `provider.updated`, `agent.updated`, `command.updated`): open screens in
/// that folder read theirs again, and screens elsewhere don't.
extension HomeFeatureTests {
  @Test
  func aCatalogChangeReachesOnlyScreensInItsFolder() async {
    let session = testSession(directory: "/work/repo")
    var state = HomeFeature.State(
      server: testServer,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    let reads = LockIsolated(0)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.modelCatalog = { _, _ in
        reads.withValue { $0 += 1 }
        return .init(models: [], defaultModel: nil)
      }
    }

    await store.send(.serverEvent(.catalogChanged(.models, directory: "/work/other")))
    #expect(reads.value == 0)

    await store.send(.serverEvent(.catalogChanged(.models, directory: "/work/repo")))
    await store.receive(\.sessionDetail.presented.catalogChanged) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
    }

    // Unscoped: every screen.
    await store.send(.serverEvent(.catalogChanged(.models, directory: nil)))
    await store.receive(\.sessionDetail.presented.catalogChanged) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
    }
    #expect(reads.value == 2)
  }

  @Test
  func aCommandCatalogChangeReachesScreensInItsFolder() async {
    let session = testSession(directory: "/work/repo")
    var state = HomeFeature.State(
      server: testServer,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    state.sessionDetail?.draft = "/"
    state.sessionDetail?.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    state.sessionDetail?.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: session.directory)
    state.sessionDetail?.autocomplete.commands = [OpenCodeAutocompleteCommand(name: "review")]
    state.sessionDetail?.recomputeAutocompleteRows()
    let requested = LockIsolated<[String?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.commands = { _, directory in
        requested.withValue { $0.append(directory) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.catalogChanged(.commands, directory: "/work/other")))
    #expect(requested.value.isEmpty)
    #expect(store.state.sessionDetail?.autocomplete.commands.count == 1)

    let expectedScope = SlashCommandScope(server: testServer, directory: session.directory)
    await store.send(.serverEvent(.catalogChanged(.commands, directory: "/work/repo")))
    await store.receive(\.sessionDetail.presented.catalogChanged)
    await store.receive(.sessionDetail(.presented(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [])))))
    #expect(requested.value == ["/work/repo"])
    #expect(store.state.sessionDetail?.autocomplete.commands.isEmpty == true)
    #expect(store.state.sessionDetail?.autocomplete.loadedCommandsScope == expectedScope)
    await store.skipInFlightEffects(strict: false)
  }
}
