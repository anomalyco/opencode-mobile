import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func restPageDuringStreamPreservesUnsettledAssistantRowsWithoutDuplicatingEchoes() {
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "First prompt")
    let liveText = OpenCodeTranscriptItem.assistantMarkdown(
      id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Still typing")
    )
    let liveTool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: .test(name: "shell"))
    let existing = [user, liveText, liveTool]

    // A queued second prompt can trigger a page read before these ephemeral
    // parts have durable REST values. Neither the answer nor its tool vanishes.
    #expect(SessionFeature.mergeTranscript(
      fetched: [user], into: existing, projectedMessageIDs: ["msg_reply"]
    ) == existing)

    // Once REST echoes text, it replaces the SSE part exactly once, while an
    // unpersisted tool stays projected until the message settles.
    let echoed = OpenCodeTranscriptItem.assistantMarkdown(
      id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Server text")
    )
    #expect(SessionFeature.mergeTranscript(
      fetched: [user, echoed], into: existing, projectedMessageIDs: ["msg_reply"]
    ) == [user, echoed, liveTool])

    // With no active projection, the authoritative page can remove rows.
    #expect(SessionFeature.mergeTranscript(fetched: [user], into: existing) == [user])
  }

  @Test
  func mergeRetiresEchoedOptimisticRowsAndKeepsInfoRows() {
    let existing: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "one"),
      .info(id: "info-a", text: "Run failed: aborted"),
      .userText(id: "msg_2", text: "two"),
    ]
    let window: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "one"),
      .userText(id: "msg_2", text: "two"),
    ]

    #expect(
      SessionFeature.mergeTranscript(fetched: window, into: existing, optimisticPromptIDs: ["msg_2"]) == [
        .userText(id: "m1", text: "one"),
        .userText(id: "msg_2", text: "two"),
        .info(id: "info-a", text: "Run failed: aborted"),
      ]
    )
    // Until the server echoes it, the optimistic bubble survives refreshes.
    #expect(
      SessionFeature.mergeTranscript(
        fetched: [.userText(id: "m1", text: "one")],
        into: existing,
        optimisticPromptIDs: ["msg_2"]
      ) == existing
    )
  }

  @Test
  func mergeAppendsAWindowThatJumpedPastWhatWeHold() {
    let existing: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "one")]
    let window: [OpenCodeTranscriptItem] = [
      .userText(id: "m9", text: "nine"),
      .userText(id: "m10", text: "ten"),
    ]

    #expect(SessionFeature.mergeTranscript(fetched: window, into: existing) == existing + window)
  }

  @Test
  func quotingSelectionAddsQuoteCardsAndOpensComment() async {
    let hapticsLog = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
    }
    let first = ComposerQuote(id: UUID(0).uuidString, text: "First line\nSecond line")

    await store.send(.quoteTextTapped("\nFirst line\nSecond line\n\n")) {
      $0.pendingQuotes = [first]
      $0.quoteCommentRequest = first.id
    }
    #expect(hapticsLog.value == ["tap"])

    await store.send(.quoteCommented(id: first.id, comment: "  Keep this tight  ")) {
      $0.pendingQuotes = [ComposerQuote(id: first.id, text: first.text, comment: "Keep this tight")]
    }
    await store.send(.quoteCommented(id: first.id, comment: "   ")) {
      $0.pendingQuotes = [first]
    }

    await store.send(\.binding.draft, "I agree with this part.") {
      $0.draft = "I agree with this part."
    }

    let fenced = MarkdownQuote.fencedCode("let x = 1\nreturn x", language: "swift")
    let second = ComposerQuote(id: UUID(1).uuidString, text: fenced)
    await store.send(.quoteTextTapped(fenced)) {
      $0.pendingQuotes = [first, second]
      $0.quoteCommentRequest = second.id
    }
    #expect(store.state.draft == "I agree with this part.")
    #expect(hapticsLog.value == ["tap", "tap"])

    // Whitespace-only selections are a no-op and stay quiet.
    await store.send(.quoteTextTapped("   \n  "))
    #expect(hapticsLog.value == ["tap", "tap"])

    await store.send(.quoteRemoved(first.id)) {
      $0.pendingQuotes = [second]
    }
    #expect(hapticsLog.value == ["tap", "tap", "lightTap"])
  }

  @Test
  func quotingWhileRequestBarIsShowingOrAttachmentIsStagedUpdatesDraftCleanly() async throws {
    let hapticsLog = LockIsolated<[String]>([])
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
    {"id":"frm_1","sessionID":"ses_1","title":"Question","fields":[
      {"key":"answer","type":"string","title":"Answer","required":true}
    ]}
    """#.utf8))
    let attachment = OpenCodeOutgoingAttachment(data: Data([0x89, 0x50]), mime: "image/png")
    var initial = makeState()
    initial.pendingAttachments = [attachment]

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
    }
    let staged = ComposerQuote(id: UUID(0).uuidString, text: "Staged note")

    // 1. Quoting while an attachment is staged preserves the attachment and adds a quote card.
    await store.send(.quoteTextTapped("Staged note")) {
      $0.pendingQuotes = [staged]
      $0.quoteCommentRequest = staged.id
    }
    #expect(store.state.pendingAttachments == [attachment])
    #expect(hapticsLog.value == ["tap"])

    // 2. Docking a request parks the message draft/attachment/quote; quoting while the request
    // bar is showing writes into the request answer bar and syncs `formAnswers`.
    await store.send(.pendingRequestsResponse(sessionID: "ses_1", .success(.init(permissions: [], forms: [form])))) {
      $0.requestArrivalsAreLive = true
      $0.formRequests = [form]
      $0.formAnswers[form.id] = [:]
      $0.parkedComposer = .init(attachments: [attachment], quotes: [staged])
      $0.pendingAttachments = []
      $0.pendingQuotes = []
      $0.answerShownTarget = "frm_1/answer"
    }
    await store.send(.quoteTextTapped("Use the safe flag")) {
      $0.draft = "> Use the safe flag\n\n"
      $0.requestDock.answerBarBaseline = "> Use the safe flag\n\n"
      $0.formAnswers[form.id] = ["answer": .string("> Use the safe flag\n\n")]
      $0.composerFocusRequest = 1
    }
    #expect(store.state.parkedComposer?.quotes == [staged])
    #expect(store.state.parkedComposer?.attachments == [attachment])
    #expect(hapticsLog.value == ["tap", "attention", "tap"])
  }

  @Test
  func quoteWireFormatAndPersistenceRoundTrip() throws {
    let quotes = [
      OpenCodeQuote(text: "Line one\nLine two", comment: "  Keep this  "),
      OpenCodeQuote(text: "Bare quote", comment: "   "),
    ]
    let encoded = try JSONEncoder().encode(OpenCodeClient.promptBody(
      messageID: "msg_q", text: "Main", attachments: [], files: [], delivery: .steer, quotes: quotes
    ))
    let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let text = try #require(json["text"] as? String)
    #expect(text == [
      "Main",
      "The user quoted the following from earlier in the conversation:\n> Line one\n> Line two\n\nThe user made the following comment regarding this quote: Keep this",
      "The user quoted the following from earlier in the conversation:\n> Bare quote",
    ].joined(separator: "\n"))
    let metadataJSON = try #require(json["metadata"] as? [String: Any])
    #expect(metadataJSON["displayText"] as? String == "Main")
    let comments = try #require(metadataJSON["comments"] as? [[String: Any]])
    #expect(comments.count == 2)
    #expect(comments[0]["type"] as? String == "quote")
    #expect(comments[0]["text"] as? String == "Line one\nLine two")
    #expect(comments[0]["comment"] as? String == "Keep this")
    #expect(comments[1]["type"] as? String == "quote")
    #expect(comments[1]["text"] as? String == "Bare quote")
    #expect(comments[1]["comment"] == nil)

    let metadataData = try JSONSerialization.data(withJSONObject: metadataJSON)
    let metadata = try JSONDecoder().decode([String: OpenCodeJSONValue].self, from: metadataData)
    #expect(OpenCodePromptPresentation.quotes(in: metadata) == [
      OpenCodeQuote(text: "Line one\nLine two", comment: "Keep this"),
      OpenCodeQuote(text: "Bare quote", comment: nil),
    ])
    #expect(OpenCodePromptPresentation.displayText(text, files: [], metadata: metadata) == "Main")

    // Older cached userText items without quotes still decode.
    let legacyItem = try JSONDecoder().decode(
      OpenCodeTranscriptItem.self,
      from: Data(#"{"userText":{"id":"msg_old","text":"Hi"}}"#.utf8)
    )
    #expect(legacyItem == .userText(id: "msg_old", text: "Hi"))

    // DraftRecord and PendingPromptRecord keep quotes across encode/decode.
    let staged = [ComposerQuote(id: "q1", text: "Line one", comment: "Keep this")]
    let draftRecord = PersistedComposerState.DraftRecord(
      serverID: "srv", sessionID: "ses_1", text: "", attachments: [], quotes: staged, updatedAt: Date(timeIntervalSince1970: 1)
    )
    #expect(draftRecord.hasPersistedContent)
    let decodedDraft = try JSONDecoder().decode(PersistedComposerState.DraftRecord.self, from: JSONEncoder().encode(draftRecord))
    #expect(decodedDraft.quotes == staged)

    let promptRecord = PersistedComposerState.PendingPromptRecord(
      messageID: "msg_q", text: "", attachments: [], files: [], wasRunning: false,
      delivery: .steer, requestEpoch: 1, model: nil, page: nil, quotes: staged
    )
    let decodedPrompt = try JSONDecoder().decode(PersistedComposerState.PendingPromptRecord.self, from: JSONEncoder().encode(promptRecord))
    #expect(decodedPrompt.quotes == staged)
  }

  @Test
  func sendingQuoteOnlyPromptDeliversQuotesAndAppendsUserRow() async {
    let sentQuotes = LockIsolated<[OpenCodeQuote]>([])
    let quote = ComposerQuote(id: "q1", text: "Quoted line", comment: "Tighten")
    var initial = makeState()
    initial.pendingQuotes = [quote]
    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        sentQuotes.setValue(PromptQuotes.current)
      }
      $0.openCodeClient.waitForIdle = { _, _ in
        for await _ in AsyncStream<Void>.makeStream().stream {}
      }
    }
    store.exhaustivity = .off

    await store.send(.sendTapped)
    #expect(store.state.pendingQuotes.isEmpty)
    #expect(store.state.items.last == .userText(id: store.state.lastSentItemID ?? "", text: "", quotes: [quote.quote]))
    await store.receive(\.promptAdmitted)
    #expect(sentQuotes.value == [quote.quote])
    await store.skipInFlightEffects()
  }

  func expectOptimisticSend(
    _ state: inout SessionFeature.State,
    text: String = "hello"
  ) {
    let messageID = "msg_00000000000100000000000000"
    let signal = state.workingRunSignal
    state.hasUnrecordedSend = true
    // A send supersedes any run-state work.
    state.runWorkGeneration += 1
    state.optimisticPromptIDs = [messageID]
    state.nextPromptRequestEpoch = 1
    state.promptStates[messageID] = .init(requestEpoch: 1)
    state.draft = ""
    state.isAwaitingReply = true
    state.items = [.userText(id: messageID, text: text)]
    state.lastSentItemID = messageID
    state.sendGeneration = 1
    // The Working line sees the run start.
    state.updateWorkingRun(from: signal)
  }

  /// Resume and watchdog reconciliation re-read the open session's subagent
  /// family and running shells so stale running pills clear after a server
  /// restart or missed exit event, and leaving the session cancels them.
  @Test(arguments: [SessionFeature.RefreshReason.resume, .watchdog])
  func resumeAndWatchdogReconcileStaleSubagentsAndShellsAndCancelOnLeave(
    reason: SessionFeature.RefreshReason
  ) async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let child = testSession(id: "ses_child", title: "Subagent", directory: "/work/root", updatedAt: now, parentID: root.id)
    let staleShell = OpenCodeShell(
      id: "sh_stale",
      command: "bun run dev",
      sessionID: root.id,
      isUserCommand: true,
      isListed: false
    )
    let initialItems: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Run task")]

    var initial = makeState(session: root, cachedItems: initialItems)
    initial.hasRenderedFirstContentFrame = true
    initial.initialTranscriptIsFresh = true
    initial.isVisible = true
    initial.pendingWorkPollSeconds = 12
    initial.familySessions = [root, child]
    initial.activeFamilySessionIDs = [child.id]
    initial.shells = [staleShell]

    let familyRequests = LockIsolated<[String]>([])
    let shellDirectories = LockIsolated<[String]>([])
    let familyGate = AsyncStream<Void>.makeStream()
    let shellsGate = AsyncStream<Void>.makeStream()
    let jobsGate = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ in initialItems }
      $0.openCodeClient.sessionFamily = { _, observedRoot in
        familyRequests.withValue { $0.append(observedRoot.id) }
        for await _ in familyGate.stream { break }
        return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, directory in
        shellDirectories.withValue { $0.append(directory) }
        for await _ in shellsGate.stream { break }
        return []
      }
      $0.openCodeClient.runningJobs = { _, _ in
        for await _ in jobsGate.stream { break }
        return []
      }
    }

    #expect(store.state.activeSubagents.map(\.id) == [child.id])
    #expect(store.state.backgroundShells.map(\.id) == [staleShell.id])
    #expect(store.state.hasBackgroundWork)

    await store.send(.refreshRequested(reason)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: reason)
      if reason == .resume {
        $0.resync = .init(refreshID: 1)
      }
      $0.restoredShellIDs = [staleShell.id]
    }
    await store.receive(.refreshResponse(
      sessionID: root.id,
      requestID: 1,
      .success(.init(observed: root, items: initialItems, scope: .page, context: .inconclusive, observedIsRead: true))
    )) {
      $0.refresh = nil
      if reason == .resume {
        $0.resync = nil
      }
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: root.id, items: initialItems))
    if reason == .resume {
      jobsGate.continuation.yield()
      await store.receive(.jobsResponse(sessionID: root.id, .success([])))
    }
    familyGate.continuation.yield()
    await store.receive(.familyResponse(.success(.init(sessions: [root, child], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.activeFamilySessionIDs = []
    }
    shellsGate.continuation.yield()
    await store.receive(.shellsResponse(sessionID: root.id, .success([]))) {
      $0.shells = []
      $0.restoredShellIDs = []
    }

    #expect(store.state.activeSubagents.isEmpty)
    #expect(store.state.backgroundShells.isEmpty)
    #expect(!store.state.hasBackgroundWork)
    #expect(familyRequests.value == [root.id])
    #expect(shellDirectories.value == [root.directory])

    // Cancellation: leaving the session while a resume reconciliation is in
    // flight cancels family, shells, and transcript reads.
    let familyStarted = AsyncStream.makeStream(of: Void.self)
    let shellsStarted = AsyncStream.makeStream(of: Void.self)
    let transcriptStarted = AsyncStream.makeStream(of: Void.self)
    let familyCancelled = LockIsolated(false)
    let shellsCancelled = LockIsolated(false)
    let transcriptCancelled = LockIsolated(false)

    var cancelInitial = initial
    cancelInitial.isVisible = true
    let cancelStore = TestStore(initialState: cancelInitial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        transcriptStarted.continuation.yield()
        await withTaskCancellationHandler {
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
          }
        } onCancel: {
          transcriptCancelled.setValue(true)
        }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        familyStarted.continuation.yield()
        await withTaskCancellationHandler {
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
          }
        } onCancel: {
          familyCancelled.setValue(true)
        }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        shellsStarted.continuation.yield()
        await withTaskCancellationHandler {
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
          }
        } onCancel: {
          shellsCancelled.setValue(true)
        }
        throw OpenCodeClientError(message: "Cancelled")
      }
    }

    await cancelStore.send(.refreshRequested(.resume)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .resume)
      $0.resync = .init(refreshID: 1)
      $0.restoredShellIDs = [staleShell.id]
    }
    var fIter = familyStarted.stream.makeAsyncIterator()
    var sIter = shellsStarted.stream.makeAsyncIterator()
    var tIter = transcriptStarted.stream.makeAsyncIterator()
    await fIter.next()
    await sIter.next()
    await tIter.next()
    await cancelStore.receive(.jobsResponse(sessionID: root.id, .success([])))

    await cancelStore.send(.visibilityChanged(false)) {
      $0.isVisible = false
      $0.newMessagesBaseline = ["msg_1"]
      $0.refresh = nil
      $0.resync = nil
    }
    await cancelStore.finish()
    #expect(familyCancelled.value)
    #expect(shellsCancelled.value)
    #expect(transcriptCancelled.value)
  }

  @Test
  func watchdogTicksMakeZeroFamilyShellOrPendingWorkRequestsWhenIdleOrInvisible() async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let child = testSession(id: "ses_child", title: "Subagent", directory: "/work/root", updatedAt: now, parentID: root.id)
    let staleShell = OpenCodeShell(
      id: "sh_stale",
      command: "bun run dev",
      sessionID: root.id,
      isUserCommand: true,
      isListed: false
    )
    let initialItems: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Hello")]

    let familyCalls = LockIsolated(0)
    let shellCalls = LockIsolated(0)
    let pendingRequestCalls = LockIsolated(0)
    let inboxCalls = LockIsolated(0)

    var idleVisible = makeState(session: root, cachedItems: initialItems)
    idleVisible.hasRenderedFirstContentFrame = true
    idleVisible.initialTranscriptIsFresh = true
    idleVisible.isVisible = true
    idleVisible.pendingWorkPollSeconds = 12
    // Finished subagents remain in familySessions for the life of the session;
    // an idle session with a finished subagent must still make zero watchdog
    // family, shell, or pending-work requests.
    idleVisible.familySessions = [root, child]
    idleVisible.activeFamilySessionIDs = []
    idleVisible.shells = []

    let idleStore = TestStore(initialState: idleVisible) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ in initialItems }
      $0.openCodeClient.sessionFamily = { _, _ in
        familyCalls.withValue { $0 += 1 }
        return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        shellCalls.withValue { $0 += 1 }
        return []
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        pendingRequestCalls.withValue { $0 += 1 }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        inboxCalls.withValue { $0 += 1 }
        return []
      }
    }

    #expect(!idleStore.state.hasBackgroundWork)
    for tick in 1...3 {
      await idleStore.send(.refreshRequested(.watchdog)) {
        $0.nextRefreshID = tick
        $0.refresh = .init(id: tick, reason: .watchdog)
      }
      await idleStore.receive(.refreshResponse(
        sessionID: root.id,
        requestID: tick,
        .success(.init(observed: root, items: initialItems, scope: .page, context: .inconclusive, observedIsRead: true))
      )) {
        $0.refresh = nil
      }
      await idleStore.receive(.acceptedTranscriptUpdated(sessionID: root.id, items: initialItems))
    }
    await idleStore.finish()
    #expect(familyCalls.value == 0)
    #expect(shellCalls.value == 0)
    #expect(pendingRequestCalls.value == 0)
    #expect(inboxCalls.value == 0)

    // Invisible session with background work: watchdog ticks still make zero
    // family, shell, or pending-work requests.
    var invisibleBusy = idleVisible
    invisibleBusy.isVisible = false
    invisibleBusy.familySessions = [root, child]
    invisibleBusy.activeFamilySessionIDs = [child.id]
    invisibleBusy.shells = [staleShell]

    let invisibleStore = TestStore(initialState: invisibleBusy) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ in initialItems }
      $0.openCodeClient.sessionFamily = { _, _ in
        familyCalls.withValue { $0 += 1 }
        return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        shellCalls.withValue { $0 += 1 }
        return []
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        pendingRequestCalls.withValue { $0 += 1 }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        inboxCalls.withValue { $0 += 1 }
        return []
      }
    }

    #expect(invisibleStore.state.hasBackgroundWork)
    for tick in 1...2 {
      await invisibleStore.send(.refreshRequested(.watchdog)) {
        $0.nextRefreshID = tick
        $0.refresh = .init(id: tick, reason: .watchdog)
      }
      await invisibleStore.receive(.refreshResponse(
        sessionID: root.id,
        requestID: tick,
        .success(.init(observed: root, items: initialItems, scope: .page, context: .inconclusive, observedIsRead: true))
      )) {
        $0.refresh = nil
      }
      await invisibleStore.receive(.acceptedTranscriptUpdated(sessionID: root.id, items: initialItems))
    }
    await invisibleStore.finish()
    #expect(familyCalls.value == 0)
    #expect(shellCalls.value == 0)
    #expect(pendingRequestCalls.value == 0)
    #expect(inboxCalls.value == 0)
  }

  @Test
  func familyResponseDoesNotRestartPendingWorkPollWhenFamilyIDsAreUnchanged() async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let child = testSession(id: "ses_child", title: "Subagent", directory: "/work/root", updatedAt: now, parentID: root.id)
    let grandchild = testSession(id: "ses_grandchild", title: "Grandchild", directory: "/work/root", updatedAt: now, parentID: child.id)

    var initial = makeState(session: root, cachedItems: [.userText(id: "msg_1", text: "Hello")])
    initial.hasRenderedFirstContentFrame = true
    initial.streamIsHealthy = true
    initial.pendingWorkPollSeconds = 12
    initial.familySessions = [root, child]
    initial.activeFamilySessionIDs = [child.id]

    let polledFamilies = LockIsolated<[[String]]>([])
    let inboxCalls = LockIsolated(0)

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.familyPendingRequests = { _, ids, _ in
        polledFamilies.withValue { $0.append(ids) }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        inboxCalls.withValue { $0 += 1 }
        return []
      }
    }

    // Unchanged family session IDs (the subagent still running): the 12 s
    // poll isn't restarted.
    await store.send(.familyResponse(.success(.init(sessions: [root, child], activeSessionIDs: [child.id])))) {
      $0.familyReadAt = now
    }
    // Failed family read while poll is already running: also keeps the running poll untouched.
    await store.send(.familyResponse(.failure(OpenCodeClientError(message: "offline"))))
    #expect(polledFamilies.value.isEmpty)
    #expect(inboxCalls.value == 0)

    // When a new subagent joins the family, the poll restarts so its requests are watched.
    await store.send(.familyResponse(.success(.init(
      sessions: [root, child, grandchild],
      activeSessionIDs: [grandchild.id]
    )))) {
      $0.familySessions = [root, child, grandchild]
      $0.activeFamilySessionIDs = [grandchild.id]
    }
    await store.receive(.pendingRequestsResponse(sessionID: root.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }
    await store.receive(.pendingInputsResponse(sessionID: root.id, []))
    #expect(polledFamilies.value == [[root.id, child.id, grandchild.id]])
    #expect(inboxCalls.value == 1)

    await store.send(.requestsConnectionChanged(false)) {
      $0.requestArrivalsAreLive = false
      $0.requestsConnectionIsAvailable = false
      $0.streamIsHealthy = false
      $0.pendingWorkPollSeconds = nil
      $0.requestFailureAwaitingReconnect = true
    }
    await store.finish()
  }

  @Test(arguments: [false, true])
  func watchdogClearsStaleSingleSessionExternallyActivePill(
    includeStaleActiveRootInFamily: Bool
  ) async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let initialItems: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Hello")]

    var initial = makeState(session: root, cachedItems: initialItems)
    initial.hasRenderedFirstContentFrame = true
    initial.initialTranscriptIsFresh = true
    initial.isVisible = true
    initial.pendingWorkPollSeconds = 12
    initial.isExternallyActive = true
    initial.familySessions = [root]
    initial.activeFamilySessionIDs = includeStaleActiveRootInFamily ? [root.id] : []

    let familyCalls = LockIsolated(0)
    let shellCalls = LockIsolated(0)

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ in initialItems }
      $0.openCodeClient.sessionFamily = { _, _ in
        familyCalls.withValue { $0 += 1 }
        return OpenCodeSessionFamily(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        shellCalls.withValue { $0 += 1 }
        return []
      }
    }

    #expect(!store.state.hasBackgroundWork)
    #expect(store.state.isRunning)

    await store.send(.refreshRequested(.watchdog)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .watchdog)
    }
    await store.receive(.familyResponse(.success(.init(sessions: [root], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.activeFamilySessionIDs = []
    }
    await store.receive(.externalRunStateChanged(isRunning: false)) {
      $0.isExternallyActive = false
      $0.refresh?.followup = .runState
      $0.runWorkGeneration = 1
    }
    await store.receive(.refreshRequested(.runState))
    await store.receive(.shellsResponse(sessionID: root.id, .success([])))
    await store.receive(.refreshResponse(
      sessionID: root.id,
      requestID: 1,
      .success(.init(observed: root, items: initialItems, scope: .page, context: .inconclusive, observedIsRead: true))
    )) {
      $0.refresh = nil
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: root.id, items: initialItems))
    await store.receive(.refreshRequested(.runState)) {
      $0.nextRefreshID = 2
      $0.refresh = .init(id: 2, reason: .runState)
    }
    await store.receive(.refreshResponse(
      sessionID: root.id,
      requestID: 2,
      .success(.init(observed: root, items: initialItems, scope: .page, context: .inconclusive, observedIsRead: true))
    )) {
      $0.refresh = nil
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: root.id, items: initialItems))
    await store.finish()

    #expect(!store.state.isExternallyActive)
    #expect(!store.state.isRunning)
    #expect(store.state.activeFamilySessionIDs.isEmpty)
    #expect(familyCalls.value == 1)
    #expect(shellCalls.value == 1)
  }

  @Test(arguments: [true, false])
  func resumeDuringInFlightRefreshStillReconcilesSubagentsAndShells(
    inFlightFollowupIsRunState: Bool
  ) async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let child = testSession(id: "ses_child", title: "Subagent", directory: "/work/root", updatedAt: now, parentID: root.id)
    let staleShell = OpenCodeShell(
      id: "sh_stale",
      command: "bun run dev",
      sessionID: root.id,
      isUserCommand: true,
      isListed: false
    )
    let initialItems: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Hello")]

    var initial = makeState(session: root, cachedItems: initialItems)
    initial.hasRenderedFirstContentFrame = true
    initial.initialTranscriptIsFresh = true
    initial.isVisible = true
    initial.pendingWorkPollSeconds = 12
    initial.nextRefreshID = 1
    initial.refresh = inFlightFollowupIsRunState
      ? .init(id: 1, reason: .invalidation, followup: .runState)
      : .init(id: 1, reason: .settlement(messageID: "msg_1"))
    initial.familySessions = [root, child]
    initial.activeFamilySessionIDs = [child.id]
    initial.shells = [staleShell]

    let familyCalls = LockIsolated(0)
    let shellCalls = LockIsolated(0)
    let familyGate = AsyncStream<Void>.makeStream()
    let shellsGate = AsyncStream<Void>.makeStream()
    let jobsGate = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.sessionFamily = { _, _ in
        familyCalls.withValue { $0 += 1 }
        for await _ in familyGate.stream { break }
        return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        shellCalls.withValue { $0 += 1 }
        for await _ in shellsGate.stream { break }
        return []
      }
      $0.openCodeClient.runningJobs = { _, _ in
        for await _ in jobsGate.stream { break }
        return []
      }
    }

    await store.send(.refreshRequested(.resume)) {
      if !inFlightFollowupIsRunState {
        $0.refresh?.followup = .resume
      }
      $0.restoredShellIDs = [staleShell.id]
    }
    jobsGate.continuation.yield()
    await store.receive(.jobsResponse(sessionID: root.id, .success([])))
    familyGate.continuation.yield()
    await store.receive(.familyResponse(.success(.init(sessions: [root, child], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.activeFamilySessionIDs = []
    }
    shellsGate.continuation.yield()
    await store.receive(.shellsResponse(sessionID: root.id, .success([]))) {
      $0.shells = []
      $0.restoredShellIDs = []
    }
    if !inFlightFollowupIsRunState {
      // Even if a later .runState overwrites the settlement's followup before
      // the settlement finishes, the .resume background refresh already ran.
      await store.send(.refreshRequested(.runState)) {
        $0.refresh?.followup = .runState
      }
    }
    await store.finish()

    #expect(store.state.activeSubagents.isEmpty)
    #expect(store.state.backgroundShells.isEmpty)
    #expect(familyCalls.value == 1)
    #expect(shellCalls.value == 1)
  }

  @Test
  func becomingVisibleAfterInvisibleReconnectReconcilesAndStartsPendingWorkPoll() async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = testSession(id: "ses_root", title: "Root", directory: "/work/root", updatedAt: now)
    let child = testSession(id: "ses_child", title: "Subagent", directory: "/work/root", updatedAt: now, parentID: root.id)
    let staleShell = OpenCodeShell(
      id: "sh_stale",
      command: "bun run dev",
      sessionID: root.id,
      isUserCommand: true,
      isListed: false
    )
    let initialItems: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Hello")]

    var initial = makeState(session: root, cachedItems: initialItems)
    initial.hasRenderedFirstContentFrame = true
    initial.initialTranscriptIsFresh = false
    initial.isVisible = false
    initial.requestsConnectionIsAvailable = true
    initial.streamIsHealthy = true
    initial.pendingWorkPollSeconds = nil
    initial.nextRefreshID = 1
    initial.refresh = .init(id: 1, reason: .reconnect)
    initial.familySessions = [root, child]
    initial.activeFamilySessionIDs = [child.id]
    initial.shells = [staleShell]

    let familyCalls = LockIsolated(0)
    let shellCalls = LockIsolated(0)
    let pendingRequestCalls = LockIsolated(0)
    let inboxCalls = LockIsolated(0)
    let familyGate = AsyncStream<Void>.makeStream()
    let shellsGate = AsyncStream<Void>.makeStream()
    let jobsGate = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.continuousClock = TestClock()
      $0.openCodeClient.sessionFamily = { _, _ in
        familyCalls.withValue { $0 += 1 }
        for await _ in familyGate.stream { break }
        return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        shellCalls.withValue { $0 += 1 }
        for await _ in shellsGate.stream { break }
        return []
      }
      $0.openCodeClient.runningJobs = { _, _ in
        for await _ in jobsGate.stream { break }
        return []
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        pendingRequestCalls.withValue { $0 += 1 }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        inboxCalls.withValue { $0 += 1 }
        return []
      }
    }

    await store.send(.visibilityChanged(true)) {
      $0.isVisible = true
      $0.resync = .init(refreshID: 1)
      $0.restoredShellIDs = [staleShell.id]
    }
    jobsGate.continuation.yield()
    await store.receive(.jobsResponse(sessionID: root.id, .success([])))
    shellsGate.continuation.yield()
    await store.receive(.shellsResponse(sessionID: root.id, .success([]))) {
      $0.shells = []
      $0.restoredShellIDs = []
    }
    familyGate.continuation.yield()
    await store.receive(.familyResponse(.success(.init(sessions: [root, child], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.activeFamilySessionIDs = []
      $0.pendingWorkPollSeconds = 60
    }
    await store.receive(.pendingRequestsResponse(sessionID: root.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }
    await store.receive(.pendingInputsResponse(sessionID: root.id, []))

    #expect(store.state.activeSubagents.isEmpty)
    #expect(store.state.backgroundShells.isEmpty)
    #expect(store.state.pendingWorkPollSeconds == 60, "Settled on a healthy stream: the safety net")
    #expect(familyCalls.value == 1)
    #expect(shellCalls.value == 1)
    #expect(pendingRequestCalls.value == 1)
    #expect(inboxCalls.value == 1)

    await store.send(.visibilityChanged(false)) {
      $0.isVisible = false
      $0.newMessagesBaseline = ["msg_1"]
      $0.refresh = nil
      $0.resync = nil
    }
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestArrivalsAreLive = false
      $0.requestsConnectionIsAvailable = false
      $0.streamIsHealthy = false
      $0.pendingWorkPollSeconds = nil
      $0.requestFailureAwaitingReconnect = true
    }
    await store.finish()
  }
}
