import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Agent Selection (OC-511).
@MainActor
extension SessionFeatureTests {
  private static let agents = [
    OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary"),
    OpenCodeAutocompleteAgent(id: "plan", name: "plan", mode: "primary"),
  ]

  /// Records each switch and prompt; the reply's wait and reads never end,
  /// so only the send itself is under test. A switch waits for `gate`: the
  /// shared pick it clears would otherwise go before its action is received.
  func agentStore(
    _ state: SessionFeature.State,
    calls: LockIsolated<[String]>,
    refuseAgent: Bool = false,
    holdingSwitch gate: AsyncStream<Void>? = nil
  ) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.switchAgent = { _, sessionID, agent throws(OpenCodeClientError) in
        if let gate { for await _ in gate { break } }
        calls.withValue { $0.append("agent \(sessionID) \(agent)") }
        if refuseAgent { throw OpenCodeClientError(message: "Agent not found", statusCode: 400) }
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in calls.withValue { $0.append("prompt \(text) \(delivery)") } }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in calls.withValue { $0.append("deliver \(delivery)") } }
      $0.openCodeClient.pendingInputs = { _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.message = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.getSession = { _, _ in try? await Task.sleep(for: .seconds(3600)); return testSession() }
      $0.openCodeClient.transcript = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return .init(permissions: []) }
    }
  }

  /// The agent keys are app-wide: every test leaves them as it found them.
  func resetAgentKeys() {
    @Shared(.agentSelection) var agentSelection
    @Shared(.sessionAgents) var sessionAgents
    @Shared(.defaultAgentID) var defaultAgentID
    @Shared(.knownPrimaryAgents) var knownPrimaryAgents
    $agentSelection.withLock { $0 = false }
    $sessionAgents.withLock { $0 = [:] }
    $defaultAgentID.withLock { $0 = "" }
    $knownPrimaryAgents.withLock { $0 = [] }
  }

  func turnAgentSelectionOn() {
    @Shared(.agentSelection) var agentSelection
    $agentSelection.withLock { $0 = true }
  }

  func agentSession(_ agent: String? = "build", id: String = "ses_1") -> OpenCodeSession {
    testSession(id: id, agent: agent)
  }

  @Test
  func onlyVisiblePrimaryAgentsAreChoosable() {
    let agents = [
      OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary"),
      OpenCodeAutocompleteAgent(id: "general", name: "general", mode: "subagent"),
      OpenCodeAutocompleteAgent(id: "title", name: "title", mode: "primary", hidden: true),
      OpenCodeAutocompleteAgent(id: "reviewer", name: "Reviewer", mode: "all"),
    ]
    #expect(OpenCodeAutocompleteAgent.choosable(agents).map(\.id) == ["build", "reviewer"])
    #expect(agents[0].displayName == "Build")
    #expect(agents[3].displayName == "Reviewer")
  }

  /// A failed list request retries, so the menu doesn't stay on "Loading
  /// Agents…" until the app restarts.
  @Test
  func aFailedAgentsRequestRetries() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let tries = LockIsolated(0)
    let agents = Self.agents
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        tries.withValue { $0 += 1 }
        if tries.value < 3 { throw OpenCodeClientError(message: "offline") }
        return agents
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    #expect(tries.value == 3)
  }

  /// The server's agents changed (`agent.updated`): a list already shown is
  /// read again; with none listed yet there's nothing to replace.
  @Test
  func anAgentCatalogChangeListsTheAgentsAgain() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let asked = LockIsolated(0)
    let reviewer = OpenCodeAutocompleteAgent(id: "reviewer", name: "Reviewer", mode: "primary")
    let updated = Self.agents + [reviewer]
    // Held until `agentsRequested` is asserted, so the shared list it writes
    // lands with its own response.
    let release = AsyncStream.makeStream(of: Void.self)
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.openCodeClient.primaryAgents = { _, _ in
        asked.withValue { $0 += 1 }
        for await _ in release.stream { break }
        return updated
      }
    }
    await store.send(.catalogChanged(.agents))
    #expect(asked.value == 0)

    await store.send(.agentsResponse(.success(Self.agents))) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    await store.send(.catalogChanged(.agents)) {
      $0.agentSelection.listedDirectory = nil
    }
    await store.receive(\.agentsRequested)
    release.continuation.yield()
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = updated
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = updated }
    }
    #expect(asked.value == 1)
  }

  /// The chip mounts each time the composer expands: once its folder's list
  /// is in, mounting again asks the server for nothing.
  @Test
  func expandingTheComposerAgainDoesNotListAgentsAgain() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let asked = LockIsolated(0)
    let agents = Self.agents
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        asked.withValue { $0 += 1 }
        return agents
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    await store.send(.agentsRequested)
    await store.send(.agentsRequested)
    #expect(asked.value == 1, "Listed once for the folder")
  }

  /// After the last try the failure is reported once, not retried forever.
  @Test
  func agentsRequestGivesUpAfterTheLastTry() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let tries = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        tries.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "offline")
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.failure)
    #expect(tries.value == SessionFeature.agentsAttempts)
  }

  /// Moving a new session's draft to another project lists that project's
  /// agents, not the ones of the project it started in (TestFlight build 702).
  @Test
  func aDraftMovedToAnotherProjectListsThatProjectsAgents() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let first = OpenCodeProject(id: "p1", name: "one", directory: "/srv/one")
    let second = OpenCodeProject(id: "p2", name: "two", directory: "/srv/two")
    let manager = [OpenCodeAutocompleteAgent(id: "manager", name: "Manager", mode: "primary")]
    let asked = LockIsolated<[String?]>([])
    var state = SessionFeature.State(server: testServer, draftProject: first, projects: [first, second])
    state.primaryAgents = Self.agents
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.primaryAgents = { _, directory throws(OpenCodeClientError) in
        asked.withValue { $0.append(directory) }
        return manager
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.draftProjectTapped(second)) {
      $0.draftProject = second
      $0.primaryAgents = []
    }
    await store.receive(\.agentsRequested)
    await store.receive(\.agentsResponse.success) { $0.primaryAgents = manager }
    #expect(asked.value == ["/srv/two"])
  }

  /// The list is kept for Settings; a pick is remembered for its session.
  @Test
  func aPickIsRememberedForItsSession() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let store = agentStore(makeState(session: agentSession()), calls: .init([]))
    await store.send(.agentsResponse(.success(Self.agents))) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    #expect(store.state.currentAgentName == "Build")
    await store.send(.agentPicked("plan")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    }
    #expect(store.state.currentAgentName == "Plan")
    #expect(store.state.sendAgent == "plan")
    // The one already chosen is no change.
    await store.send(.agentPicked("plan"))
  }

  /// A pick is applied just before the prompt; once the session has it,
  /// the next send switches nothing.
  @Test
  func aPickedAgentIsAppliedOnceBeforeThePrompt() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let store = agentStore(makeState(session: agentSession(), draft: "hello"), calls: calls)
    await store.send(.agentPicked("plan")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    }
    await store.send(.sendTapped) {
      expectOptimisticSend(&$0)
      $0.agentSelection.sync = $0.agentSelection.sync.after(.started("plan"))
    }
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
      $0.refresh?.agentChanged = true
      $0.agentSelection.sync = $0.agentSelection.sync.after(.landed("plan"))
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_1 plan", "prompt hello steer"])
    #expect(store.state.sendAgent == nil, "The session has it now")
    await store.skipInFlightEffects()
  }

  @Test
  func aPickedAgentIsAppliedBeforeACommand() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "/review check main")
    let review = OpenCodeAutocompleteCommand(name: "review", description: "Review changes")
    state.autocomplete.chips = [ComposerAutocompleteChip(id: UUID(), item: .command(review))]
    let store = agentStore(state, calls: calls)
    store.dependencies.openCodeClient.sendCommand = { _, _, name, _, _, _ in calls.withValue { $0.append("command \(name)") } }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentPicked("plan"))
    await store.send(.sendTapped)
    await store.receive(\.autocomplete.commandFinished)
    #expect(calls.value == ["agent ses_1 plan", "command review"])
    #expect(store.state.sendAgent == nil)
    await store.skipInFlightEffects()
  }

  /// Back to the session's first agent: it's switched again, never left on
  /// the one picked in between.
  @Test
  func switchingBackToTheInitialAgentAppliesIt() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let state = makeState(session: agentSession("plan"), draft: "hello")
    let store = agentStore(state, calls: calls)
    #expect(store.state.sendAgent == nil)
    await store.send(.agentPicked("build")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "build", over: "plan")] }
    }
    await store.send(.sendTapped) {
      expectOptimisticSend(&$0)
      $0.agentSelection.sync = $0.agentSelection.sync.after(.started("build"))
    }
    await store.receive(.agentApplied(sessionID: "ses_1", "build")) {
      $0.session?.agent = "build"
      $0.familySessions[0].agent = "build"
      $0.refresh?.agentChanged = true
      $0.agentSelection.sync = $0.agentSelection.sync.after(.landed("build"))
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_1 build", "prompt hello steer"])
    await store.skipInFlightEffects()
  }

  /// A refused agent fails the send, saying why, rather than posting it to
  /// the old agent. The pick keeps waiting.
  @Test
  func aRefusedAgentFailsTheSendWithoutPostingIt() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "hello")
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    let store = agentStore(state, calls: calls, refuseAgent: true)
    await store.send(.sendTapped) {
      expectOptimisticSend(&$0)
      $0.agentSelection.sync = $0.agentSelection.sync.after(.started("plan"))
    }
    await store.receive(\.promptFailed) {
      $0.promptStates = [:]
      $0.isAwaitingReply = false
      $0.failedSends = [.init(
        pending: .init(messageID: Self.sentID, text: "hello", attachments: [], requestEpoch: 1, agent: "plan"),
        reason: "Couldn’t switch agent: Agent not found"
      )]
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_1", items: []))
    #expect(calls.value == ["agent ses_1 plan"], "Never posted")
    #expect(store.state.session?.agent == "build")
    #expect(store.state.sendAgent == "plan")
  }

  /// Off, nothing changes: even a remembered pick sends no switch.
  @Test
  func agentSelectionOffSendsNoAgent() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "hello")
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    let store = agentStore(state, calls: calls)
    await store.send(.agentsRequested)
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["prompt hello steer"])
    await store.skipInFlightEffects()
  }

  /// A queued send never switches the run it waits behind: its agent applies
  /// when its message starts.
  @Test
  func aQueuedSendAppliesItsAgentWhenItStarts() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    let store = agentStore(state, calls: calls)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    store.exhaustivity = .on
    #expect(calls.value == ["prompt Do this afterwards queue"], "The running turn keeps its agent")
    #expect(store.state.queuedAgentPicks == [Self.sentID: "plan"])

    // The run ends and the queued message starts: history has it.
    let epoch = store.state.promptStates[Self.sentID]?.requestEpoch ?? store.state.pendingPromptPositions[Self.sentID]?.requestEpoch
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.promptEchoResponse(
      sessionID: "ses_1", messageID: Self.sentID, requestEpoch: epoch ?? -1,
      items: [.userText(id: Self.sentID, text: "Do this afterwards")]
    ))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks.isEmpty)
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
      $0.refresh?.agentChanged = true
      $0.agentSelection.sync = $0.agentSelection.sync.after(.landed("plan"))
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
    #expect(calls.value.last == "agent ses_1 plan")
    await store.skipInFlightEffects()
  }

  /// Send Now makes a queued send a steer, which applies its agent at once;
  /// Move to Queue makes a waiting pick wait with the message again.
  @Test
  func sendNowAppliesAndMoveToQueueKeepsTheQueuedAgent() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = agentStore(state, calls: calls, holdingSwitch: gate)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.pendingInputSendNowTapped(Self.sentID))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks.isEmpty)
    await store.receive(.pendingInputsRequested(sessionID: "ses_1"))
    #expect(store.state.sessionAgents == ["ses_1": .init(agent: "plan", over: "build")], "It waits until the server has it")
    open.yield()
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
      $0.refresh?.agentChanged = true
      $0.agentSelection.sync = $0.agentSelection.sync.after(.landed("plan"))
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
    #expect(calls.value.contains("agent ses_1 plan"))

    // A newer pick waits; Move to Queue takes it along.
    await store.send(.agentPicked("build")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "build", over: "plan")] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputMoveToQueueTapped(Self.sentID))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks == [Self.sentID: "build"])
    await store.receive(.pendingInputsRequested(sessionID: "ses_1"))
    await store.skipInFlightEffects()
  }

  /// A draft starts with the Settings default, applied to the session its
  /// first send creates.
  @Test
  func aDraftStartsWithTheDefaultAgent() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    var created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo")
    created.agent = "build"
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"
    state.agentSelection.$defaultAgentID.withLock { $0 = "plan" }
    let calls = LockIsolated<[String]>([])
    let store = agentStore(state, calls: calls)
    store.dependencies.openCodeClient.createSession = { [created] _, _, _ in created }
    #expect(store.state.currentAgentID == "plan")
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.sessionCreated)
    store.exhaustivity = .on
    // The shared pick can't be read here: `agentApplied` follows at once and
    // has cleared it. `aDraftsAgentWaitsOnItsSessionUntilApplied` covers it.
    #expect(store.state.draftAgent == nil)
    await store.receive(.agentApplied(sessionID: "ses_new", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
      $0.refresh?.agentChanged = true
      $0.agentSelection.sync = $0.agentSelection.sync.after(.landed("plan"))
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
    await store.receive(.promptAdmitted(sessionID: "ses_new", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_new plan", "prompt hello steer"])
    #expect(store.state.sessionAgents.isEmpty)
    #expect(store.state.currentAgentID == "plan")
    await store.skipInFlightEffects()
  }

  /// A draft's agent waits on the session it became, through a send still
  /// on its way, until the server has it.
  @Test
  func aDraftsAgentWaitsOnItsSessionUntilApplied() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo", agent: "build")
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"
    state.agentSelection.$defaultAgentID.withLock { $0 = "plan" }
    let calls = LockIsolated<[String]>([])
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = agentStore(state, calls: calls, holdingSwitch: gate)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionCreated(created))
    #expect(store.state.sessionAgents == ["ses_new": .init(agent: "plan", over: "build")])

    await store.send(.sendTapped)
    #expect(store.state.sessionAgents == ["ses_new": .init(agent: "plan", over: "build")])
    #expect(store.state.currentAgentID == "plan")
    #expect(calls.value.isEmpty)

    open.yield()
    await store.receive(.agentApplied(sessionID: "ses_new", "plan"))
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["agent ses_new plan", "prompt hello steer"])
    #expect(store.state.sessionAgents.isEmpty)
    #expect(store.state.currentAgentID == "plan")
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: - Following the server

  func agentRead(_ session: OpenCodeSession, _ agent: String?, isRead: Bool = true) -> SessionFeature.Action {
    var observed = session
    observed.agent = agent
    return .refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: observed, items: [], scope: .page, observedIsRead: isRead))
    )
  }

  private func readingState(_ session: OpenCodeSession, waiting: String? = nil, draft: String = "") -> SessionFeature.State {
    var state = makeState(session: session, draft: draft)
    state.refresh = .init(id: 1, reason: .invalidation)
    if let waiting { state.agentSelection.$sessionAgents.withLock { $0 = [session.id: .init(agent: waiting, over: "build")] } }
    return state
  }

  @Test
  func aWaitingAgentPickEndsWhenAppliedOrSwitchedElsewhere() {
    let pick = SessionAgentChoice(picking: "plan", over: "build")
    #expect(pick.stored == StoredAgentPick(agent: "plan", over: "build"))
    #expect(SessionAgentChoice(stored: pick.stored) == pick)
    #expect(SessionAgentChoice(picking: "build", over: "build") == .server)
    #expect(SessionAgentChoice(stored: nil) == .server)
    #expect(pick.after(.applied("plan")) == .server)
    #expect(
      pick.after(.applied("ask")) == SessionAgentChoice(picking: "plan", over: "ask"),
      "An earlier send's switch leaves a newer pick"
    )
    #expect(pick.after(.observed("build")) == pick)
    #expect(pick.after(.observed(nil)) == pick)
    #expect(pick.after(.observed("plan")) == .server)
    #expect(pick.after(.observed("ask")) == .server)
    #expect(SessionAgentChoice(picking: "plan", over: nil).after(.observed("ask")) == .server)
  }

  /// Picked and sent here, then switched on another client: the composer
  /// follows and the next send doesn't switch it back.
  @Test
  func anAppliedPickGivesWayToALaterSwitchElsewhere() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let session = agentSession("build")
    let store = agentStore(readingState(session, waiting: "plan", draft: "hello"), calls: calls)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentApplied(sessionID: session.id, "plan"))
    #expect(store.state.sessionAgents.isEmpty)
    #expect(store.state.currentAgentID == "plan")

    // The read on its way may predate the switch.
    await store.send(agentRead(session, "build"))
    #expect(store.state.session?.agent == "plan")

    var later = store.state
    later.refresh = .init(id: 1, reason: .invalidation)
    let next = agentStore(later, calls: calls)
    next.exhaustivity = .off(showSkippedAssertions: false)
    await next.send(agentRead(session, "ask"))
    #expect(next.state.currentAgentID == "ask")
    #expect(next.state.sendAgent == nil)
    await next.send(.sendTapped)
    await next.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt hello steer"])
    await next.skipInFlightEffects(strict: false)
  }

  @Test(arguments: [("build", "plan"), ("plan", nil), ("ask", nil)] as [(String, String?)])
  func aReadOfTheServersAgentReconcilesAWaitingPick(observed: String, waiting: String?) async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let session = agentSession("build")
    let store = agentStore(readingState(session, waiting: "plan"), calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(agentRead(session, observed))
    #expect(store.state.session?.agent == observed)
    #expect(store.state.sessionAgents[session.id]?.agent == waiting)
    #expect(store.state.currentAgentID == (waiting ?? observed))
  }

  @Test
  func aCopyTheRefreshDidNotReadChangesNoAgent() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let session = agentSession("build")
    let store = agentStore(readingState(session, waiting: "plan"), calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(agentRead(session, "ask", isRead: false))
    #expect(store.state.session?.agent == "build")
    #expect(store.state.sendAgent == "plan")
  }

  @Test
  func homesSnapshotReconcilesAWaitingPick() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    var session = agentSession("build")
    var state = readingState(session, waiting: "plan")
    state.refresh = nil
    state.streamIsHealthy = true
    let store = agentStore(state, calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    session.agent = "ask"
    await store.send(.sessionSnapshotUpdated(session))
    #expect(store.state.sessionAgents.isEmpty)
    #expect(store.state.currentAgentID == "ask")
  }

  /// A pick whose switch landed while the session was closed.
  @Test
  func aSavedPickTheSessionAlreadyHasIsDropped() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let session = agentSession("plan")
    let store = agentStore(readingState(session, waiting: "plan"), calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(agentRead(session, "plan"))
    #expect(store.state.sessionAgents.isEmpty)
  }

  @Test
  func pickingTheSessionsOwnAgentAgainLeavesNothingWaiting() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let store = agentStore(makeState(session: agentSession("build")), calls: .init([]))
    await store.send(.agentPicked("plan")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    }
    await store.send(.agentPicked("build")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = [:] }
    }
  }

  // MARK: - Default agent

  @Test
  func aDefaultAgentTheProjectLacksIsLeftToTheServer() {
    #expect(DefaultAgentChoice(saved: "", available: Self.agents) == .server)
    #expect(DefaultAgentChoice(saved: "plan", available: Self.agents) == .saved("plan"))
    #expect(DefaultAgentChoice(saved: "reviewer", available: Self.agents) == .server)
    #expect(DefaultAgentChoice(saved: "reviewer", available: []) == .saved("reviewer"), "Not listed yet")
  }

  @Test
  func aDraftSendsNoDefaultAgentItsProjectLacks() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/work/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/work/demo")
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"
    state.agentSelection.$defaultAgentID.withLock { $0 = "reviewer" }
    let calls = LockIsolated<[String]>([])
    let store = agentStore(state, calls: calls)
    store.dependencies.openCodeClient.createSession = { _, _, _ in created }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentsResponse(.success(Self.agents)))
    #expect(store.state.currentAgentID == "build")
    #expect(store.state.sendAgent == nil)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt hello steer"])
    #expect(store.state.sessionAgents.isEmpty)
    #expect(store.state.defaultAgentID == "reviewer", "Other projects may still have it")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aMissingDefaultAgentStartsOnTheServerDefaultsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    @Shared(.defaultAgentID) var defaultAgentID
    $defaultAgentID.withLock { $0 = "reviewer" }
    let store = await modelDraftStore(agents: Self.modelAgents)
    #expect(store.state.currentModel == Self.flash.ref(variant: "max"))
  }

  private static let zen = OpenCodeModel(modelID: "big-pickle", providerID: "opencode", name: "Big Pickle")
  private static let flash = OpenCodeModel(modelID: "flash", providerID: "opencode", name: "Flash", variants: ["high", "max"])
  private static let opus = OpenCodeModel(modelID: "opus", providerID: "opencode", name: "Opus")
  private static let mini = OpenCodeModel(modelID: "mini", providerID: "opencode", name: "Mini")
  private static let modelCatalog = OpenCodeModelCatalog(models: [zen, flash, opus, mini], defaultModel: zen)
  private static let modelAgents = [
    OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary", model: flash.ref(variant: "max")),
    OpenCodeAutocompleteAgent(id: "plan", name: "plan", mode: "primary", model: opus.ref),
    OpenCodeAutocompleteAgent(id: "ask", name: "ask", mode: "primary"),
  ]

  /// A draft that has read `modelCatalog`, with `agents` listed.
  private func modelDraftStore(agents: [OpenCodeAutocompleteAgent], levels: [String: String] = [:]) async -> TestStoreOf<SessionFeature> {
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.$modelVariants.withLock { $0 = levels }
    let store = agentStore(state, calls: .init([]))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentsResponse(.success(agents)))
    await store.send(.modelsResponse(.success(Self.modelCatalog)))
    return store
  }

  /// A session on Build and Mini that has read `modelCatalog` and its agents.
  private func modelSessionStore(calls: LockIsolated<[String]>, parentID: String? = nil) async -> TestStoreOf<SessionFeature> {
    var session = agentSession()
    session.model = Self.mini.ref
    session.parentID = parentID
    let store = agentStore(makeState(session: session, draft: "hello"), calls: calls)
    store.dependencies.openCodeClient.switchModel = { _, sessionID, model throws(OpenCodeClientError) in
      calls.withValue { $0.append("model \(sessionID) \(model.id)") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentsResponse(.success(Self.modelAgents)))
    await store.send(.modelsResponse(.success(Self.modelCatalog)))
    return store
  }

  private func resetModelKeys() {
    resetAgentKeys()
    @Shared(.modelVariants) var modelVariants
    @Shared(.recentModelIDs) var recentModelIDs
    $modelVariants.withLock { $0 = [:] }
    $recentModelIDs.withLock { $0 = [] }
  }

  @Test
  func anAgentsModelIsDecoded() throws {
    let json = #"{"id":"plan","mode":"primary","hidden":false,"model":{"id":"opus","providerID":"opencode","variant":"high"}}"#
    let agent = try JSONDecoder().decode(OpenCodeAutocompleteAgent.self, from: Data(json.utf8))
    #expect(agent.model == OpenCodeModelRef(id: "opus", providerID: "opencode", variant: "high"))
    let unreadable = #"{"id":"plan","mode":"primary","hidden":false,"model":"opencode/opus"}"#
    #expect(try JSONDecoder().decode(OpenCodeAutocompleteAgent.self, from: Data(unreadable.utf8)).model == nil)
  }

  /// The last session's model carries over to another agent's draft only when
  /// it isn't the model that session's own agent is set to.
  @Test
  func anAgentsModelDoesNotCarryOverFromTheLastSession() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    for (used, expected) in [(Self.opus.ref, Self.zen.ref), (Self.mini.ref, Self.mini.ref)] {
      var last = testSession(id: "ses_last", title: "Last", directory: "/tmp/demo")
      last.model = used
      var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [project], sessions: [last], activeSessionIDs: []))
      _ = HomeFeature().reduceSessionDetail(into: &home, action: .agentApplied(sessionID: "ses_last", "plan"))
      let store = TestStore(initialState: home.makeDraft()) { SessionFeature() }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.modelsResponse(.success(Self.modelCatalog)))
      await store.send(.agentsResponse(.success(Self.modelAgents)))
      await store.send(.agentPicked("ask"))
      #expect(store.state.currentModel == expected)
      await store.send(.agentPicked("plan"))
      #expect(store.state.currentModel == Self.opus.ref)
    }
  }

  /// A new session starts on its agent's model, whether the agents or the
  /// catalog arrive first.
  @Test
  func aDraftStartsOnItsAgentsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelDraftStore(agents: Self.modelAgents)
    #expect(store.state.currentModel == Self.flash.ref(variant: "max"))

    let catalogFirst = await modelDraftStore(agents: [])
    #expect(catalogFirst.state.currentModel == Self.zen.ref)
    await catalogFirst.send(.agentsResponse(.success(Self.modelAgents)))
    #expect(catalogFirst.state.currentModel == Self.flash.ref(variant: "max"))
  }

  /// The level last picked for the agent's model wins over the agent's own.
  @Test
  func aSavedLevelWinsOverTheAgentsLevel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelDraftStore(agents: Self.modelAgents, levels: [Self.flash.id: "high"])
    #expect(store.state.currentModel == Self.flash.ref(variant: "high"))
  }

  /// An agent's model the server doesn't offer leaves the draft where any
  /// new session starts.
  @Test
  func anAgentsModelTheServerDoesNotOfferFallsBack() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let missing = OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary", model: .init(id: "gone", providerID: "opencode"))
    let store = await modelDraftStore(agents: [missing])
    #expect(store.state.currentModel == Self.zen.ref)
  }

  /// Switching a draft's agent switches its model; a model picked by hand
  /// comes back with its agent.
  @Test
  func switchingADraftsAgentSwitchesItsModelAndKeepsAHandPick() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelDraftStore(agents: Self.modelAgents)
    await store.send(.agentPicked("plan"))
    #expect(store.state.currentModel == Self.opus.ref)
    await store.send(.agentPicked("build"))
    #expect(store.state.currentModel == Self.flash.ref(variant: "max"))
    await store.send(.modelPicked(Self.mini))
    await store.send(.agentPicked("ask"))
    #expect(store.state.currentModel == Self.zen.ref)
    await store.send(.agentPicked("build"))
    #expect(store.state.currentModel == Self.mini.ref)
    await store.send(.modelsResponse(.success(Self.modelCatalog)))
    #expect(store.state.currentModel == Self.mini.ref, "Still a hand pick when the models are read again")
  }

  /// In an open session the model follows the agent too. It waits for the
  /// next send, and switching back leaves nothing waiting.
  @Test
  func switchingAnOpenSessionsAgentSwitchesItsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let store = await modelSessionStore(calls: calls)
    await store.send(.agentPicked("plan"))
    #expect(store.state.currentModel == Self.opus.ref)
    #expect(store.state.pendingModel == Self.opus.ref)
    await store.send(.agentPicked("build"))
    #expect(store.state.currentModel == Self.mini.ref, "What Build was on here, not its configured model")
    #expect(store.state.pendingModel == nil)
    #expect(store.state.sendAgent == nil)

    await store.send(.agentPicked("plan"))
    #expect(calls.value.isEmpty, "Nothing is sent by picking")
    #expect(store.state.recentModelIDs.isEmpty)
    #expect(store.state.modelVariants.isEmpty)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["agent ses_1 plan", "model ses_1 opus", "prompt hello steer"])
    #expect(store.state.pendingModel == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// A model picked by hand in a session comes back with its agent. An agent
  /// with none of its own starts on a recent pick, else the server's default.
  @Test
  func anOpenSessionsHandPickComesBackWithItsAgent() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelSessionStore(calls: .init([]))
    await store.send(.agentPicked("ask"))
    #expect(store.state.currentModel == Self.zen.ref)
    await store.send(.modelPickedWithLevel(Self.flash, "high"))
    await store.send(.agentPicked("plan"))
    #expect(store.state.currentModel == Self.opus.ref)
    await store.send(.agentPicked("ask"))
    #expect(store.state.currentModel == Self.flash.ref(variant: "high"))
    #expect(store.state.pendingModel == Self.flash.ref(variant: "high"))
  }

  /// Models read before Agent Selection was turned on are read again as the
  /// chip appears, for an agent with none of its own.
  @Test
  func turningAgentSelectionOnReadsTheModelsAgain() async {
    defer { resetModelKeys() }
    var state = makeState(session: agentSession())
    state.models = Self.modelCatalog.models
    turnAgentSelectionOn()
    let store = agentStore(state, calls: .init([]))
    let (catalog, agents) = (Self.modelCatalog, Self.modelAgents)
    store.dependencies.openCodeClient.modelCatalog = { _, _ in catalog }
    store.dependencies.openCodeClient.primaryAgents = { _, _ in agents }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.agentsRequested)
    await store.receive(\.modelsResponse.success)
    await store.receive(\.agentsResponse.success)
    await store.send(.agentPicked("ask"))
    #expect(store.state.currentModel == Self.zen.ref)
  }

  /// Leaving a session and coming back keeps each agent's model.
  @Test
  func aRevisitedSessionKeepsEachAgentsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelSessionStore(calls: .init([]))
    await store.send(.agentPicked("plan"))
    var state = makeState(session: agentSession())
    SessionFeature.SwitchSnapshot(store.state)?.restore(into: &state)
    state.pickAgent("build")
    #expect(state.currentModel == Self.mini.ref)
  }

  /// A draft's hand picks go with the session it becomes.
  @Test
  func aDraftsHandPicksGoWithItsSession() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelDraftStore(agents: Self.modelAgents)
    await store.send(.modelPicked(Self.mini))
    await store.send(.agentPicked("plan"))
    await store.send(.sessionCreated(testSession(id: "ses_new", directory: "/tmp/demo")))
    await store.send(.agentPicked("build"))
    #expect(store.state.currentModel == Self.mini.ref)
    await store.skipInFlightEffects(strict: false)
  }

  /// A subagent's own session keeps the model it was given until its agent
  /// is picked, then follows the agent like any other.
  @Test
  func aSubagentsModelFollowsItsAgent() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let store = await modelSessionStore(calls: calls, parentID: "ses_0")
    #expect(store.state.currentModel == Self.mini.ref)
    #expect(store.state.pendingModel == nil)
    await store.send(.agentPicked("plan"))
    #expect(store.state.currentModel == Self.opus.ref)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["agent ses_1 plan", "model ses_1 opus", "prompt hello steer"])
    await store.skipInFlightEffects(strict: false)
  }

  /// Another folder's agents aren't known yet: the last folder's agent's
  /// model doesn't go there.
  @Test
  func movingADraftDropsTheLastFoldersAgentsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let store = await modelDraftStore(agents: Self.modelAgents)
    await store.send(.projectPicked(OpenCodeProject(id: "proj_2", name: "other", directory: "/tmp/other")))
    #expect(store.state.currentModel == Self.zen.ref)
    await store.skipInFlightEffects(strict: false)
  }

  /// Turning Agent Selection off moves an open draft to the model of the
  /// agent it now runs as.
  @Test
  func turningAgentSelectionOffUpdatesAnOpenDraftsModel() async {
    defer { resetModelKeys() }
    turnAgentSelectionOn()
    let draft = await modelDraftStore(agents: Self.modelAgents)
    await draft.send(.agentPicked("plan"))
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    home.sessionDetail = draft.state
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.settings(.agentSelectionChanged(false)))
    #expect(store.state.sessionDetail?.currentModel == Self.flash.ref(variant: "max"))
    await store.skipInFlightEffects(strict: false)
  }

  /// With Agent Selection off a draft still lists agents, and starts on the
  /// model of the server's default agent, which it lists first.
  @Test
  func agentSelectionOffStartsADraftOnTheServersDefaultAgentsModel() async {
    defer { resetModelKeys() }
    @Shared(.defaultAgentID) var defaultAgentID
    $defaultAgentID.withLock { $0 = "build" }
    let store = await modelDraftStore(agents: [])
    let planFirst = [Self.modelAgents[1], Self.modelAgents[0]]
    store.dependencies.openCodeClient.primaryAgents = { _, _ in planFirst }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.success)
    #expect(store.state.currentModel == Self.opus.ref)
  }

  // MARK: - Voice calls

  /// A live call on `state`'s screen whose requests go through the real
  /// voice bridge; their replies never come.
  private func callStore(
    _ state: SessionFeature.State,
    calls: LockIsolated<[String]>,
    refuseAgent: Bool = false
  ) -> TestStoreOf<SessionFeature> {
    var state = state
    var voice = state.session.map { VoiceFeature.State(server: state.server, session: $0) }
      ?? VoiceFeature.State(server: state.server, draftDirectory: "/tmp/project", model: state.currentModel)
    voice.phase = .live
    state.voice = voice
    let store = agentStore(state, calls: calls, refuseAgent: refuseAgent)
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.dependencies.date = .constant(Date(timeIntervalSince1970: 0))
    store.dependencies.voiceWork.submit = VoiceWorkClient.live(VoiceWorkCoordinator()).submit
    store.dependencies.voiceWork.awaitReply = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return nil }
    store.dependencies.voiceCall.completeFunction = { _, output in calls.withValue { $0.append("said \(output)") } }
    store.dependencies.openCodeClient.createSession = { _, _, _ in
      calls.withValue { $0.append("create") }
      return testSession(id: "ses_new")
    }
    store.dependencies.openCodeClient.switchModel = { _, sessionID, model in
      calls.withValue { $0.append("model \(sessionID) \(model.id)") }
    }
    store.dependencies.openCodeClient.moveToBackground = { _, _ in }
    store.dependencies.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in
      calls.withValue { $0.append("prompt \(sessionID)") }
      return "msg_voice"
    }
    return store
  }

  private func request(_ callID: String) -> SessionFeature.Action {
    .voice(.presented(.callEvent(.functionCall(callID: callID, name: "delegate", arguments: .object(["text": .string("Fix the test")])))))
  }

  /// Picked during the call: its next request switches the session to Plan
  /// and Plan's model before its prompt, and the one after switches nothing.
  @Test
  func aCallsRequestAppliesTheWaitingAgentOnce() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession())
    state.primaryAgents = Self.agents
    state.agentSelection.modelPicks["plan"] = Self.opus.ref
    let store = callStore(state, calls: calls)
    await store.send(.agentPicked("plan"))
    #expect(store.state.voice?.pendingAgent == "plan")
    await store.send(request("c1"))
    await store.receive(\.voice.presented.workAdmitted)
    #expect(calls.value == ["agent ses_1 plan", "model ses_1 \(Self.opus.modelID)", "prompt ses_1"])
    #expect(store.state.session?.agent == "plan")
    #expect(store.state.waitingAgent == nil, "The next typed send doesn't switch again")
    #expect(store.state.voice?.pendingAgent == nil)
    await store.send(request("c2"))
    await store.receive(\.voice.presented.workAdmitted)
    #expect(calls.value.suffix(2) == ["prompt ses_1", "prompt ses_1"])
    await store.skipInFlightEffects(strict: false)
  }

  /// The session a draft's call creates runs as the draft's agent.
  @Test(arguments: [false, true])
  func aDraftCallsSessionStartsAsItsAgent(refused: Bool) async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let project = OpenCodeProject(id: "proj", name: "project", directory: "/tmp/project")
    var draft = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    draft.primaryAgents = Self.agents
    draft.agentSelection.modelPicks["plan"] = Self.opus.ref
    let store = callStore(draft, calls: calls, refuseAgent: refused)
    await store.send(.agentPicked("plan"))
    await store.send(request("c1"))
    guard refused else {
      await store.receive(\.voice.presented.workAdmitted)
      #expect(calls.value == ["create", "agent ses_new plan", "model ses_new \(Self.opus.modelID)", "prompt ses_new"])
      #expect(store.state.session?.agent == "plan")
      #expect(store.state.waitingAgent == nil)
      #expect(store.state.voice?.pendingAgent == nil)
      await store.skipInFlightEffects(strict: false)
      return
    }
    await store.receive(\.voice.presented.workFailed)
    #expect(calls.value.contains { $0.contains("Couldn’t switch agent: Agent not found") })
    #expect(!calls.value.contains("prompt ses_new"), "Nothing ran as Build")
    #expect(store.state.session?.id == "ses_new")
    #expect(store.state.waitingAgent == "plan", "It waits for the next send")
    #expect(store.state.voice?.pendingAgent == "plan")
    await store.skipInFlightEffects(strict: false)
  }

  /// A refusal in an open session sends nothing and keeps the pick.
  @Test
  func aRefusedAgentStaysWaitingInAnOpenSession() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let calls = LockIsolated<[String]>([])
    let store = callStore(makeState(session: agentSession()), calls: calls, refuseAgent: true)
    await store.send(.agentPicked("plan"))
    await store.send(request("c1"))
    await store.receive(\.voice.presented.workFailed)
    #expect(!calls.value.contains("prompt ses_1"))
    #expect(store.state.voice?.pendingAgent == "plan")
    await store.skipInFlightEffects(strict: false)
  }

  /// A call that moves takes each session's own pick, and one applied in a
  /// session left behind isn't waiting there on return. Turning Agent
  /// Selection off leaves a call nothing to send.
  @Test
  func aMovedCallTakesEachSessionsOwnAgent() async {
    defer { resetAgentKeys() }
    turnAgentSelectionOn()
    let first = agentSession(id: "ses_1"), second = agentSession(id: "ses_2")
    @Shared(.sessionAgents) var sessionAgents
    $sessionAgents.withLock { $0 = ["ses_1": .init(agent: "plan", over: "build")] }
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    home.transcriptCache = [first.id: [], second.id: []]
    home.sessionDetail = home.makeDetail(for: first, cachedItems: [])
    var voice = VoiceFeature.State(server: testServer, session: first)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    home.sessionDetail?.reconcileInvariants()
    #expect(home.sessionDetail?.voice?.pendingAgent == "plan")
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("ses_2"))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_2")
    #expect(store.state.sessionDetail?.voice?.pendingAgent == nil)
    await store.send(.sessionDetail(.presented(.voice(.presented(.delegate(.agentApplied(sessionID: "ses_1", "plan")))))))
    await store.send(.sessionTapped("ses_1"))
    #expect(store.state.sessionDetail?.session?.agent == "plan")
    #expect(store.state.sessionDetail?.voice?.pendingAgent == nil)
    await store.send(.sessionDetail(.presented(.agentPicked("build"))))
    #expect(store.state.sessionDetail?.voice?.pendingAgent == "build")
    await store.send(.settings(.agentSelectionChanged(false)))
    #expect(store.state.sessionDetail?.voice?.pendingAgent == nil)
    await store.skipInFlightEffects(strict: false)
  }
}
