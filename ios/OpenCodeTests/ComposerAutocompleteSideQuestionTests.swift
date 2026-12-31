import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// `/btw`, picked or typed: a side question instead of a message.
extension ComposerAutocompleteTests {
  @Test
  func btwIsFirstInTheSlashListOnceTheServersCommandsLoad() {
    var autocomplete = ComposerAutocompleteState()
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.isEmpty)
    autocomplete.commands = sampleCommands + [OpenCodeAutocompleteCommand(name: "btw", description: "Server command")]
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.map(\.title) == ["/btw", "/review", "/compact", "/clear"])
    #expect(autocomplete.rows.first?.label == "Ask a side question")
  }

  @Test
  func slashListsEveryMatchingCommand() {
    var autocomplete = ComposerAutocompleteState()
    autocomplete.commands = (1...10).map { OpenCodeAutocompleteCommand(name: "cmd\($0)", description: "Server command \($0)") }
    let serverCommands = autocomplete.commands.map { "/\($0.name)" }
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    autocomplete.recomputeRows()
    #expect(autocomplete.rows.map(\.title) == ["/btw"] + serverCommands)
    autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/cmd")
    autocomplete.recomputeRows()
    #expect(Set(autocomplete.rows.map(\.title)) == Set(serverCommands))
  }

  @Test(arguments: [true, false])
  func sendingBtwAsksASideQuestionInsteadOfSendingAMessage(picked: Bool) async throws {
    let btwChip = chip(701, .command(.sideQuestion))
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw  Why did the build fail? "
      $0.autocomplete.chips = picked ? [btwChip] : []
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
  func btwSendsUploadsLocationAndMentionsTogether() async throws {
    let location = SharedLocation(
      latitude: 37.7749, longitude: -122.4194, accuracy: 10, place: "San Francisco", address: "Market St",
      capturedAt: Date(timeIntervalSince1970: 1_500)
    )
    let image = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let btwChip = chip(711, .command(.sideQuestion))
    let skillChip = chip(712, .skill(sampleSkills[0]))
    let fileChip = chip(713, .file(sampleFiles[0]))
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw Does @kit-motion fit @SessionView.swift?"
      $0.autocomplete.chips = [btwChip, skillChip, fileChip]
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
    let store = makeStore(exhaustive: false, configureState: { $0.draft = draft }, configureDependencies: {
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
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw Why?"
      $0.pendingQuotes = [quote]
    })
    await store.send(.sendTapped)
    #expect(store.state.pendingQuotes.isEmpty)
    #expect(store.state.sideQuestions.first?.prompt?.quotes == [quote.quote])
  }

  @Test
  func sendingBtwWithoutAQuestionKeepsTheDraft() async {
    let store = makeStore(configureState: { $0.draft = "/btw " })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/btw ")
    #expect(store.state.sideQuestions.isEmpty)
  }

  @Test
  func aFourthSideQuestionReplacesOneAlreadyRead() async {
    func question(_ number: Int, unread: Bool) -> SideQuestion {
      SideQuestion(
        id: UUID(number), question: "\(number)", askedAt: Date(timeIntervalSince1970: 0), answer: "Yes", isUnread: unread
      )
    }
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/btw 4"
      $0.sideQuestions = [question(11, unread: true), question(12, unread: false), question(13, unread: true)]
    })
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == ["11", "13", "4"])
  }
}
