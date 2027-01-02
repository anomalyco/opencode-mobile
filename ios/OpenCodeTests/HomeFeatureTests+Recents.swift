import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

private var openSession: OpenCodeSession {
  OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
}

private var newerSession: OpenCodeSession {
  OpenCodeSession(id: "ses_newer", title: "Newer", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 50))
}

extension HomeFeatureTests {
  @Test func sendingMovesTheSessionToTheTopOfRecentsBeforeTheServerCatchesUp() async {
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100))
    #expect(store.state.recentSessions.map(\.id) == [newerSession.id, openSession.id])

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == openSession.id }!), "The reader's own send is not unread")

    // A list fetched before the server recorded the send must not demote it.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, openSession], activeSessionIDs: [])))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])

    // Once the server reports the send, the server wins again.
    var caughtUp = openSession
    caughtUp.updatedAt = Date(timeIntervalSince1970: 120)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, caughtUp], activeSessionIDs: [])))
    #expect(store.state.sessions.first { $0.id == openSession.id }?.updatedAt == caughtUp.updatedAt)
    #expect(store.state.localActivity.isEmpty)
    await store.skipInFlightEffects()
  }

  /// Dictation's Send (and release-to-send) goes out through
  /// `deferredSendReady`, not `sendTapped`; a queued send through `queueTapped`.
  @Test(arguments: ["dictationSend", "dictationQueue", "queueTapped"])
  func everySendPathMovesTheSessionToTheTopOfRecents(_ path: String) async {
    let send: SessionFeature.Action = switch path {
    case "dictationSend": .deferredSendReady(.steer)
    case "dictationQueue": .deferredSendReady(.queue)
    default: .queueTapped
    }
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100))

    await store.send(.sessionDetail(.presented(send)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  /// A server command sent before the command list loaded goes out as the list lands.
  @Test func aHeldCommandMovesTheSessionOnceItGoes() async {
    let gate = AsyncStream<Void>.makeStream()
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100), draft: "/deploy now")
    store.dependencies.openCodeClient.commands = { _, _ in
      for await _ in gate.stream { break }
      return [OpenCodeAutocompleteCommand(name: "deploy")]
    }
    store.dependencies.openCodeClient.sendCommand = { _, _, _, _, _, _ in try? await Task.never() }

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.recentSessions.map(\.id) == [newerSession.id, openSession.id], "A held command hasn't gone")

    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.sessionDetail.presented.autocomplete.commandsLoaded)
    #expect(store.state.sessionDetail?.draft.isEmpty == true)
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  /// The same wait, for a command the app runs itself: it sends no message.
  @Test func aHeldAppCommandDoesNotMoveTheSession() async {
    let gate = AsyncStream<Void>.makeStream()
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100), draft: "/rename Secret")
    store.dependencies.openCodeClient.commands = { _, _ in
      for await _ in gate.stream { break }
      return []
    }
    store.dependencies.openCodeClient.renameSession = { _, _, _ in }

    await store.send(.sessionDetail(.presented(.sendTapped)))
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.sessionDetail.presented.autocomplete.commandsLoaded)
    #expect(store.state.sessionDetail?.draft.isEmpty == true)
    #expect(store.state.localActivity.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A voice clip the model can't read stays in the composer while the text goes.
  @Test func aSendThatLeavesAVoiceClipBehindMovesTheSession() async {
    let clip = OpenCodeOutgoingAttachment(data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: "")
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100), attachments: [clip])

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.sessionDetail?.draft.isEmpty == true)
    #expect(store.state.sessionDetail?.pendingAttachments.map(\.id) == [clip.id])
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  /// Mid-run with only that clip in the composer, Send has nothing to send.
  @Test func aVoiceClipThatCannotGoAloneDoesNotMoveTheSession() async {
    let clip = OpenCodeOutgoingAttachment(data: Data([1, 2, 3]), mime: "audio/wav", name: "voice.wav", voiceTranscript: "")
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100), draft: "", attachments: [clip], isAwaitingReply: true)

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.sessionDetail?.pendingAttachments.map(\.id) == [clip.id])
    #expect(store.state.localActivity.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func serverTimeBehindAFastPhoneClockStillSettlesTheLocalSend() async {
    // The phone's clock runs an hour ahead of the server's.
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 3_600))

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])

    var caughtUp = openSession
    caughtUp.updatedAt = Date(timeIntervalSince1970: 60)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, caughtUp], activeSessionIDs: [])))
    #expect(store.state.sessions.first { $0.id == openSession.id }?.updatedAt == caughtUp.updatedAt)
    #expect(store.state.localActivity.isEmpty)
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  /// `openSession` is on screen with a draft, behind `newerSession`.
  private func recentsSendStore(
    now: Date,
    draft: String = "Ship it",
    attachments: [OpenCodeOutgoingAttachment] = [],
    isAwaitingReply: Bool = false
  ) -> TestStoreOf<HomeFeature> {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = openSession
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [newerSession, openSession], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: openSession, cachedItems: [])
    state.sessionDetail?.draft = draft
    state.sessionDetail?.pendingAttachments = attachments
    state.sessionDetail?.isAwaitingReply = isAwaitingReply
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.uuid = .incrementing
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }
}
