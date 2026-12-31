import ComposableArchitecture
import Foundation
import Synchronization
import Testing
@testable import OpenCode

@MainActor
extension HomeFeatureTests {
  private func sideQuestionChip(_ suffix: Int = 861) -> ComposerAutocompleteChip {
    ComposerAutocompleteChip(
      id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!,
      item: AutocompleteItem(
        id: "builtin-command:btw", kind: .command, title: "/btw", label: "Ask a side question",
        searchText: "side", payload: .builtin(.sideQuestion)
      )
    )
  }

  /// A private `/btw` recording crossing Home switches keeps every other
  /// session's draft untouched: A -> B restores B's saved draft, and A -> B -> C
  /// before the engine stops never overwrites or clears B.
  @Test
  func homeSwitchPreservesTheOtherDraftsAcrossSideQuestionCarry() async throws {
    let persistence = ComposerPersistence.inMemory()
    let first = testSession(id: "ses_first", title: "First", updatedAt: Date(timeIntervalSince1970: 2_000))
    let second = testSession(id: "ses_second", title: "Second", updatedAt: Date(timeIntervalSince1970: 1_000))
    let third = testSession(id: "ses_third", title: "Third", updatedAt: Date(timeIntervalSince1970: 500))
    persistence.scheduleDraft(testServer.persistenceID, second.id, nil, .init(text: "Draft on second"))
    let chip = sideQuestionChip()
    let home = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: testServer,
        snapshot: .init(projects: [], sessions: [first, second, third], activeSessionIDs: [])
      )
      state.transcriptCache = [first.id: [], second.id: [], third.id: []]
      var detail = state.makeDetail(for: first, cachedItems: [])
      detail.draft = "/btw "
      detail.autocomplete.chips = [chip]
      detail.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: first.directory)
      detail.autocomplete.commands = []
      detail.familySessions = [first]
      detail.dictationRecording = 1
      detail.dictationPhase = .finishing(send: .steer)
      detail.dictationBase = "/btw "
      detail.dictationHold = .init(text: "/btw Why", isLocked: true)
      state.sessionDetail = detail
      return state
    }
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.composerPersistence = persistence
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, id in [first, second, third].first { $0.id == id }! }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session == second)
    #expect(store.state.sessionDetail?.draft == "Draft on second")
    #expect(store.state.sessionDetail?.sessionComposer.text == "Draft on second")
    #expect(store.state.sessionDetail?.pendingAttachments.isEmpty == true)
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == first.id)
    #expect(store.state.sessionDetail?.dictation.foreign?.transcript == "Why")

    await store.send(.sessionTapped(third.id))
    #expect(store.state.sessionDetail?.session == third)
    #expect(store.state.sessionDetail?.draft == "")
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == first.id)
    #expect(persistence.loadDraft(testServer.persistenceID, second.id)?.draft.text == "Draft on second")
    #expect(persistence.sharedDraft(testServer.persistenceID, second.id) == nil)

    await store.send(.sessionDetail(.presented(.dictation(.stopped(errorMessage: nil, recording: 1, audio: nil)))))
    #expect(store.state.sessionDetail?.dictationPhase == .idle)
    #expect(store.state.sessionDetail?.dictation.foreign == nil)
    await store.receive(\.sessionDetail.presented.delegate.keepDraft)
    let firstShared = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      store.state.sharedDrafts[.session(first.id)]
    }
    let secondShared = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      store.state.sharedDrafts[.session(second.id)]
    }
    #expect(firstShared?.text == "/btw Why")
    #expect(secondShared?.text == "Draft on second")
    #expect(store.state.sessionDetail?.draft == "")
    #expect(store.state.sessionDetail?.pendingAttachments.isEmpty == true)
    await store.skipInFlightEffects(strict: false)
  }

  /// A typed `/btw` or `/side` on a new-session draft stays a private side
  /// question even while the catalog is loaded (where it resolves to .keep) or
  /// cold. Releasing an audio-only hold and switching to another session must
  /// never stage that clip on the other session.
  @Test(arguments: [("/btw", true), ("/side", true), ("/btw", false), ("/side", false)])
  func homeSwitchFromNewSessionSideQuestionDraftKeepsItsClipOffTheOtherSession(draft: String, loaded: Bool) async throws {
    let persistence = ComposerPersistence.inMemory()
    let project = OpenCodeProject(id: "proj_1", name: "app", directory: "/tmp/demo")
    let other = testSession(id: "ses_other", title: "Other", updatedAt: Date(timeIntervalSince1970: 1_000))
    let audio = Data([1, 2, 3])
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    var detail = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: testServer,
        snapshot: .init(projects: [project], sessions: [other], activeSessionIDs: [])
      )
      state.transcriptCache[other.id] = []
      var draftState = state.makeDraft(directory: project.directory)
      draftState.draft = "\(draft) "
      if loaded {
        draftState.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: project.directory)
        draftState.autocomplete.commands = []
      }
      draftState.models = [model]
      draftState.currentModel = model.ref
      draftState.pendingModel = model.ref
      draftState.dictationRecording = 1
      draftState.dictationPhase = .finishing(send: .steer)
      draftState.dictationBase = "\(draft) "
      draftState.dictationHold = .init(text: "\(draft) ", isLocked: true)
      state.sessionDetail = draftState
      return state
    }
    var shared = detail.sessionDetail!
    shared.$sendVoiceAsAudio.withLock { $0 = true }
    defer { shared.$sendVoiceAsAudio.withLock { $0 = false } }
    detail.sessionDetail = shared
    let store = TestStore(initialState: detail) { HomeFeature() } withDependencies: {
      $0.composerPersistence = persistence
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, _ in other }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(other.id))
    #expect(store.state.sessionDetail?.session == other)
    #expect(store.state.sessionDetail?.draft == "")
    #expect(store.state.sessionDetail?.pendingAttachments.isEmpty == true)
    #expect(store.state.sessionDetail?.dictation.foreign?.base == "\(draft) ")
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == nil)

    await store.send(.sessionDetail(.presented(.dictation(.stopped(errorMessage: nil, recording: 1, audio: audio)))))
    #expect(store.state.sessionDetail?.draft == "")
    #expect(store.state.sessionDetail?.pendingAttachments.isEmpty == true)
    #expect(store.state.sessionDetail?.sessionComposer.isEmpty == true)
    #expect(store.state.sessionDetail?.dictationPhase == .idle)
    #expect(store.state.sessionDetail?.dictation.foreign == nil)
    await store.receive(\.sessionDetail.presented.delegate.keepDraft)
    let sharedDraft = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      store.state.sharedDrafts[.newSession]
    }
    #expect(sharedDraft?.text == "\(draft) ")
    #expect(sharedDraft?.attachments.map(\.data) == [audio])
    await store.skipInFlightEffects(strict: false)
  }

  /// A locked `/btw` recording carried to another session still owns the
  /// microphone: Stop on the Live Activity ends capture and returns only its
  /// words to the origin draft, never touching the other session.
  @Test
  func liveActivityStopEndsACarriedSideQuestionRecordingIntoItsOriginDraft() async throws {
    let persistence = ComposerPersistence.inMemory()
    let first = testSession(id: "ses_first", title: "First", updatedAt: Date(timeIntervalSince1970: 2_000))
    let second = testSession(id: "ses_second", title: "Second", updatedAt: Date(timeIntervalSince1970: 1_000))
    let chip = sideQuestionChip(862)
    let audio = Data([7, 8, 9])
    var home = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: testServer,
        snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: [])
      )
      state.transcriptCache = [first.id: [], second.id: []]
      var detail = state.makeDetail(for: first, cachedItems: [])
      detail.draft = "/btw "
      detail.autocomplete.chips = [chip]
      detail.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: first.directory)
      detail.autocomplete.commands = []
      detail.familySessions = [first]
      detail.dictationRecording = 1
      detail.dictationPhase = .recording
      detail.dictationBase = "/btw "
      detail.dictationHold = .init(text: "/btw Why", isLocked: true)
      state.sessionDetail = detail
      return state
    }
    var shared = home.sessionDetail!
    shared.$sendVoiceAsAudio.withLock { $0 = true }
    defer { shared.$sendVoiceAsAudio.withLock { $0 = false } }
    home.sessionDetail = shared
    let stopCalled = LockIsolated(false)
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.composerPersistence = persistence
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.uuid = .incrementing
      $0.dictation.stop = { _ in stopCalled.setValue(true) }
      $0.dictation.ends = { _, _ in }
      $0.openCodeClient.getSession = { _, id in id == second.id ? second : first }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session == second)
    #expect(store.state.sessionDetail?.isDictating == true)
    #expect(store.state.sessionDetail?.hasLiveDictation == false)
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == first.id)

    await store.send(.dictationCommand(.stop))
    await store.receive(.sessionDetail(.presented(.dictationStopRequested)))
    #expect(store.state.sessionDetail?.dictationPhase == .finishing(send: nil))
    await store.send(.sessionDetail(.presented(.dictation(.stopped(errorMessage: nil, recording: 1, audio: audio)))))
    #expect(store.state.sessionDetail?.dictationPhase == .idle)
    await store.receive(\.sessionDetail.presented.delegate.keepDraft)
    for _ in 0..<100 where !stopCalled.value { await Task.yield() }
    #expect(stopCalled.value)
    let sharedDraft = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      store.state.sharedDrafts[.session(first.id)]
    }
    #expect(sharedDraft?.text == "/btw Why")
    #expect(sharedDraft?.attachments.isEmpty == true)
    await store.skipInFlightEffects(strict: false)
  }

  /// A waiting form on the middle screen docks its composer but must not
  /// misclassify the carried side-question recording as its answer: A -> B -> C
  /// keeps the recording id, transcript and clip until it settles on A.
  @Test
  func aDockedRequestOnTheMiddleScreenDoesNotDiscardACarriedSideQuestionRecording() async throws {
    let persistence = ComposerPersistence.inMemory()
    let first = testSession(id: "ses_first", title: "First", updatedAt: Date(timeIntervalSince1970: 2_000))
    let second = testSession(id: "ses_second", title: "Second", updatedAt: Date(timeIntervalSince1970: 1_000))
    let third = testSession(id: "ses_third", title: "Third", updatedAt: Date(timeIntervalSince1970: 500))
    let form = try JSONDecoder().decode(
      OpenCodeFormRequest.self,
      from: Data(#"{"id":"form","sessionID":"ses_second","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"first","type":"string","title":"First"}]}"#.utf8)
    )
    let chip = sideQuestionChip(863)
    let audio = Data([11, 12, 13])
    var home = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: testServer,
        snapshot: .init(projects: [], sessions: [first, second, third], activeSessionIDs: [])
      )
      state.transcriptCache = [first.id: [], second.id: [], third.id: []]
      var waiting = SessionFeature.State(server: testServer, session: second, cachedItems: [])
      waiting.formRequests = [form]
      waiting.hasLoadedPendingRequests = true
      state.sessionSnapshots[second.id] = SessionFeature.SwitchSnapshot(waiting)!
      var detail = state.makeDetail(for: first, cachedItems: [])
      detail.draft = "/btw "
      detail.autocomplete.chips = [chip]
      detail.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: first.directory)
      detail.autocomplete.commands = []
      detail.familySessions = [first]
      detail.dictationRecording = 1
      detail.dictationPhase = .finishing(send: .steer)
      detail.dictationBase = "/btw "
      detail.dictationHold = .init(text: "/btw Why", isLocked: true)
      state.sessionDetail = detail
      return state
    }
    var shared = home.sessionDetail!
    shared.$sendVoiceAsAudio.withLock { $0 = true }
    defer { shared.$sendVoiceAsAudio.withLock { $0 = false } }
    home.sessionDetail = shared
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.composerPersistence = persistence
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, id in [first, second, third].first { $0.id == id }! }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session == second)
    #expect(store.state.sessionDetail?.isAnsweringRequest == true)
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == first.id)
    #expect(store.state.sessionDetail?.dictationRecording == 1)
    await store.send(.sessionTapped(third.id))
    #expect(store.state.sessionDetail?.session == third)
    #expect(store.state.sessionDetail?.dictationRecording == 1)
    #expect(store.state.sessionDetail?.dictation.foreign?.sessionID == first.id)
    #expect(store.state.sessionDetail?.dictation.foreign?.transcript == "Why")
    await store.send(.sessionDetail(.presented(.dictation(.stopped(errorMessage: nil, recording: 1, audio: audio)))))
    #expect(store.state.sessionDetail?.pendingAttachments.isEmpty == true)
    await store.receive(\.sessionDetail.presented.delegate.keepDraft)
    let sharedDraft = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      store.state.sharedDrafts[.session(first.id)]
    }
    #expect(sharedDraft?.text == "/btw Why")
    #expect(sharedDraft?.attachments.map(\.data) == [audio])
    await store.skipInFlightEffects(strict: false)
  }

}
