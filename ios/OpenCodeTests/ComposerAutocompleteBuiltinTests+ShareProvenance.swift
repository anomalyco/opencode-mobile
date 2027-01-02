import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

extension ComposerAutocompleteTests {
  private func sharePromptStore(
    path: String,
    uploadingFile: ComposerFileAttachment? = nil,
    calls: LockIsolated<[String]>
  ) -> TestStoreOf<SessionFeature> {
    let scope = SlashCommandScope(server: server, directory: session.directory)
    return makeStore(exhaustive: false, configureState: { state in
      if path == "nil" {
        state.draft = "/rename Plans"
        state.isSharedPrompt = true
        state.sharedSend = .init(messageID: nil, sessionID: nil)
      } else {
        var first = SharedComposerDraft(text: "/rename Plans", isSharedPrompt: true)
        first.send = .init(messageID: "msg_1", sessionID: nil)
        var second = SharedComposerDraft(text: "and check the build", isSharedPrompt: true)
        second.send = .init(messageID: nil, sessionID: nil)
        var joined = SharedComposerDraft()
        joined.append(first)
        joined.append(second)
        state.absorb(joined)
      }
      state.autocomplete.loadedCommandsScope = scope
      state.autocomplete.commands = []
      if let uploadingFile { state.pendingFiles = [uploadingFile] }
    }, configureDependencies: { deps in
      deps.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      deps.openCodeClient.sendPrompt = { _, _, text, _, _, messageID, _ in
        calls.withValue { $0.append("prompt \(text) id=\(messageID ?? "nil")") }
      }
      deps.openCodeClient.sendCommand = { _, _, name, text, _, _ in
        calls.withValue { $0.append("command \(name) \(text)") }
      }
      deps.openCodeClient.renameSession = { _, _, title in
        Issue.record("A shared prompt must not rename the session: \(title)")
      }
      deps.openCodeClient.generate = { _, _, _ in
        Issue.record("A shared prompt must not become a side question")
        return ""
      }
    })
  }

