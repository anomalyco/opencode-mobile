import ComposableArchitecture
import Dependencies
import Foundation
import Testing
@testable import OpenCode

extension ComposerPersistenceTests {
  @Test
  func familySwitchDeduplicationSessionCreatedOutboxPromotionAndSubagentCatchUpParking() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let outbox = PromptOutbox()
    let undelivered = UndeliveredPrompts()
    outbox.bind(persistence)
    undelivered.bind(persistence)

    var childSession = OpenCodeSession(
      id: "ses_child",
      title: "Subagent",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_100)
    )
    childSession.parentID = session.id

    let unreadSession = OpenCodeSession(
      id: "ses_unread",
      title: "Unread root",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_200),
      idleMilliseconds: 2_000
    )
    var unreadChild = OpenCodeSession(
      id: "ses_unread_child",
      title: "Unread child",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_250),
      idleMilliseconds: 2_500
    )
    unreadChild.parentID = unreadSession.id

    // 1. Duplicate draft on .familyPicked: neither parkDraft nor setSharedDraft duplicates into the composer.
    let homeState = withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [unreadSession, session, childSession],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [session.id: [], childSession.id: [], unreadSession.id: []]
      state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
      state.sessionDetail?.familySessions = [session, childSession]
      state.sessionDetail?.familyRootID = session.id
      state.pushSubagent(childSession)
      return state
    }

    let familyDedupStore = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
      $0.openCodeClient.getSession = { [childSession] _, id throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return id == childSession.id ? childSession : self.session
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    familyDedupStore.exhaustivity = .off(showSkippedAssertions: false)

    func setDraft(_ text: String) -> SessionFeature.Action {
      .binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed(text))
    }

    let pushedID = try #require(familyDedupStore.state.subagentStack.last?.id)
    await familyDedupStore.send(.subagentStack(.element(id: pushedID, action: setDraft("Parked subagent draft"))))
    await familyDedupStore.send(.subagentsPopped(toDepth: 0))
    let parkedSubagentShare = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      familyDedupStore.state.sharedDrafts[.session(childSession.id)]?.text
    }
    #expect(parkedSubagentShare == "Parked subagent draft")

    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    #expect(
      familyDedupStore.state.sessionDetail?.draft == "Parked subagent draft",
      "Picking a family session after parkDraft loads the draft once without appending waitingShares again"
    )

    await familyDedupStore.send(.sessionDetail(.presented(setDraft(""))))
    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(session.id))))
    await familyDedupStore.send(
      .sessionDetail(.presented(.delegate(.keepDraft(.session(childSession.id), SharedComposerDraft(text: "Shared to child")))))
    )
    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    #expect(
      familyDedupStore.state.sessionDetail?.draft == "Shared to child",
      "Picking a family session with a waiting share absorbs it once without pre-loading from current.drafts"
    )
    await familyDedupStore.skipInFlightEffects(strict: false)

    // 2. .sessionCreated promotes the draft outbox and clears outboxDraftID, and restorePersistedDraft migrates nil-session drafts.
    let createdSession = OpenCodeSession(
      id: "ses_created_from_draft",
      title: "Created session",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_300)
    )
    let draftHomeState = withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session],
          activeSessionIDs: []
        )
      )
      state.sessionDetail = state.makeDraft()
      return state
    }

    let sendAttempt = LockIsolated(0)
    let draftCreatedStore = TestStore(initialState: draftHomeState) {
      HomeFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in createdSession }
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in createdSession }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        let attempt = sendAttempt.withValue { value -> Int in
          value += 1
          return value
        }
        if attempt > 1 {
          throw OpenCodeClientError(message: "Second prompt failed on aliased draft lane", statusCode: 400)
        }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNotUnderTest
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    draftCreatedStore.exhaustivity = .off(showSkippedAssertions: false)

    await draftCreatedStore.send(.sessionDetail(.presented(setDraft("First prompt in new session"))))
    await draftCreatedStore.send(.sessionDetail(.presented(.sendTapped)))
    await draftCreatedStore.receive(.sessionDetail(.presented(.sessionCreated(createdSession))))
    #expect(draftCreatedStore.state.sessionDetail?.session?.id == createdSession.id)
    #expect(draftCreatedStore.state.sessionDetail?.outboxDraftID == nil, "sessionCreated clears outboxDraftID")
    await draftCreatedStore.receive {
      guard case .sessionDetail(.presented(.promptAdmitted)) = $0 else { return false }
      return true
    }

    // Now send a second prompt on `.session(createdSession.id)` (which aliases to the unpruned draft lane) and fail:
    await draftCreatedStore.send(.sessionDetail(.presented(setDraft("Second prompt in created session"))))
    await draftCreatedStore.send(.sessionDetail(.presented(.sendTapped)))
    await draftCreatedStore.receive {
      guard case .sessionDetail(.presented(.promptFailed)) = $0 else { return false }
      return true
    }
    #expect(
      persistence.loadOutbox(server.persistenceID, nil).isEmpty,
      "Later send or failure on the aliased session lane never writes draftID back into the nil-session outbox"
    )
    #expect(persistence.loadOutbox(server.persistenceID, createdSession.id).count == 1)

    await draftCreatedStore.send(.newSessionTapped)
    #expect(draftCreatedStore.state.sessionDetail?.session == nil, "Later New Session tap starts fresh instead of adopting the old session")
    #expect(draftCreatedStore.state.sessionDetail?.outboxDraftID == nil)
    await draftCreatedStore.skipInFlightEffects(strict: false)

    // Cold restore when createSession succeeded before termination and a follow-up draft was typed under nil sessionID:
    let coldPersistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let coldPending = SessionFeature.PendingPrompt(
      messageID: secondID,
      text: "Created before crash",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    coldPersistence.recordOutbox(
      server.persistenceID,
      nil,
      secondID,
      project.directory,
      secondID,
      createdSession,
      coldPending,
      false,
      "\(server.persistenceID)|draft:\(secondID)"
    )
    coldPersistence.scheduleDraft(
      server.persistenceID,
      nil,
      project,
      .init(text: "Follow-up typed before create settled")
    )
    let coldRestoredHome = withDependencies {
      $0.composerPersistence = coldPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session],
          activeSessionIDs: []
        )
      )
    }
    #expect(coldRestoredHome.sessionDetail?.session?.id == createdSession.id)
    #expect(
      coldRestoredHome.sessionDetail?.draft == "Follow-up typed before create settled",
      "restorePersistedDraft migrates the nil-session follow-up draft to created.id"
    )
    #expect(coldPersistence.loadDraft(server.persistenceID, nil) == nil)
    #expect(coldPersistence.loadDraft(server.persistenceID, createdSession.id)?.draft.text == "Follow-up typed before create settled")

    // 3. Catch Up entered from a subagent parks the subagent composer under the subagent ID without overwriting the root draft,
    // and promoteCatchUpDetail migrates catchUpFamilyDrafts.
    let catchUpPersistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let subagentCatchUpHome = withDependencies {
      $0.composerPersistence = catchUpPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [unreadSession, session],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [
        session.id: [],
        childSession.id: [],
        unreadSession.id: [],
        unreadChild.id: [],
      ]
      state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
      state.sessionDetail?.familySessions = [session, childSession]
      state.sessionDetail?.familyRootID = session.id
      return state
    }

    let subagentCatchUpStore = TestStore(initialState: subagentCatchUpHome) {
      HomeFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.composerPersistence = catchUpPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.getSession = { [childSession, unreadChild] _, id throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return switch id {
        case childSession.id: childSession
        case unreadSession.id: unreadSession
        case unreadChild.id: unreadChild
        default: self.session
        }
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    subagentCatchUpStore.exhaustivity = .off(showSkippedAssertions: false)

    catchUpPersistence.scheduleDraft(
      server.persistenceID,
      unreadSession.id,
      nil,
      .init(text: "Earlier unread root draft")
    )
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Root draft stays intact"))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Subagent draft before Catch Up"))))
    #expect(catchUpPersistence.loadDraft(server.persistenceID, session.id)?.draft.text == "Root draft stays intact")

    await subagentCatchUpStore.send(.catchUp(.tapped))
    #expect(subagentCatchUpStore.state.catchUp?.returnSessionID == session.id)
    #expect(subagentCatchUpStore.state.catchUp?.returnComposerSessionID == childSession.id)

    await subagentCatchUpStore.send(
      .sessionDetail(
        .presented(
          .familyResponse(
            .success(
              OpenCodeSessionFamily(
                sessions: [unreadSession, unreadChild],
                activeSessionIDs: []
              )
            )
          )
        )
      )
    )
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Unread root card draft"))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(unreadChild.id))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Unread child card draft"))))

    await subagentCatchUpStore.send(.catchUp(.openTapped))
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, session.id)?.draft.text == "Root draft stays intact",
      "Leaving Catch Up entered from a subagent does not overwrite the root session's draft"
    )
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, childSession.id)?.draft.text == "Subagent draft before Catch Up",
      "Leaving Catch Up parks the subagent's composer under the subagent's own session ID"
    )
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, unreadSession.id)?.draft.text == "Earlier unread root draft\n\nUnread root card draft",
      "promoteCatchUpDetail merges drafts typed on other family members of the Catch Up card after any existing draft"
    )
    #expect(subagentCatchUpStore.state.sessionDetail?.session?.id == unreadChild.id)
    #expect(subagentCatchUpStore.state.sessionDetail?.draft == "Unread child card draft")
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(unreadSession.id))))
    #expect(subagentCatchUpStore.state.sessionDetail?.draft == "Earlier unread root draft\n\nUnread root card draft")
    await subagentCatchUpStore.skipInFlightEffects(strict: false)
  }
}
