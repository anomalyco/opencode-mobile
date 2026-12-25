import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// A long paste becomes a Pasted Text card: an inline `text/plain` file the
/// model reads whole and every client gets back.
struct PastedTextThresholdTests {
  private func lines(_ count: Int) -> String {
    (1...count).map { "line \($0)" }.joined(separator: "\n")
  }

  @Test func pastesOverTwelveLinesOrAThousandCharactersBecomeCards() {
    #expect(!PastedText.isLong("A short note"))
    #expect(!PastedText.isLong(lines(12)))
    #expect(!PastedText.isLong(lines(12) + "\n"), "A trailing newline adds no line")
    #expect(PastedText.isLong(lines(13)))
    #expect(!PastedText.isLong(String(repeating: "a", count: 1_000)))
    #expect(PastedText.isLong(String(repeating: "a", count: 1_001)))
  }

  @Test func cardSummaryAndPreview() {
    let text = "\n\nFatal error: index out of range\n\tat UploadQueue.swift:42\n" + lines(40)
    #expect(PastedText.lineCount(text) == 44)
    #expect(PastedText.lineCount(lines(3) + "\n") == 3)
    #expect(PastedText.preview(text) == ["Fatal error: index out of range", "at UploadQueue.swift:42"])
    #expect(PastedTextSummary("one\ntwo").summary.hasPrefix("2 lines · "))
    #expect(PastedTextSummary(lines(3)).length == "3 lines")
    #expect(PastedTextSummary(String(repeating: "a", count: 2048)).length == "2 KB")
  }

  /// 5 MB on one line and 25,000 lines: deciding, previewing, and counting
  /// stay quick, and the preview never copies the long line.
  @Test func megabytePastesStayBounded() {
    let oneLine = "Fatal error: minified bundle " + String(repeating: "0123456789abcdef", count: 5 * 1024 * 1024 / 16)
    let manyLines = (0..<25_000).map { "\($0)  UploadQueue.drain(batch:) retrying upload" }.joined(separator: "\n")
    let clock = ContinuousClock()
    for text in [oneLine, manyLines] {
      // Bounded: a prefix of at most 1,000 characters or 4 KB, however long.
      let decided = clock.measure { #expect(PastedText.isLong(text)) }
      let previewed = clock.measure { #expect(PastedText.preview(text).allSatisfy { $0.count <= 200 }) }
      #expect(decided < .milliseconds(50))
      #expect(previewed < .milliseconds(50))
    }
    #expect(PastedText.preview(oneLine) == ["Fatal error: minified bundle " + String(repeating: "0123456789abcdef", count: 11).prefix(171)])
    #expect(PastedText.preview(manyLines) == ["0  UploadQueue.drain(batch:) retrying upload", "1  UploadQueue.drain(batch:) retrying upload"])

    let long = PastedTextSummary(oneLine)
    #expect(long.lineCount == 1)
    #expect(long.byteCount == oneLine.utf8.count)
    #expect(long.longestLineBytes == oneLine.utf8.count)
    #expect(long.opensAsPlainText, "Past 2 MB, and one line too long for a row")
    let many = PastedTextSummary(manyLines)
    #expect(many.lineCount == 25_000)
    #expect(!many.opensAsPlainText, "About 1 MB of short lines opens numbered")
  }

  @Test func plainDocumentSplitsLinesWithoutHighlighting() {
    let document = AgentTextDocument(plainText: "one\ntwo\n\nfour\n")
    #expect(document.lines.map { String($0.characters) } == ["one", "two", "", "four"])
    #expect(AgentTextDocument(plainText: "").lines.count == 1)
  }

  @Test func attachmentIsAPlainTextFileNamedPastedText() {
    let attachment = PastedText.attachment("a\r\nb\rc")
    #expect(attachment.mime == "text/plain")
    #expect(attachment.name == "Pasted Text")
    #expect(attachment.pastedText == "a\nb\nc", "Line endings normalised like desktop's")
    #expect(attachment.data == Data("a\nb\nc".utf8))
    #expect(attachment.pasted == PastedTextSummary("a\nb\nc"))
    #expect(attachment.dataURL.hasPrefix("data:text/plain;base64,"))
    #expect(OpenCodeOutgoingAttachment(data: Data("%PDF".utf8), mime: "application/pdf", name: "Spec.pdf").pastedText == nil)
  }
}

/// A big paste's summary is computed once, when it's pasted: the card in the
/// composer, its rows once sent, and every re-render read it.
@MainActor
struct PastedTextOnceTests {
#if DEBUG
  @Test func theSummaryIsComputedOnceForTheCardAndItsRows() throws {
    let text = (0..<25_000).map { "\($0)  retrying upload" }.joined(separator: "\n")
    let tally = PastedTextSummary.Tally()
    try PastedTextSummary.$tally.withValue(tally) {
      let attachment = PastedText.attachment(text)
      #expect(tally.count == 1, "Computed once, when pasted")

      let summary = try #require(attachment.pasted)
      let card = UIHostingController(rootView: PastedTextCard(text: text, summary: summary, id: "card"))
      for width in [220, 240, 260, 280, 300] as [CGFloat] {
        _ = card.sizeThatFits(in: CGSize(width: width, height: 400))
      }
      let rows = SessionFeature.inlineFiles(messageID: "msg_1", attachments: [attachment])
      #expect(rows.first?.pasted == summary)
      #expect(tally.count == 1, "Rendering and sending compute nothing")
    }
  }
#endif

  @Test func aMessageTakesPasteAttachmentsUntilRequestDockBMakesTheComposerAnAnswer() {
    let state = SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:4096", username: "", password: ""),
      session: OpenCodeSession(id: "ses_1", title: "Paste", projectID: "p", directory: "/project", updatedAt: .now),
      cachedItems: []
    )
    #expect(!state.isAnsweringRequest)
    #expect(state.takesPasteAttachments)
    var answering = state
    answering.beginAnswering()
    #expect(!answering.takesPasteAttachments, "A paste never becomes part of an answer")
  }
}

/// Send → server echo → card: what the app posts is what V2 stores, and what
/// it reads back (history or inbox) renders as the same card.
@MainActor
struct PastedTextRoundTripTests {
  private let log = (1...30).map { "2026-10-09 12:00:\(String(format: "%02d", $0)) worker[\($0)] retrying upload" }.joined(separator: "\n")