  /// A nil-ID Send Later share and two joined Send Later shares (whose retry
  /// IDs are dropped when they join) starting with `/rename Plans` still send
  /// the original message as an ordinary prompt, never as a slash command.
  @Test(arguments: ["nil", "joined"])
  func sendLaterShareWithNilIDsStartingWithRenameSendsAsPrompt(path: String) async throws {
    let calls = LockIsolated<[String]>([])
    let store = sharePromptStore(path: path, calls: calls)
    await store.send(.sharedSendRequested)
    await store.receive(\.promptAdmitted)
    #expect(calls.value.count == 1)
    #expect(calls.value.first?.hasPrefix("prompt /rename Plans") == true)
    #expect(store.state.sessionSheet?.isRenaming != true)
    #expect(store.state.session?.title == session.title)
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  /// The share origin survives waiting on an upload: the deferred send still
  /// goes as the original prompt, never rerouted into `/rename`.
  @Test(arguments: ["nil", "joined"])
  func sendLaterShareRenamePromptKeepsProvenanceThroughUploadDeferral(path: String) async throws {
    let calls = LockIsolated<[String]>([])
    let staged = ComposerStagedFile(
      id: UUID(901),
      name: "plans.txt",
      mime: "text/plain",
      size: 20,
      url: URL(filePath: "/nonexistent/plans.txt")
    )
    let store = sharePromptStore(
      path: path,
      uploadingFile: ComposerFileAttachment(staged),
      calls: calls
    )
    await store.send(.sharedSendRequested)
    #expect(calls.value.isEmpty)
    #expect(store.state.sendAfterUploads == .steer)
    #expect(store.state.isSharedPrompt)
    await store.send(.fileUploadFinished(id: staged.id, .success("/tmp/u/plans.txt")))
    await store.receive(\.deferredSendReady)
    await store.receive(\.promptAdmitted)
    #expect(calls.value.count == 1)
    #expect(calls.value.first?.hasPrefix("prompt /rename Plans") == true)
    #expect(store.state.sessionSheet?.isRenaming != true)
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  /// A Send Later share appended to a nonempty private `/btw` composer keeps
  /// that draft's side-question destination instead of marking the whole
  /// merged prompt as a shared message.
  @Test
  func sendLaterShareJoiningANonemptySideQuestionDraftKeepsTheSideQuestion() async throws {
    let scope = SlashCommandScope(server: server, directory: session.directory)
    let btwChip = chip(902, .builtin(.sideQuestion))
    let sent = LockIsolated<[String]>([])
    var shared = SharedComposerDraft(text: "https://example.com/context", isSharedPrompt: true)
    shared.send = .init(messageID: nil, sessionID: nil)
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw Why?"
    state.autocomplete.chips = [btwChip]
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.absorb(shared)
    #expect(state.isSharedPrompt == false)
    #expect(state.sharedSend == nil)
    #expect(state.composesSideQuestion() == true)
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        Issue.record("A private side question must not send command \(name)")
      }
    })
    await store.send(.sendTapped)
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "Why?\n\nhttps://example.com/context")
    #expect(store.state.isSharedPrompt == false)
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  private var shareForm: OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_share","sessionID":"\#(session.id)","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","title":"Send in Slack","options":[{"value":"Yes","label":"Yes"}],"custom":true}]}"#.utf8))
  }

  private func share(
    _ text: String,
    delivery: ShareHandoff.Delivery,
    messageID: String? = nil,
    images: [ReceivedShare.Image] = []
  ) -> ReceivedShare {
    ReceivedShare(handoff: .init(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 100),
      serverID: server.persistenceID,
      target: .session(id: session.id, projectID: session.projectID),
      text: text,
      delivery: delivery,
      messageID: messageID
    ), images: images)
  }

  /// A Send Later share that takes an empty parked composer keeps its origin
  /// while auto-send is suppressed by the docked form. Once the form closes,
  /// manual Send sends the original message, never `/rename Plans`.
  @Test
  func sendLaterShareIntoAnEmptyParkedComposerKeepsProvenanceThroughUndockAndManualSend() async throws {
    let calls = LockIsolated<[String]>([])
    let form = shareForm
    let scope = SlashCommandScope(server: server, directory: session.directory)
    let store = makeStore(exhaustive: false, configureState: { state in
      state.formRequests = [form]
      state.formAnswers[form.id] = form.defaultAnswers
      state.beginAnswering()
      state.absorb(SharedComposerDraft(share("/rename Plans", delivery: .send, messageID: "msg_parked"), projectID: nil))
      state.autocomplete.loadedCommandsScope = scope
      state.autocomplete.commands = []
    }, configureDependencies: { deps in
      deps.openCodeClient.cancelForm = { _, _, _, _ in }
      deps.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      deps.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      deps.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        calls.withValue { $0.append("prompt \(text)") }
      }
      deps.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        calls.withValue { $0.append("command \(name)") }
      }
      deps.openCodeClient.renameSession = { _, _, title in
        Issue.record("A parked shared prompt must not rename the session: \(title)")
      }
      deps.openCodeClient.generate = { _, _, _ in
        Issue.record("A shared prompt must not become a side question")
        return ""
      }
    })
    #expect(store.state.parkedComposer?.text == "/rename Plans")
    #expect(store.state.parkedComposer?.isSharedPrompt == true)
    #expect(store.state.sharedSend == nil, "A docked form suppresses auto-send")
    #expect(store.state.draft == "")

    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(!store.state.isAnsweringRequest)
    #expect(store.state.draft == "/rename Plans")
    #expect(store.state.isSharedPrompt, "Undocking keeps the share's origin")
    #expect(store.state.sharedSend == nil, "A suppressed share waits for a manual send")

    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt /rename Plans"])
    #expect(store.state.sessionSheet?.isRenaming != true)
    #expect(store.state.session?.title == session.title)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.isSharedPrompt == false, "Sending clears the shared origin")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func clearingASharedDraftResetsItsOrigin() async {
    let store = makeStore(exhaustive: false, configureState: { state in
      state.draft = "/rename Plans"
      state.isSharedPrompt = true
    })
    await store.send(\.binding.draft, "")
    #expect(store.state.draft.isEmpty)
    #expect(store.state.isSharedPrompt == false)
    await store.skipInFlightEffects(strict: false)
  }

  /// A parked private `/btw` draft keeps its own destination when a Send
  /// Later share joins it while a form is docked; the share's origin does not
  /// turn the merged prompt into a shared message.
  @Test
  func sendLaterShareJoiningAParkedSideQuestionKeepsTheSideQuestion() async throws {
    let form = shareForm
    let scope = SlashCommandScope(server: server, directory: session.directory)
    let btwChip = chip(903, .builtin(.sideQuestion))
    let sent = LockIsolated<[String]>([])
    let store = makeStore(exhaustive: false, configureState: { state in
      state.draft = "/btw Why?"
      state.autocomplete.chips = [btwChip]
      state.autocomplete.loadedCommandsScope = scope
      state.autocomplete.commands = []
      state.formRequests = [form]
      state.formAnswers[form.id] = form.defaultAnswers
      state.beginAnswering()
      state.absorb(SharedComposerDraft(share("https://example.com/context", delivery: .send), projectID: nil))
    }, configureDependencies: { deps in
      deps.openCodeClient.cancelForm = { _, _, _, _ in }
      deps.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      deps.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        sent.withValue { $0.append(text) }
      }
      deps.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        Issue.record("A private side question must not send command \(name)")
      }
    })
    #expect(store.state.parkedComposer?.text == "/btw Why?\n\nhttps://example.com/context")
    #expect(store.state.parkedComposer?.isSharedPrompt == false)
    #expect(store.state.sharedSend == nil)

    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(!store.state.isAnsweringRequest)
    #expect(store.state.isSharedPrompt == false)
    #expect(store.state.composesSideQuestion() == true)

    await store.send(.sendTapped)
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "Why?\n\nhttps://example.com/context")
    #expect(store.state.isSharedPrompt == false)
    #expect(sent.value.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  /// An image-only Send Later share supplies no text, so it must not mark the
  /// parked empty composer as a shared prompt. Undocking and typing a private
  /// `/btw` question must ask a side question, not send a session prompt.
  @Test
  func imageOnlySendLaterShareIntoEmptyParkedComposerStaysOrdinaryThroughUndockAndTypedSideQuestion() async throws {
    let form = shareForm
    let scope = SlashCommandScope(server: server, directory: session.directory)
    let sent = LockIsolated<[String]>([])
    let image = ReceivedShare.Image(id: UUID(910), data: Data([1, 2, 3]), mime: "image/png")
    let store = makeStore(exhaustive: false, configureState: { state in
      state.formRequests = [form]
      state.formAnswers[form.id] = form.defaultAnswers
      state.beginAnswering()
      state.absorb(SharedComposerDraft(
        share("", delivery: .send, messageID: "msg_image_only", images: [image]),
        projectID: nil
      ))
      state.autocomplete.loadedCommandsScope = scope
      state.autocomplete.commands = []
    }, configureDependencies: { deps in
      deps.openCodeClient.cancelForm = { _, _, _, _ in }
      deps.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      deps.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      deps.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        sent.withValue { $0.append("prompt \(text)") }
      }
      deps.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        sent.withValue { $0.append("command \(name)") }
      }
    })
    #expect(store.state.parkedComposer?.text.isEmpty == true)
    #expect(store.state.parkedComposer?.attachments.count == 1)
    #expect(store.state.parkedComposer?.isSharedPrompt == false, "An image-only share supplies no shared prompt text")
    #expect(store.state.sharedSend == nil, "A docked form suppresses auto-send")

    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(!store.state.isAnsweringRequest)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.pendingAttachments.count == 1)
    #expect(store.state.isSharedPrompt == false)

    await store.send(\.binding.draft, "/btw What’s in this image?")
    #expect(store.state.draft == "/btw What’s in this image?")
    #expect(store.state.isSharedPrompt == false)
    #expect(store.state.composesSideQuestion() == true)

    await store.send(.sendTapped)
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "What’s in this image?")
    #expect(question.prompt?.attachments.map(\.id) == [image.id])
    #expect(sent.value.isEmpty, "A typed /btw must not send a session prompt or command")
    #expect(store.state.isSharedPrompt == false)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  /// An empty or whitespace draft can never carry a shared-prompt origin,
  /// whether built directly, restored from storage, or decoded from an older
  /// record that marked an attachment-only draft as shared.
  @Test
  func sharedPromptOriginRequiresNonemptyTrimmedTextAcrossPersistence() async throws {
    #expect(SharedComposerDraft(text: "", isSharedPrompt: true).isSharedPrompt == false)
    #expect(SharedComposerDraft(text: "  \n ", isSharedPrompt: true).isSharedPrompt == false)
    #expect(SharedComposerDraft(text: "hi", isSharedPrompt: true).isSharedPrompt)

    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "ShareProvenanceImageOnly-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let image = OpenCodeOutgoingAttachment(data: Data([1, 2, 3]), mime: "image/png", name: "shot.png")
    let first = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    first.scheduleDraft(
      server.persistenceID,
      session.id,
      nil,
      .init(text: "", attachments: [image], isSharedPrompt: true)
    )
    await first.flush()

    let reloaded = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let restored = try #require(reloaded.loadDraft(server.persistenceID, session.id))
    #expect(restored.draft.text.isEmpty)
    #expect(restored.draft.attachments.count == 1)
    #expect(restored.draft.isSharedPrompt == false)
    #expect(SharedComposerDraft(restored: restored).isSharedPrompt == false)

    let decoder = JSONDecoder()
    let emptyRecord = try decoder.decode(
      PersistedComposerState.DraftRecord.self,
      from: Data(#"{"serverID":"s","text":"  ","attachments":[],"isSharedPrompt":true,"updatedAt":0}"#.utf8)
    )
    #expect(emptyRecord.isSharedPrompt == false)
    let textRecord = try decoder.decode(
      PersistedComposerState.DraftRecord.self,
      from: Data(#"{"serverID":"s","text":"/btw Why?","attachments":[],"isSharedPrompt":true,"updatedAt":0}"#.utf8)
    )
    #expect(textRecord.isSharedPrompt)
  }

}
