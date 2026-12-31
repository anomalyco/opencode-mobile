import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// `/btw`, picked or typed: a side question instead of a message.
extension ComposerAutocompleteTests {
  private func sideQuestionScope() -> SlashCommandScope {
    SlashCommandScope(server: server, directory: session.directory)
  }

  @Test
  func serverCommandsLeadBuiltinsAndAnEmptyCatalogStillShowsBuiltins() {
    var autocomplete = ComposerAutocompleteState()
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.map(\.title) == builtinSlashTitles)
    autocomplete.commands = sampleCommands
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.map(\.title) == [
      "/review", "/compact", "/clear", "/new", "/model", "/btw", "/feedback", "/rename",
    ])
    #expect(autocomplete.rows.first?.id == "server-command:review")
    #expect(autocomplete.rows.first { $0.payload == .builtin(.sideQuestion) }?.label == "Ask a side question")
  }

  @Test
  func slashListsEveryMatchingCommand() {
    var autocomplete = ComposerAutocompleteState()
    autocomplete.commands = (1...10).map { OpenCodeAutocompleteCommand(name: "cmd\($0)", description: "Server command \($0)") }
    let serverCommands = autocomplete.commands.map { "/\($0.name)" }
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.map(\.title) == serverCommands + builtinSlashTitles)
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/cmd")
    autocomplete.recomputeRows()
    #expect(Set(autocomplete.rows.map(\.title)) == Set(serverCommands))
  }

  @Test(arguments: [true, false])
  func sendingBtwAsksASideQuestionInsteadOfSendingAMessage(picked: Bool) async throws {
    let btwChip = chip(701, .builtin(.sideQuestion))
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw  Why did the build fail? "
      $0.autocomplete.chips = picked ? [btwChip] : []
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
    }, configureDependencies: {
      $0.openCodeClient.sendCommand = { _, _, _, _, _, _ in Issue.record("/btw is not a server command") }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("/btw is not a message") }
    })
    let prompt = OpenCodeGeneration(text: SessionFeature.sideQuestionInstructions + "\n\nWhy did the build fail?")

    await store.send(.sendTapped)

    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "Why did the build fail?")
    #expect(question.isAnswering)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.items.count == 1)
    #expect(!store.state.isAwaitingReply)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, prompt)))
  }

  @Test
  func sendingSideAliasAsksASideQuestion() async {
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/side Why?"
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
    }, configureDependencies: {
      $0.openCodeClient.sendCommand = { _, _, _, _, _, _ in Issue.record("/side is not a server command here") }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("/side is not a message") }
    })
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == ["Why?"])
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func btwSendsUploadsLocationAndMentionsTogether() async throws {
    let location = SharedLocation(
      latitude: 37.7749, longitude: -122.4194, accuracy: 10, place: "San Francisco", address: "Market St",
      capturedAt: Date(timeIntervalSince1970: 1_500)
    )
    let image = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let btwChip = chip(711, .builtin(.sideQuestion))
    let skillChip = chip(712, .skill(sampleSkills[0]))
    let fileChip = chip(713, .file(sampleFiles[0]))
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw Does @kit-motion fit @SessionView.swift?"
      $0.autocomplete.chips = [btwChip, skillChip, fileChip]
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
      $0.pendingLocation = location
      $0.pendingAttachments = [image]
      $0.pendingFiles = [ComposerFileAttachment(uploaded: .init(name: "build log.txt", mime: "text/plain", path: "/tmp/build log.txt"))]
    })

    await store.send(.sendTapped)

    let prompt = try #require(store.state.sideQuestions.first?.prompt)
    #expect(prompt.text == SessionFeature.sideQuestionInstructions + "\n\n"
      + location.prompt(with: "Does @kit-motion fit @SessionView.swift?"))
    #expect(prompt.attachments == [image])
    #expect(prompt.mentions.files.map(\.uri) == [
      "file:///tmp/build%20log.txt", "file:///Users/kit/code/opencode-ios/OpenCode/SessionView.swift",
    ])
    let spans = [prompt.mentions.skills.first?.mention, prompt.mentions.files.last?.mention].compactMap { $0 }
    #expect(spans.count == 2)
    for span in spans {
      let range = NSRange(location: span.start, length: span.end - span.start)
      #expect((prompt.text as NSString).substring(with: range) == span.text)
    }
  }

  @Test(arguments: [
    ("> One\n> \n> Two\n\n/btw Why?", "> One\n> \n> Two\n\nWhy?"),
    ("> One\n\nAsk with /btw later", nil),
    ("Look:\n\n> One\n\n/btw Why?", nil),
  ] as [(String, String?)])
  func onlyALeadingQuoteCanStandAheadOfBtw(draft: String, asked: String?) async {
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = draft
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
    }, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in
        for await _ in AsyncStream<Void>.makeStream().stream {}
      }
    })
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == (asked == nil ? [] : ["Why?"]))
    #expect(store.state.sideQuestions.first?.prompt?.text == asked.map { SessionFeature.sideQuestionInstructions + "\n\n" + $0 })
    #expect(store.state.isAwaitingReply == (asked == nil))
    if asked == nil {
      await store.receive(\.promptAdmitted)
      await store.skipInFlightEffects()
    }
  }

  @Test
  func sendingBtwCarriesStagedQuoteCards() async {
    let quote = ComposerQuote(id: "q1", text: "One", comment: "Check this")
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw Why?"
      $0.pendingQuotes = [quote]
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
    })
    await store.send(.sendTapped)
    #expect(store.state.pendingQuotes.isEmpty)
    #expect(store.state.sideQuestions.first?.prompt?.quotes == [quote.quote])
  }

  @Test
  func sendingBtwWithoutAQuestionKeepsTheDraft() async {
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw "
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/btw ")
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.dictationError == "Add a question after /btw")
  }

  @Test
  func aFourthSideQuestionReplacesOneAlreadyRead() async {
    func question(_ number: Int, unread: Bool) -> SideQuestion {
      SideQuestion(
        id: UUID(number), question: "\(number)", askedAt: Date(timeIntervalSince1970: 0), answer: "Yes", isUnread: unread
      )
    }
    let scope = sideQuestionScope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw 4"
      $0.autocomplete.loadedCommandsScope = scope
      $0.autocomplete.commands = []
      $0.sideQuestions = [question(11, unread: true), question(12, unread: false), question(13, unread: true)]
    })
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == ["11", "13", "4"])
  }

  @Test
  func aPickedSideQuestionKeepsItsRecordingInsteadOfBecomingAMessage() async throws {
    let btwChip = chip(721, .builtin(.sideQuestion))
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: "Why?"
    )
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
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "Why?")
    #expect(question.prompt?.attachments == [recording])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
  }

  @Test
  func aFinalizingSideQuestionKeepsItsDestinationWithKeepsDictation() async throws {
    let scope = sideQuestionScope()
    let sent = LockIsolated<[String]>([])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw Why?"), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    })
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "Why?")
    #expect(question.prompt?.attachments.isEmpty == true)
    #expect(sent.value.isEmpty)
    #expect(store.state.sendingDictation == nil)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
  }

  @Test
  func aFinalizingUnresolvedSlashRecordingWaitsUnsentInsteadOfSendingAMessage() async {
    let sent = LockIsolated<[String]>([])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw Why?"), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        Issue.record("An unresolved finalizing slash recording must not assume it is a message")
        return []
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append("prompt \(text)") } }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in
        sent.withValue { $0.append("command \(name): \(text)") }
      }
      $0.openCodeClient.generate = { _, _, _ in
        Issue.record("A cold catalog must not turn the draft into a side question")
        return ""
      }
      $0.openCodeClient.renameSession = { _, _, _ in
        Issue.record("A cold catalog must not run a local command")
      }
    })
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    #expect(sent.value.isEmpty)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.draft == "/btw Why?")
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.dictationHold != nil)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aFinalizingLocalCommandKeepsTheLiveMicAndReturnsUnconsumedAttachments() async {
    let scope = sideQuestionScope()
    let photo = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let renameCalls = LockIsolated<[String]>([])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "Second")
    state.sendingDictation = .init(
      recording: 2,
      draft: .init(text: "/rename Plans", attachments: [photo]),
      delivery: .steer,
      base: "/rename ",
      sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.renameSession = { _, _, title in renameCalls.withValue { $0.append(title) } }
    })
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    #expect(store.state.sessionSheet?.renameDraft == "Plans")
    #expect(store.state.pendingAttachments == [photo])
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.dictationHold?.text == "Second")
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.draft.isEmpty)
    await store.receive(\.familySessionRenamed)
    #expect(renameCalls.value == ["Plans"])
    #expect(store.state.session?.title == "Plans")
    await store.send(.micPressReleased)
    #expect(store.state.dictationPhase == .recording)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aFinalizingKeptSlashDraftReturnsToTheLiveComposerAndKeepsTheMic() async {
    let scope = sideQuestionScope()
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    _ = state.ensureSessionSheet()
    state.sessionSheet?.operation = .forking
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "Second")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/rename Plans"), delivery: .steer, base: "/rename ", sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false)
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    #expect(store.state.draft == "/rename Plans")
    #expect(store.state.dictationHold?.text == "/rename Plans Second")
    #expect(store.state.dictationError == "Wait for the current session action to finish")
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.dictationPhase == .recording)
  }

  @Test
  func anEmptyTranscriptRecordingStillSendsAsAPickedSideQuestion() async throws {
    let btwChip = chip(731, .builtin(.sideQuestion))
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw "
    state.autocomplete.chips = [btwChip]
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        Issue.record("A side question must not send command \(name)")
      }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "voice.wav")
    #expect(question.prompt?.attachments == [recording])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
  }

  @Test
  func aFinalizingUnsentRecordingDoesNotLetTheNextReleaseAutoSendTheMergedDraft() async {
    let renameCalls = LockIsolated<[String]>([])
    let sent = LockIsolated<[String]>([])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "Review the changes")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/rename Plans"), delivery: .steer, base: "/rename ", sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.renameSession = { _, _, title in renameCalls.withValue { $0.append(title) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.commands = { _, _ in [] }
    })
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    #expect(store.state.draft == "/rename Plans")
    #expect(store.state.dictationHold?.text == "/rename Plans Review the changes")
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.sideQuestions.isEmpty)
    await store.send(.autocomplete(.commandsLoaded(scope: sideQuestionScope(), commands: [])))
    await store.send(.micPressReleased)
    #expect(renameCalls.value.isEmpty)
    #expect(sent.value.isEmpty)
    #expect(store.state.sessionSheet?.renameDraft == nil)
    #expect(store.state.draft == "/rename Plans")
    #expect(store.state.dictationHold?.isLocked == true)
  }

  @Test
  func aColdCatalogAudioOnlyBtwKeepsItsRecordingWhenTheCatalogFails() async throws {
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw "
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let attempts = LockIsolated(0)
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.commands = { _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { value in
          value += 1
          return value
        }
        if attempt == 1 { throw OpenCodeClientError(message: "offline") }
        return []
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        Issue.record("A side question must not send command \(name)")
      }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    await store.receive(.autocomplete(.commandsFailed(scope: scope)))
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.dictationError == "Couldn’t check commands")
    #expect(sent.value.isEmpty)

    await store.send(.sendTapped)
    await store.receive(.autocomplete(.commandsLoaded(scope: scope, commands: [])))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "voice.wav")
    #expect(question.prompt?.attachments == [recording])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aFinalizingAudioOnlyBtwKeepsItsRecordingWhileAnotherPressRecords() async {
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw "), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        Issue.record("A finalizing recording must not assume the cold catalog is loaded")
        return []
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
    })
    func expectKeptRecording(_ state: SessionFeature.State) {
      #expect(state.pendingAttachments.count == 1)
      let kept = state.pendingAttachments.first
      #expect(kept?.data == recording.data)
      #expect(kept?.mime == recording.mime)
      #expect(kept?.name == recording.name)
      #expect(kept?.voiceTranscript == recording.voiceTranscript)
    }
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 2, audio: Data([1, 2, 3]))))
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.draft == "/btw ")
    expectKeptRecording(store.state)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.dictationHold?.text == "/btw ")
    #expect(store.state.sideQuestions.isEmpty)
    await store.send(.micPressReleased)
    #expect(sent.value.isEmpty)
    expectKeptRecording(store.state)
    #expect(store.state.draft == "/btw ")
  }

  @Test
  func anUploadingSideQuestionKeepsItsDestinationWhenAServerCommandAppears() async throws {
    let scope = sideQuestionScope()
    let file = ComposerStagedFile(
      id: UUID(741),
      name: "clip.mov",
      mime: "video/quicktime",
      size: 100,
      url: URL(filePath: "/nonexistent/clip.mov")
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw private question"
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.pendingFiles = [ComposerFileAttachment(file)]
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        Issue.record("A private side question must not send command \(name)")
      }
    })
    await store.send(.sendTapped)
    #expect(store.state.sendAfterUploads == .steer)
    await store.send(.autocomplete(.commandsLoaded(scope: scope, commands: [OpenCodeAutocompleteCommand(name: "btw")])))
    await store.send(.fileUploadFinished(id: file.id, .success("/tmp/u/clip.mov")))
    await store.receive(\.deferredSendReady)
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "private question")
    #expect(question.prompt?.mentions.files.map(\.name) == ["clip.mov"])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.sendAfterUploads == nil)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
  }

  // MARK: - Review regressions: fail closed, merged dictation, held audio

  @Test
  func anUploadingSideQuestionFailsClosedWhenTheSessionMovesToAFolderWithServerBtw() async {
    let scope = sideQuestionScope()
    let file = ComposerStagedFile(
      id: UUID(751),
      name: "clip.mov",
      mime: "video/quicktime",
      size: 100,
      url: URL(filePath: "/nonexistent/clip.mov")
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw private question"
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.pendingFiles = [ComposerFileAttachment(file)]
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
    })
    await store.send(.sendTapped)
    #expect(store.state.sendAfterUploads == .steer)
    #expect(store.state.sendAfterUploadsSideQuestion != nil)

    await store.send(.sessionMoved(sessionID: session.id, directory: "/work/moved"))
    let movedScope = SlashCommandScope(server: server, directory: "/work/moved")
    #expect(store.state.session?.directory == "/work/moved")
    await store.send(.autocomplete(.commandsLoaded(
      scope: movedScope, commands: [OpenCodeAutocompleteCommand(name: "btw")]
    )))
    await store.send(.fileUploadFinished(id: file.id, .success("/tmp/u/clip.mov")))
    await store.receive(\.deferredSendReady)

    #expect(sent.value.isEmpty)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.draft == "/btw private question")
    #expect(store.state.pendingFiles.first?.reference?.name == "clip.mov")
    #expect(store.state.sendAfterUploads == nil)
    #expect(store.state.sendAfterUploadsSideQuestion == nil)
    #expect(store.state.dictationError == "This side question changed while its files uploaded. Send it again.")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func anUploadingSideQuestionFailsClosedAfterAPunctuationEditAndCommandUpdate() async {
    let scope = sideQuestionScope()
    let file = ComposerStagedFile(
      id: UUID(752),
      name: "notes.txt",
      mime: "text/plain",
      size: 10,
      url: URL(filePath: "/nonexistent/notes.txt")
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw private question"
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.pendingFiles = [ComposerFileAttachment(file)]
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.sendTapped)
    await store.send(\.binding.draft, "/btw private question!")
    #expect(store.state.draft == "/btw private question!")
    await store.send(.catalogChanged(.commands))
    await store.send(.autocomplete(.commandsLoaded(
      scope: scope, commands: [OpenCodeAutocompleteCommand(name: "btw")]
    )))
    await store.send(.fileUploadFinished(id: file.id, .success("/tmp/u/notes.txt")))
    await store.receive(\.deferredSendReady)

    #expect(sent.value.isEmpty)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.draft == "/btw private question!")
    #expect(store.state.pendingFiles.first?.reference?.name == "notes.txt")
    #expect(store.state.sendAfterUploads == nil)
    #expect(store.state.dictationError == "This side question changed while its files uploaded. Send it again.")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func anAlreadyFinishingSecondPressDoesNotAutoSendAPhotoMergedFromAnEarlierCommand() async {
    let scope = sideQuestionScope()
    let photo = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let renameCalls = LockIsolated<[String]>([])
    let sent = LockIsolated<[String]>([])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = scope
    state.autocomplete.commands = []
    state.dictationRecording = 3
    state.dictationPhase = .finishing(send: .steer)
    state.dictationHold = .init(text: "Review")
    state.sendingDictation = .init(
      recording: 2,
      draft: .init(text: "/rename Plans", attachments: [photo]),
      delivery: .steer,
      base: "/rename ",
      sessionID: session.id
    )
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.renameSession = { _, _, title in renameCalls.withValue { $0.append(title) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    #expect(store.state.sessionSheet?.renameDraft == "Plans")
    #expect(store.state.pendingAttachments == [photo])
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.dictationPhase == .finishing(send: nil))
    await store.receive(\.familySessionRenamed)
    #expect(renameCalls.value == ["Plans"])

    await store.send(.dictationStopped(errorMessage: nil, recording: 3))
    #expect(sent.value.isEmpty)
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.draft == "Review")
    #expect(store.state.pendingAttachments == [photo])
  }

  @Test
  func aDuplicateSendWhileAudioOnlyBtwWaitsKeepsTheRecording() async throws {
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw "
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.loadingCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.pendingAttachments == [recording])

    let pending = store.state.autocomplete.pendingCommandSend
    await store.send(.sendTapped)
    #expect(store.state.autocomplete.pendingCommandSend == pending)
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.draft == "/btw ")
    #expect(store.state.dictationError == nil)

    await store.send(.autocomplete(.commandsLoaded(scope: scope, commands: [])))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "voice.wav")
    #expect(question.prompt?.attachments == [recording])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func scopeInvalidationDuringAudioOnlyBtwWaitKeepsTheRecording() async throws {
    let scope = sideQuestionScope()
    let movedScope = SlashCommandScope(server: server, directory: "/work/moved")
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw "
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.loadingCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.pendingAttachments == [recording])

    await store.send(.sessionMoved(sessionID: session.id, directory: movedScope.directory))
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.draft == "/btw ")
    #expect(store.state.sideQuestions.isEmpty)
    #expect(sent.value.isEmpty)

    await store.send(.sendTapped)
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    await store.receive(.autocomplete(.commandsLoaded(scope: movedScope, commands: [])))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.question == "voice.wav")
    #expect(question.prompt?.attachments == [recording])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aRequestTakingTheComposerDuringAnAudioOnlyBtwWaitKeepsTheRecording() async {
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: ""
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw "
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.loadingCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let form = try! JSONDecoder().decode(
      OpenCodeFormRequest.self,
      from: Data(#"{"id":"frm_multi","sessionID":"ses_autocomplete","title":"Setup","fields":[{"key":"a","type":"string","title":"A"},{"key":"b","type":"string","title":"B"}]}"#.utf8)
    )
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.cancelForm = { _, _, _, _ in }
      $0.openCodeClient.replyForm = { _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.pendingAttachments == [recording])

    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [form]))))
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.parkedComposer?.attachments == [recording])
    #expect(sent.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func twoOverlappingAudioOnlyBtwRecordingsBothSurviveTheSend() async throws {
    let scope = sideQuestionScope()
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.loadingCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw "), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 2, audio: Data([1, 2, 3]))))
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3])])
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.sideQuestions.isEmpty)

    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 3, audio: Data([4, 5, 6]))))
    await store.receive(\.deferredSendReady)
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3]), Data([4, 5, 6])])

    await store.send(.autocomplete(.commandsLoaded(scope: scope, commands: [])))
    let question = try #require(store.state.sideQuestions.first)
    #expect(question.prompt?.attachments.map(\.data) == [Data([1, 2, 3]), Data([4, 5, 6])])
    #expect(sent.value.isEmpty)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.pendingAttachments.isEmpty)
    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aDisarmedSecondAudioOnlyBtwStagesItsRecordingWithoutSending() async {
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    state.dictationRecording = 3
    state.dictationPhase = .finishing(send: .steer)
    state.dictationHold = .init(text: "")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw "), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        Issue.record("A finalizing recording must not assume the cold catalog is loaded")
        return []
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 2, audio: Data([1, 2, 3]))))
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3])])
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.dictationPhase == .finishing(send: nil))
    #expect(store.state.dictation.finishingDisarmed)
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(sent.value.isEmpty)

    await store.send(.dictation(.stopped(errorMessage: nil, recording: 3, audio: Data([4, 5, 6]))))
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3]), Data([4, 5, 6])])
    #expect(store.state.dictationHold == nil)
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(sent.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aHeldBtwRecordingMergedAndLaterStoppedNeverAutoSends() async {
    let model = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.commands = []
    state.models = [model]
    state.currentModel = model.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    state.dictationRecording = 3
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "")
    state.sendingDictation = .init(
      recording: 2, draft: .init(text: "/btw "), delivery: .steer, base: "/btw ", sessionID: session.id
    )
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in sent.withValue { $0.append("command \(name)") } }
    })
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 2, audio: Data([1, 2, 3]))))
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3])])
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.dictationPhase == .recording)

    await store.send(.micPressReleased)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(sent.value.isEmpty)

    await store.send(.dictationInsertTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.send(.dictation(.stopped(errorMessage: nil, recording: 3, audio: Data([4, 5, 6]))))
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.draft == "/btw ")
    #expect(store.state.pendingAttachments.map(\.data) == [Data([1, 2, 3])])
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(sent.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aTextOnlyModelSwitchWhileColdBtwWaitsKeepsTheWholeSideQuestionIntact() async throws {
    let scope = sideQuestionScope()
    let skillChip = chip(811, .skill(sampleSkills[0]))
    let audioModel = OpenCodeModel(modelID: "voice", providerID: "example", name: "Voice", inputs: ["audio"])
    let textModel = OpenCodeModel(modelID: "text", providerID: "example", name: "Text", inputs: [])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: "fit?"
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    state.draft = "/btw Why does @kit-motion fit?"
    state.autocomplete.chips = [skillChip]
    state.autocomplete.loadedCommandsScope = nil
    state.autocomplete.loadingCommandsScope = scope
    state.autocomplete.commands = []
    state.models = [audioModel, textModel]
    state.currentModel = audioModel.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.generate = { _, _, _ in
        Issue.record("A text-only model must not send the side question without its recording")
        return ""
      }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.draft == "/btw Why does @kit-motion fit?")
    #expect(store.state.autocomplete.chips == [skillChip])

    await store.send(.modelPicked(textModel))
    #expect(store.state.currentModel == textModel.ref)
    #expect(store.state.autocomplete.pendingCommandSend != nil)

    await store.send(.autocomplete(.commandsLoaded(scope: scope, commands: [])))
    #expect(sent.value.isEmpty)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.draft == "/btw Why does @kit-motion fit?")
    #expect(store.state.autocomplete.chips == [skillChip])
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.sendAfterUploads == nil)
    #expect(store.state.dictationError == "Switch to an audio model to send a voice side question")

    await store.send(.modelPicked(audioModel))
    await store.send(.sendTapped)
    let question = try #require(store.state.sideQuestions.first)
    #expect(store.state.sideQuestions.count == 1)
    #expect(question.question == "Why does @kit-motion fit?")
    #expect(question.prompt?.attachments == [recording])
    #expect(store.state.draft == "")
    #expect(store.state.pendingAttachments == [])

    await store.receive(.delegate(.answerSideQuestion(sessionID: session.id, id: question.id, question.prompt!)))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aTextOnlyModelBtwWithFreshVoiceStagesItAndStaysUnsent() async {
    let scope = sideQuestionScope()
    let btwChip = chip(821, .builtin(.sideQuestion))
    let textModel = OpenCodeModel(modelID: "text", providerID: "example", name: "Text", inputs: [])
    let recording = OpenCodeOutgoingAttachment(
      data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: "Why?"
    )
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
    state.models = [textModel]
    state.currentModel = textModel.ref
    state.$sendVoiceAsAudio.withLock { $0 = true }
    defer { state.$sendVoiceAsAudio.withLock { $0 = false } }
    let sent = LockIsolated<[String]>([])
    let store = makeStore(state: state, exhaustive: false, configureDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.generate = { _, _, _ in
        Issue.record("A text-only model must not send the side question without its recording")
        return ""
      }
    })
    await store.send(.deferredSendReady(.steer, voice: recording))
    #expect(sent.value.isEmpty)
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.draft == "/btw Why?")
    #expect(store.state.autocomplete.chips == [btwChip])
    #expect(store.state.pendingAttachments == [recording])
    #expect(store.state.dictationError == "Switch to an audio model to send a voice side question")
    await store.skipInFlightEffects(strict: false)
  }
}