  @Test func promptCarriesThePasteAsAnInlineTextFile() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let paste = PastedText.attachment(log)

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "Why does this loop?", [paste], [], "msg_1", .steer)

    let request = try #require(fixture.requests.first)
    #expect(try request.json() == [
      "id": "msg_1",
      "text": "Why does this loop?",
      "files": [["uri": "data:text/plain;base64," + Data(log.utf8).base64EncodedString(), "name": "Pasted Text"]],
      "delivery": "steer",
    ] as NSDictionary)
  }

  @Test func theStoredMessageComesBackAsACard() throws {
    // As V2 stores it: `materializeAttachment` keeps the bytes inline and
    // detects `text/plain`.
    let data = Data(log.utf8).base64EncodedString()
    let items = try OpenCodeClient.decodeTranscript(Data("""
    {"data":[{"id":"msg_1","type":"user","text":"Why does this loop?",
      "files":[{"data":"\(data)","mime":"text/plain","source":{"type":"inline"},"name":"Pasted Text"}]}]}
    """.utf8))
    #expect(items == [
      .userFiles(id: "msg_1-files", files: [
        OpenCodeTranscriptFile(id: "msg_1-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log),
      ]),
      .userText(id: "msg_1", text: "Why does this loop?"),
    ])
    let message = try #require(TranscriptEntry.build(from: items).first.flatMap(TranscriptUserMessage.init(entry:)))
    #expect(message.files.map(\.text) == [log])
    #expect(message.displayText == "Why does this loop?")
  }

  @Test func theComposersRowsMatchTheEcho() {
    let paste = PastedText.attachment(log)
    let image = OpenCodeOutgoingAttachment(data: Data([0x89, 0x50]), mime: "image/png")
    // Indices count images too, as the server's files do, so the card keeps its ID.
    #expect(SessionFeature.inlineFiles(messageID: "msg_1", attachments: [image, paste]) == [
      OpenCodeTranscriptFile(id: "msg_1-file-inline-1", name: "Pasted Text", mime: "text/plain", text: log),
    ])
  }

  @Test func theInboxListsAPendingPasteAsACard() async throws {
    let data = Data(log.utf8).base64EncodedString()
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_1/inbox":
        .json(status: 200, body: """
        {"data":[{"id":"msg_1","type":"user","delivery":"steer","payload":{"text":"",
          "files":[{"data":"\(data)","mime":"text/plain","source":{"type":"inline"},"name":"Pasted Text"}]}}]}
        """)
      default: .status(404)
      }
    }
    defer { fixture.close() }

    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_1")
    #expect(inputs.first?.inlineFiles == [
      OpenCodeTranscriptFile(id: "msg_1-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log),
    ])
    let message = try #require(inputs.first.map { TranscriptUserMessage(queued: OpenCodeQueuedInput(input: $0)) } ?? nil)
    #expect(message.files.map(\.text) == [log])
  }
}

