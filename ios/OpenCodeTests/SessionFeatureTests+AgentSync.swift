import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Waiting agent picks across relaunches, reopened sessions and switches
/// still on their way.
@MainActor
extension SessionFeatureTests {
  @Test
  func aMalformedStoredAgentPickIsNoPick() {
    #expect(SessionAgentChoice(stored: StoredAgentPick(agent: "", over: "build")) == .server)
    #expect(SessionAgentChoice(stored: StoredAgentPick(agent: "")) == .server)
    #expect(SessionAgentChoice(stored: StoredAgentPick(agent: "plan", over: "plan")) == .server)
    #expect(SessionAgentChoice(picking: "", over: "build") == .server)
    #expect(SessionAgentChoice(stored: StoredAgentPick(agent: "plan", over: "")).stored == StoredAgentPick(agent: "plan"))
  }

  @Test
  func anEmptyStoredAgentPickIsNeverSent() {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let state = makeState(session: agentSession("build"))
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": StoredAgentPick(agent: "", over: "build")] }
    #expect(state.sendAgent == nil)
    #expect(state.currentAgentID == "build")
  }

  @Test
  func agentPicksEarlierBuildsKeptAreDroppedAtLaunch() {
    defer { resetAgentKeys() }
    @Shared(.legacySessionAgents) var legacy
    $legacy.withLock { $0 = ["ses_1": "plan"] }
    _ = AppFeature.State()
    #expect(legacy.isEmpty)
    #expect(makeState(session: agentSession("build")).sendAgent == nil)
  }

  @Test(arguments: [("build", "plan"), ("ask", nil)] as [(String, String?)])
  func aReopenedSessionKeepsItsPickOnlyOverTheSameAgent(now: String, waiting: String?) async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    var left = makeState(session: agentSession("build"))
    left.pickAgent("plan")

    let session = agentSession(now)
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    let reopened = home.makeDetail(for: session, cachedItems: [])
    #expect(reopened.sendAgent == waiting)
    #expect(reopened.currentAgentID == (waiting ?? now))

    var reading = makeState(session: session)
    reading.refresh = .init(id: 1, reason: .invalidation)
    let store = agentStore(reading, calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(agentRead(session, now))
    #expect(store.state.sessionAgents[session.id]?.agent == waiting)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aSwitchOnItsWayCountsAsAppliedWhenSeenFirst() {
    let pick = SessionAgentChoice(picking: "ask", over: "build")
    #expect(pick.after(.observed("plan", inFlight: ["plan"])) == SessionAgentChoice(picking: "ask", over: "plan"))
    #expect(pick.after(.observed("ask", inFlight: ["ask"])) == .server)
    #expect(pick.after(.observed("review", inFlight: ["plan"])) == .server)

    let started = SessionAgentSync().after(.started("plan")).after(.started("ask"))
    #expect(started.after(.observed("build")) == started)
    let seen = started.after(.observed("plan"))
    #expect(seen.inFlight == ["ask"])
    #expect(seen.snapshots == .unverified)
    #expect(seen.after(.landed("plan")) == seen)
  }

  @Test(arguments: [false, true])
  func aNewerPickOutlivesAnEarlierSwitchSeenBeforeItsAnswer(fromHome: Bool) async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    var session = agentSession("build")
    var state = makeState(session: session, draft: "hello")
    state.streamIsHealthy = true
    state.pickAgent("plan")
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = agentStore(state, calls: .init([]), holdingSwitch: gate)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.send(.agentPicked("ask"))

    if fromHome {
      session.agent = "plan"
      await store.send(.sessionSnapshotUpdated(session))
    } else {
      await store.send(.refreshRequested(.invalidation))
      var observed = session
      observed.agent = "plan"
      await store.send(.refreshResponse(
        sessionID: session.id, requestID: store.state.refresh?.id ?? 0,
        .success(.init(observed: observed, items: [], scope: .page, observedIsRead: true))
      ))
    }
    #expect(store.state.session?.agent == "plan")
    #expect(store.state.sendAgent == "ask")

    open.yield()
    await store.receive(.agentApplied(sessionID: session.id, "plan"))
    #expect(store.state.sessionAgents[session.id] == StoredAgentPick(agent: "ask", over: "plan"))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aStaleSnapshotAfterASwitchWaitsForARead() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let stale = agentSession("build")
    var state = makeState(session: stale)
    state.streamIsHealthy = true
    state.agentApplied("plan", sessionID: stale.id)
    state.pickAgent("ask")
    let store = agentStore(state, calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionSnapshotUpdated(stale))
    #expect(store.state.session?.agent == "plan")
    #expect(store.state.sendAgent == "ask")
    await store.receive(.refreshRequested(.invalidation))

    var observed = stale
    observed.agent = "review"
    await store.send(.refreshResponse(
      sessionID: stale.id, requestID: store.state.refresh?.id ?? 0,
      .success(.init(observed: observed, items: [], scope: .page, observedIsRead: true))
    ))
    #expect(store.state.session?.agent == "review", "The read decides")
    #expect(store.state.sessionAgents.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }
}