@MainActor
struct PastedTextOutboxTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_1", title: "Paste", projectID: "p", directory: "/project", updatedAt: .now)
  private let log = (1...20).map { "frame \($0)" }.joined(separator: "\n")

  private func store(_ state: SessionFeature.State, sent: LockIsolated<[[OpenCodeOutgoingAttachment]]>) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, attachments, _, _, _ in sent.withValue { $0.append(attachments) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func anIdleSendShowsTheCardAndPostsTheWholeText() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Why?"
    let store = store(state, sent: sent)

    await store.send(.attachmentAdded(PastedText.attachment(log)))
    await store.send(.sendTapped)

    let id = store.state.items.last?.id ?? ""
    #expect(id.hasPrefix("msg_"))
    #expect(store.state.items == [
      .userFiles(id: "\(id)-files", files: [OpenCodeTranscriptFile(id: "\(id)-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log)]),
      .userText(id: id, text: "Why?"),
    ])
    #expect(store.state.pendingAttachments.isEmpty)
    await store.receive(\.promptAdmitted, timeout: .seconds(2))
    #expect(sent.value.map { $0.map(\.pastedText) } == [[log]])
  }

  @Test func aSteeringSendKeepsItsCardWhilePending() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [.userText(id: "msg_earlier", text: "Earlier")])
    state.isExternallyActive = true
    let store = store(state, sent: sent)

    await store.send(.attachmentAdded(PastedText.attachment(log)))
    await store.send(.sendTapped)

    let pending = store.state.queuedInputRows.first.flatMap(TranscriptUserMessage.init(queued:))
    #expect(pending?.files.map(\.text) == [log])
    #expect(pending?.pending == .steer)
  }
}

/// Past 12 lines a user bubble shows 8 and Show More; open, all of it.
@MainActor
struct UserBubbleFoldTests {
  private func height(_ text: String, expanded: Bool = false) -> CGFloat {
    let view = TranscriptUserMessageView(
      message: TranscriptUserMessage(id: "msg_1", text: text, images: [], files: [], pending: nil),
      fold: UserBubbleFold.State(isExpanded: expanded)
    )
    .environment(\.dynamicTypeSize, .large)
    return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height
  }

  private func lines(_ count: Int) -> String {
    (1...count).map { "Line \($0)" }.joined(separator: "\n")
  }

  @Test func foldsPastTwelveLines() {
    let metrics = UserBubbleFold.Metrics(dynamicTypeSize: .large)
    #expect(!UserBubbleFold.folds(height: metrics.height(lines: 12), metrics: metrics))
    #expect(UserBubbleFold.folds(height: metrics.height(lines: 13), metrics: metrics))
    #expect(metrics.folded < metrics.height(lines: 9))
    #expect(metrics.folded > metrics.height(lines: 8))
  }

  @Test func aLongBubbleFoldsAndOpensInPlace() {
    let twelve = height(lines(12))
    let folded = height(lines(30))
    let open = height(lines(30), expanded: true)
    #expect(height(lines(3)) < twelve)
    #expect(folded < twelve, "Folded: 8 lines and Show More, shorter than 12 lines")
    #expect(folded > height(lines(8)))
    #expect(open > twelve * 2, "Open: all 30 lines")
    #expect(height(lines(12), expanded: true) == twelve, "Twelve lines never fold")
  }

  @Test func copyingASentUserMessageCopiesItsFullText() async throws {
    let foldedText = lines(30)
    let entries = TranscriptEntry.build(from: [
      .userText(id: "msg_1", text: "Check the upload retry schedule."),
      .userFiles(id: "msg_2-files", files: [
        OpenCodeTranscriptFile(id: "msg_2-file-0", name: "Pasted Text", mime: "text/plain", text: "stack trace"),
      ]),
      .userText(id: "msg_2", text: foldedText),
    ])
    let messages = entries.compactMap(TranscriptUserMessage.init(entry:))
    #expect(messages.map(\.displayText) == ["Check the upload retry schedule.", foldedText])
    #expect(messages.last?.files.count == 1)

    let copied = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_1", title: "Copy", projectID: "p", directory: "/project", updatedAt: .now)
    let store = TestStore(
      initialState: SessionFeature.State(server: server, session: session, cachedItems: [])
    ) {
      SessionFeature()
    } withDependencies: {
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.haptics = .recording(haptics)
    }

    for message in messages {
      await store.send(.copyTextTapped(message.displayText))
    }
    #expect(copied.value == ["Check the upload retry schedule.", foldedText])
    #expect(haptics.value == ["tap", "tap"], "Each copy plays .tap")
  }
  @Test func shouldChangeTextInAndPasteAndMatchStyleRouteLargePastesToCard() {
    var captured: [String] = []
    var draft = "Prefix: "
    let input = ComposerTextInput(
      text: .init(get: { draft }, set: { draft = $0 }),
      currentText: { draft },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in },
      onLongTextPaste: { captured.append($0) }
    )
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)

    let hugeLine = String(repeating: "x", count: 100_000)
    let allowed = coordinator.textView(view, shouldChangeTextIn: NSRange(location: 8, length: 0), replacementText: hugeLine)
    #expect(!allowed)
    #expect(captured == [hugeLine])
    #expect(view.text == "Prefix: ")

    // When answering a request (onLongTextPaste == nil), shouldChangeTextIn allows inline insertion.
    view.longTextPasteHandler = nil
    #expect(coordinator.textView(view, shouldChangeTextIn: NSRange(location: 8, length: 0), replacementText: hugeLine))
  }

  @Test func composerPreservesTextKit2WithoutChipsAndHandles200KBSingleLineWithoutFreezing() {
    let hugeSingleLine = "/" + String(repeating: "abcdefghij", count: 20_000)
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 340, height: 120))
    let input = ComposerTextInput(
      text: .constant(hugeSingleLine),
      currentText: { hugeSingleLine },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in },
      autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator

    let clock = ContinuousClock()
    let elapsed = clock.measure {
      input.configure(view, coordinator: coordinator)
      let measured = input.measureSize(width: 340, uiView: view)
      #expect(measured.height > 80 && measured.height < 260)
      #expect(view.isScrollEnabled)
      _ = view.sizeThatFits(CGSize(width: 340, height: CGFloat.greatestFiniteMagnitude))
      view.layoutIfNeeded()
    }
    #expect(view.textLayoutManager != nil, "TextKit 2 stays active when no inline chips are present")
    #expect(elapsed < .milliseconds(500))

    let trailingMention = hugeSingleLine + " @kit"
    let detectElapsed = clock.measure {
      #expect(AutocompleteTrigger.detect(in: hugeSingleLine) == nil)
      #expect(AutocompleteTrigger.detect(in: "/review @kit")?.query == "kit")
      #expect(AutocompleteTrigger.detect(in: trailingMention)?.query == "kit")
    }
    #expect(detectElapsed < .milliseconds(50))
    #expect(PastedText.normalizeLineEndings("a\r\nb\rc\n") == "a\nb\nc\n")
    #expect(ImagePasteTextView.isSingleAppendedNewline("hello\r\n", after: "hello\r"))
  }
}

@MainActor
struct PastedTextEditingTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_edit", title: "Edit Paste", projectID: "p", directory: "/project", updatedAt: .now)
  private let original = (1...20).map { "line \($0)" }.joined(separator: "\n")

  private func makeStore(
    _ state: SessionFeature.State,
    persistence: ComposerPersistence? = nil,
    uuid: UUIDGenerator = .incrementing
  ) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = uuid
      if let persistence {
        $0.composerPersistence = persistence
      }
    }
  }

  @Test func editingReplacesInPlaceWithFreshIDNormalizesLineEndingsAndClearsStaleMediaHash() async {
    let first = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000101")!,
      data: Data([0x89, 0x50]),
      mime: "image/png"
    )
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
    var restored = PastedText.attachment(original, id: pasteID)
    restored.mediaHash = "deadbeef"
    restored.byteCount = Int64(restored.data.count)
    let last = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000103")!,
      data: Data("%PDF".utf8),
      mime: "application/pdf",
      name: "Spec.pdf"
    )

    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [first, restored, last]
    let store = makeStore(state)

    // Shortened below the card threshold, it stays a card in the same slot,
    // with a fresh ID so persisted attachment blobs remain immutable.
    let expectedID = UUID(0)
    let expected = PastedText.attachment("short\nedited\ntext", id: expectedID)
    await store.send(.pastedTextUpdated(id: pasteID, text: "short\r\nedited\rtext")) {
      $0.pendingAttachments = [first, expected, last]
    }
    let saved = store.state.pendingAttachments[1]
    #expect(saved.id == expectedID)
    #expect(saved.id != pasteID)
    #expect(saved.mediaHash == nil)
    #expect(saved.byteCount == nil)
    #expect(saved.data == Data("short\nedited\ntext".utf8))
    #expect(saved.pastedText == "short\nedited\ntext")
    #expect(saved.pasted == PastedTextSummary("short\nedited\ntext"))
    #expect(saved.promptURI == saved.dataURL)
  }

  @Test func savingUnchangedTextIncludingHydratedCRLFIsANoOpWithoutRecomputingSummary() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000104")!
    let crlfID = UUID(uuidString: "00000000-0000-0000-0000-000000000114")!
    let crlfText = "alpha\r\nbeta\r\ngamma"
    let hydratedCRLF = OpenCodeOutgoingAttachment(
      id: crlfID,
      data: Data(crlfText.utf8),
      mime: PastedText.mime,
      name: PastedText.name,
      mediaHash: "keep-hash",
      byteCount: Int64(crlfText.utf8.count),
      pastedText: crlfText,
      pasted: PastedTextSummary(crlfText)
    )
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [PastedText.attachment(original, id: pasteID), hydratedCRLF]
    let store = makeStore(state)

#if DEBUG
    let tally = PastedTextSummary.Tally()
    await PastedTextSummary.$tally.withValue(tally) {
      await store.send(.pastedTextUpdated(id: pasteID, text: original))
      await store.send(.pastedTextUpdated(id: pasteID, text: original.replacingOccurrences(of: "\n", with: "\r\n")))
      await store.send(.pastedTextUpdated(id: crlfID, text: crlfText))
      await store.send(.pastedTextUpdated(id: crlfID, text: "alpha\nbeta\ngamma"))
    }
    #expect(tally.count == 0)
#else
    await store.send(.pastedTextUpdated(id: pasteID, text: original))
    await store.send(.pastedTextUpdated(id: crlfID, text: crlfText))
#endif
    #expect(store.state.pendingAttachments[1].mediaHash == "keep-hash")
  }

  @Test func canonicallyEquivalentUnicodeByteChangeIsSaved() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000115")!
    let nfc = "caf\u{00E9}"
    let nfd = "cafe\u{0301}"
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [PastedText.attachment(nfc, id: pasteID)]
    let store = makeStore(state)

    let expected = PastedText.attachment(nfd, id: UUID(0))
#if DEBUG
    let tally = PastedTextSummary.Tally()
    await PastedTextSummary.$tally.withValue(tally) {
      await store.send(.pastedTextUpdated(id: pasteID, text: nfd)) {
        $0.pendingAttachments = [expected]
      }
    }
    #expect(tally.count == 1)
#else
    await store.send(.pastedTextUpdated(id: pasteID, text: nfd)) {
      $0.pendingAttachments = [expected]
    }
#endif
    #expect(store.state.pendingAttachments[0].data == Data(nfd.utf8))
  }

  @Test func clearingAllTextRemovesTheAttachment() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000105")!
    let other = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000106")!,
      data: Data([1, 2, 3]),
      mime: "image/png"
    )
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [PastedText.attachment(original, id: pasteID), other]
    let store = makeStore(state)

    await store.send(.pastedTextUpdated(id: pasteID, text: "")) {
      $0.pendingAttachments = [other]
    }
  }

  @Test func updatingMissingOrNonPastedAttachmentIsANoOp() async {
    let pdfID = UUID(uuidString: "00000000-0000-0000-0000-000000000107")!
    let pdf = OpenCodeOutgoingAttachment(id: pdfID, data: Data("%PDF".utf8), mime: "application/pdf", name: "Spec.pdf")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [pdf]
    let store = makeStore(state)

    await store.send(.pastedTextUpdated(id: UUID(uuidString: "00000000-0000-0000-0000-000000000108")!, text: "ghost"))
    await store.send(.pastedTextUpdated(id: pdfID, text: "not a paste"))
  }

  @Test func editingWhileComposerIsParkedUpdatesAndClearsTheParkedDraft() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000109")!
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    state.beginAnswering()
    let store = makeStore(state)

    let updatedID = UUID(0)
    let updated = PastedText.attachment("updated while parked", id: updatedID)
    await store.send(.pastedTextUpdated(id: pasteID, text: "updated while parked")) {
      $0.parkedComposer?.attachments = [updated]
    }
    await store.send(.pastedTextUpdated(id: updatedID, text: "")) {
      $0.parkedComposer?.attachments = []
    }
  }

  @Test func editingARevertedPasteInvalidatesUndoSnapshotForRedoAndExternalClear() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000116")!
    let snapshot = SessionFeature.State.UndoSnapshot(
      restoredDraft: "Restored prompt",
      priorDraft: "Earlier draft",
      attachmentIDs: [pasteID]
    )

    // Local redo keeps the edited paste and restored draft.
    var redoState = SessionFeature.State(server: server, session: session, cachedItems: [])
    redoState.draft = "Restored prompt"
    redoState.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    redoState.undoSnapshot = snapshot
    let redoStore = makeStore(redoState)
    redoStore.exhaustivity = .off(showSkippedAssertions: false)

    let edited = PastedText.attachment("edited after revert", id: UUID(0))
    await redoStore.send(.pastedTextUpdated(id: pasteID, text: "edited after revert"))
    #expect(redoStore.state.undoSnapshot == nil)
    await redoStore.send(.redone(sessionID: session.id, nil))
    #expect(redoStore.state.draft == "Restored prompt")
    #expect(redoStore.state.pendingAttachments == [edited])

    // External revert clearance while parked also keeps the edited paste.
    var parkedState = SessionFeature.State(server: server, session: session, cachedItems: [])
    parkedState.draft = "Restored prompt"
    parkedState.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    parkedState.undoSnapshot = snapshot
    parkedState.beginAnswering()
    let parkedStore = TestStore(initialState: parkedState) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    parkedStore.exhaustivity = .off(showSkippedAssertions: false)

    await parkedStore.send(.pastedTextUpdated(id: pasteID, text: "edited after revert"))
    #expect(parkedStore.state.parkedComposer?.undoSnapshot == nil)
    await parkedStore.send(.revertChanged(sessionID: session.id, messageID: nil, committed: false))
    #expect(parkedStore.state.parkedComposer?.text == "Restored prompt")
    #expect(parkedStore.state.parkedComposer?.attachments == [edited])
    await parkedStore.skipInFlightEffects()
  }

  @Test func externalRevertClearanceBeforeDoneRejectsSaveAndPreservesBuffer() async {
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000119")!
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Restored prompt"
    state.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    state.undoSnapshot = SessionFeature.State.UndoSnapshot(
      restoredDraft: "Restored prompt",
      priorDraft: "Earlier draft",
      attachmentIDs: [pasteID]
    )
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // User edits in the viewer buffer while another client clears the revert.
    let buffer = PastedTextEditorBuffer()
    let editable = PastedPlainTextView(text: original, isEditable: true, buffer: buffer)
    let view = editable.makeTextView(coordinator: editable.makeCoordinator())
    view.text = "in-progress edit"

    #expect(store.state.canUpdatePastedText(id: pasteID))
    await store.send(.revertChanged(sessionID: session.id, messageID: nil, committed: false))
    #expect(store.state.pendingAttachments.isEmpty)
    #expect(!store.state.canUpdatePastedText(id: pasteID))

    // Done is rejected, keeping the live buffer intact for recovery, and a
    // direct reducer update does not resurrect the removed attachment.
    let accepted = buffer.commit(original: original) { _ in
      store.state.canUpdatePastedText(id: pasteID)
    }
    #expect(!accepted)
    #expect(buffer.currentText(fallback: "") == "in-progress edit")
    await store.send(.pastedTextUpdated(id: pasteID, text: "in-progress edit"))
    #expect(store.state.pendingAttachments.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func poppedSubagentScopedStoreRejectsSaveAndPreservesBuffer() throws {
    let root = OpenCodeSession(id: "root", title: "Root", projectID: "p", directory: "/project", updatedAt: .now)
    let child = OpenCodeSession(id: "child", title: "Child", projectID: "p", directory: "/project", updatedAt: .now, parentID: "root")
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000120")!

    var homeState = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    homeState.sessionDetail = homeState.makeDetail(for: root, cachedItems: [])
    var childState = homeState.makeDetail(for: child, cachedItems: [])
    childState.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    homeState.subagentStack.append(childState)

    let homeStore = Store(initialState: homeState) { HomeFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    let retainedChild = try #require(Array(homeStore.scope(state: \.subagentStack, action: \.subagentStack)).first)

    // Normalized-only change is a no-op and returns true while live.
    #expect(SessionFeature.applyPastedTextEdit(
      id: pasteID,
      text: original.replacingOccurrences(of: "\n", with: "\r\n"),
      to: retainedChild
    ))
    // Real edit on the live scoped store replaces the ID and returns true.
    #expect(SessionFeature.applyPastedTextEdit(id: pasteID, text: "first edit", to: retainedChild))
    let replacedID = try #require(retainedChild.pendingAttachments.first?.id)
    #expect(replacedID != pasteID)

    // External deletion pops the subagent while the viewer retains its scoped store.
    homeStore.send(.serverEvent(.sessionDeleted(sessionID: child.id)))
    #expect(homeStore.subagentStack.isEmpty)
    // TCA keeps cached child state, so the preflight still sees the attachment,
    // but the post-send check detects that the stale action was dropped.
    #expect(retainedChild.state.canUpdatePastedText(id: replacedID))

    let buffer = PastedTextEditorBuffer()
    let editable = PastedPlainTextView(text: "first edit", isEditable: true, buffer: buffer)
    let view = editable.makeTextView(coordinator: editable.makeCoordinator())
    view.text = "unsaved after delete"

    let accepted = buffer.commit(original: "first edit") { updated in
      SessionFeature.applyPastedTextEdit(id: replacedID, text: updated, to: retainedChild)
    }
    #expect(!accepted)
    #expect(buffer.currentText(fallback: "") == "unsaved after delete")
  }

  @Test func editingIsIgnoredWhileWaitingForUploadsAndAfterDeferredSend() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000117")!
    let fileID = UUID(uuidString: "00000000-0000-0000-0000-000000000118")!
    let staged = ComposerStagedFile(
      id: fileID,
      name: "notes.txt",
      mime: "text/plain",
      size: 4,
      url: FileManager.default.temporaryDirectory.appending(component: "notes-\(fileID.uuidString).txt")
    )
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [PastedText.attachment(original, id: pasteID)]
    state.pendingFiles = [ComposerFileAttachment(staged, status: .uploading(sent: 0))]
    state.sendAfterUploads = .steer

    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, attachments, _, _, _ in sent.withValue { $0.append(attachments) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    #expect(store.state.isWaitingForUploads)
    await store.send(.pastedTextUpdated(id: pasteID, text: "too late"))
    #expect(store.state.pendingAttachments.first?.pastedText == original)

    await store.send(.fileUploadFinished(id: fileID, .success("/tmp/notes.txt")))
    await store.receive(\.promptAdmitted, timeout: .seconds(2))
    #expect(sent.value.first?.first?.pastedText == original)
    #expect(store.state.pendingAttachments.isEmpty)

    // A late update after the deferred send never resurrects the attachment.
    await store.send(.pastedTextUpdated(id: pasteID, text: "after send"))
    #expect(store.state.pendingAttachments.isEmpty)
  }

  @Test func editedPastePersistsAtomicallyWithImmutableBlobsIncludingSameSummaryEdits() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appending(component: "pasted-edit-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let failManifest = LockIsolated(false)
    let live = ComposerPersistenceStorage.live(tempDir)
    var storage = live
    storage.writeStateData = { data in
      if failManifest.value { return false }
      return live.writeStateData(data)
    }

    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000110")!
    let firstPersistence = ComposerPersistence.make(storage: storage, debounce: .seconds(60))
    var initial = PastedText.attachment(original, id: pasteID)
    initial.mediaHash = "deadbeef"
    initial.byteCount = Int64(initial.data.count)

    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    let store = makeStore(state, persistence: firstPersistence)
    await store.send(.attachmentAdded(initial)) {
      $0.pendingAttachments = [initial]
    }
    await firstPersistence.flush()

    // Edit line 10 with the same byte length so `PastedTextSummary` (including
    // its two-line preview) is identical to the original record.
    let sameSummaryText = original.replacingOccurrences(of: "line 10", with: "line XX")
    #expect(PastedTextSummary(sameSummaryText) == initial.pasted)
    let sameSummary = PastedText.attachment(sameSummaryText, id: UUID(0))
    await store.send(.pastedTextUpdated(id: pasteID, text: sameSummaryText)) {
      $0.pendingAttachments = [sameSummary]
    }

    // If the manifest write fails, relaunching still sees the intact original
    // blob, summary, and mediaHash (never new bytes paired with old metadata).
    failManifest.setValue(true)
    await firstPersistence.flush()
    let beforeCommit = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    #expect(beforeCommit.loadDraft(server.persistenceID, session.id)?.draft.attachments == [initial])

    // Once the manifest lands, relaunching sees the edited paste and the old
    // blob has been cleaned up.
    failManifest.setValue(false)
    await firstPersistence.flush()
    let reloadedSame = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let restoredSame = try #require(reloadedSame.loadDraft(server.persistenceID, session.id))
    #expect(restoredSame.draft.attachments == [sameSummary])
    #expect(live.readAttachment(pasteID) == nil)
    #expect(live.readAttachment(sameSummary.id) == sameSummary.data)
  }

  @Test func sendingAfterEditingPostsTheEditedText() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    let pasteID = UUID(uuidString: "00000000-0000-0000-0000-000000000111")!
    var restored = PastedText.attachment(original, id: pasteID)
    restored.mediaHash = "stale-hash"
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.pendingAttachments = [restored]

    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, attachments, _, _, _ in sent.withValue { $0.append(attachments) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let edited = "edited prompt\nwith fresh bytes"
    await store.send(.pastedTextUpdated(id: pasteID, text: edited))
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted, timeout: .seconds(2))

    #expect(sent.value.count == 1)
    #expect(sent.value.first?.first?.pastedText == edited)
    #expect(sent.value.first?.first?.mediaHash == nil)
    #expect(sent.value.first?.first?.promptURI == "data:text/plain;base64," + Data(edited.utf8).base64EncodedString())
  }

  @Test func plainTextViewConfigurationDirtyTrackingAndReadOnlyGuards() {
    let buffer = PastedTextEditorBuffer()
    var dirtyEvents: [Bool] = []
    let editable = PastedPlainTextView(
      text: "hello\nworld",
      isEditable: true,
      buffer: buffer,
      onDirtyChange: { dirtyEvents.append($0) }
    )
    let coordinator = editable.makeCoordinator()
    let view = editable.makeTextView(coordinator: coordinator)
    #expect(view.isEditable)
    #expect(view.textLayoutManager != nil)
    #expect(view.smartQuotesType == .no)
    #expect(view.smartDashesType == .no)
    #expect(view.smartInsertDeleteType == .no)
    #expect(view.isFindInteractionEnabled)
    #expect(view.keyboardDismissMode == .interactive)
    #expect(dirtyEvents.isEmpty)

    view.text = "hello\nworld!"
    coordinator.textViewDidChange(view)
    #expect(dirtyEvents == [true])
    #expect(buffer.currentText(fallback: "") == "hello\nworld!")
    #expect(view.textLayoutManager != nil, "Dirty tracking keeps TextKit 2 active")

    view.text = "hello\nworld"
    coordinator.textViewDidChange(view)
    #expect(dirtyEvents == [true, false])

    // Past the exact-compare cap, a same-length change stays marked dirty
    // without scanning the buffer on every keystroke.
    let large = String(repeating: "a", count: PastedPlainTextView.Coordinator.exactCompareUTF16Limit + 1)
    let largeEditable = PastedPlainTextView(text: large, isEditable: true)
    let largeCoordinator = largeEditable.makeCoordinator()
    let largeView = largeEditable.makeTextView(coordinator: largeCoordinator)
    largeCoordinator.textViewDidChange(largeView)
    #expect(largeCoordinator.isDirty)

    let readOnly = PastedPlainTextView(text: "hello")
    let readOnlyView = readOnly.makeTextView(coordinator: readOnly.makeCoordinator())
    #expect(!readOnlyView.isEditable)
    #expect(readOnlyView.isFindInteractionEnabled)

    let normalSummary = PastedTextSummary("hello\nworld")
    #expect(!PastedTextViewer(text: "hello\nworld", summary: normalSummary).isEditable)
    #expect(PastedTextViewer(text: "hello\nworld", summary: normalSummary, onSave: { _ in true }).isEditable)

    let hugeLine = PastedTextSummary(
      lineCount: 1,
      byteCount: PastedTextSummary.plainLineBytes + 1,
      longestLineBytes: PastedTextSummary.plainLineBytes + 1,
      preview: ["a"]
    )
    #expect(!PastedTextViewer(text: "a", summary: hugeLine, onSave: { _ in true }).isEditable)

#if DEBUG
    let tally = PastedTextSummary.Tally()
    PastedTextSummary.$tally.withValue(tally) {
      let host = UIHostingController(rootView: PastedTextViewer(text: "hello\nworld", summary: normalSummary, onSave: { _ in true }))
      _ = host.view
    }
    #expect(tally.count == 0)
#endif
  }

  @Test func mediaViewerControllerBlocksInteractiveDismissAndForwardsEscape() {
    let downward = CGPoint(x: 0, y: 500)
    let origin = CGPoint(x: 100, y: 100)

    let fadeState = MediaViewerState(sourceID: nil)
    var escaped = 0
    fadeState.onEscape = { escaped += 1 }
    let fadeController = MediaViewerController(
      content: AnyView(EmptyView()),
      state: fadeState,
      isMedia: false,
      reducesMotion: true
    )
    fadeController.loadViewIfNeeded()
    #expect(!fadeController.isModalInPresentation)
    #expect(fadeController.shouldBeginDismissPan(velocity: downward, location: origin))

    fadeState.setInteractiveDismissDisabled(true)
    #expect(fadeController.isModalInPresentation)
    #expect(!fadeController.shouldBeginDismissPan(velocity: downward, location: origin))
    #expect(fadeController.accessibilityPerformEscape())
    #expect(escaped == 1)

    fadeState.setInteractiveDismissDisabled(false)
    #expect(!fadeController.isModalInPresentation)
    #expect(fadeController.shouldBeginDismissPan(velocity: downward, location: origin))

    let zoomState = MediaViewerState(sourceID: nil)
    let zoomController = MediaViewerController(
      content: AnyView(EmptyView()),
      state: zoomState,
      isMedia: false,
      reducesMotion: false
    )
    #expect(!zoomController.isModalInPresentation)
    #expect(MediaViewerController.allowsInteractiveDismiss(zoomState))
    zoomState.setInteractiveDismissDisabled(true)
    #expect(zoomController.isModalInPresentation)
    #expect(!MediaViewerController.allowsInteractiveDismiss(zoomState))
  }
}
