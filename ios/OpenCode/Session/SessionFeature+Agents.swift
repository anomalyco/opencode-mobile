import ComposableArchitecture
import Foundation

/// A waiting agent pick as `sessionAgents` saves it. Read through
/// `SessionAgentChoice(stored:)`.
nonisolated struct StoredAgentPick: Equatable, Codable, Sendable {
  var agent: String
  /// The agent the session ran as when `agent` was picked; nil when it had none.
  var over: String? = nil
}

/// A session's agent as the composer holds it: the one the server runs it
/// as, or a pick still waiting for the next send.
nonisolated enum SessionAgentChoice: Equatable, Sendable {
  case server
  case waiting(Pick)

  /// A pick of another agent than the one the session ran as.
  struct Pick: Equatable, Sendable {
    let agent: String
    /// The agent it was picked over; nil when the session had none.
    let over: String?

    fileprivate init?(_ agent: String, over: String?) {
      let over = over?.isEmpty == false ? over : nil
      guard !agent.isEmpty, agent != over else { return nil }
      self.agent = agent
      self.over = over
    }
  }

  enum Event: Equatable, Sendable {
    /// This phone switched the session to an agent.
    case applied(String)
    /// The server reports an agent. `inFlight` are switches this phone
    /// asked for and hasn't heard back from.
    case observed(String?, inFlight: [String] = [])
  }

  /// A pick read back from storage.
  init(stored: StoredAgentPick?) {
    self = stored.flatMap { Pick($0.agent, over: $0.over) }.map(Self.waiting) ?? .server
  }

  /// Picking the agent the session already runs as leaves nothing waiting.
  init(picking agent: String?, over current: String?) {
    self = agent.flatMap { Pick($0, over: current) }.map(Self.waiting) ?? .server
  }

  var waiting: String? {
    switch self {
    case .server: nil
    case let .waiting(pick): pick.agent
    }
  }

  var stored: StoredAgentPick? {
    switch self {
    case .server: nil
    case let .waiting(pick): StoredAgentPick(agent: pick.agent, over: pick.over)
    }
  }

  /// A pick waits until the server has it. A switch made elsewhere replaces
  /// it too; an earlier send's switch leaves a newer pick waiting over it.
  func after(_ event: Event) -> SessionAgentChoice {
    guard case let .waiting(pick) = self else { return .server }
    switch event {
    case let .applied(agent):
      return SessionAgentChoice(picking: pick.agent, over: agent)
    case let .observed(agent, inFlight):
      // The server never unsets an agent.
      guard let agent, agent != pick.over else { return self }
      return inFlight.contains(agent) ? SessionAgentChoice(picking: pick.agent, over: agent) : .server
    }
  }
}

/// The agent switches this phone made in the session on screen, which the
/// server may report before their answers arrive and Home's list after.
nonisolated struct SessionAgentSync: Equatable, Sendable {
  enum Snapshots: Equatable, Sendable {
    case trusted
    /// A switch made here landed, and a list Home read before it may follow:
    /// another agent in one waits for a read of the session.
    case unverified
  }

  enum Event: Equatable, Sendable {
    case started(String)
    case landed(String)
    case observed(String)
  }

  /// Switches asked for whose outcome isn't known, oldest first. A failed
  /// send's stays: its switch may have landed all the same.
  private(set) var inFlight: [String] = []
  private(set) var snapshots = Snapshots.trusted

  func after(_ event: Event) -> SessionAgentSync {
    var next = self
    switch event {
    case let .started(agent):
      if inFlight.last != agent { next.inFlight.append(agent) }
    case let .landed(agent):
      next.settle(agent)
      next.snapshots = .unverified
    case let .observed(agent):
      guard inFlight.contains(agent) else { return self }
      next.settle(agent)
      next.snapshots = .unverified
    }
    return next
  }

  private mutating func settle(_ agent: String) {
    guard let index = inFlight.firstIndex(of: agent) else { return }
    inFlight.removeFirst(index + 1)
  }
}

/// The agent Settings starts new sessions with, in one project.
nonisolated enum DefaultAgentChoice: Equatable, Sendable {
  /// The server chooses.
  case server
  case saved(String)

  /// A saved agent the project's listed agents lack is left to the server,
  /// which would fail the run. Until they're listed it stands.
  init(saved: String, available: [OpenCodeAutocompleteAgent]) {
    if saved.isEmpty || (!available.isEmpty && !available.contains { $0.id == saved }) {
      self = .server
    } else {
      self = .saved(saved)
    }
  }

  var id: String? {
    switch self {
    case .server: nil
    case let .saved(agent): agent
    }
  }
}

/// Agent Selection (`agentSelection`, OC-511): the composer's
/// agent menu. A pick waits per session (`sessionAgents`) and, like
/// a model pick, is applied (`POST …/agent`) just before the next send; a draft
/// starts with its pick, else the Settings default (`defaultAgentID`).
extension SessionFeature {
  /// Agent Selection's part of the session's state.
  struct AgentSelectionState: Equatable, Sendable {
    /// The server's primary agents, as last listed.
    var primaryAgents: [OpenCodeAutocompleteAgent] = []
    /// The agent a draft starts with, when picked before its first send.
    var draftAgent: String?
    /// The agent each queued send was sent with, applied when its message
    /// starts or Send Now makes it a steer (as `queuedPicks`).
    var queuedPicks: [String: String] = [:]
    var queuedPickDue: String?
    /// The folder `primaryAgents` were listed from: the chip mounting again
    /// (each time the composer expands) asks only for another folder's.
    var listedDirectory: ListedDirectory?
    /// The models last read: what an agent with none of its own starts on
    /// (`newSessionModel`).
    var catalog: OpenCodeModelCatalog?
    /// The agent the last session ran as; nil is the server's default.
    var lastSessionAgent: String?
    /// The model each agent left here goes back to (agent ID → model): a
    /// draft's only when picked by hand, a session's always.
    var modelPicks: [String: OpenCodeModelRef] = [:]
    /// The switches this phone made in the session on screen.
    var sync = SessionAgentSync()
    @Shared(.agentSelection) var isEnabled
    @Shared(.sessionAgents) var sessionAgents: [String: StoredAgentPick] = [:]
    @Shared(.defaultAgentID) var defaultAgentID = ""
    @Shared(.knownPrimaryAgents) var knownPrimaryAgents: [OpenCodeAutocompleteAgent] = []
  }

  struct ListedDirectory: Equatable, Sendable {
    var directory: String?
  }

  /// Tries for the agents list: the first, then retries after 1 s and 2 s.
  nonisolated static let agentsAttempts = 3

  func reduceAgents(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .agentsRequested:
      // A draft's model follows the agent it runs as, chip or not.
      guard state.agentSelection.isEnabled || state.session == nil else { return .none }
      let directory = state.effectiveDirectory
      // Models read while the chip was off are read again for its picks.
      let models = state.agentSelection.isEnabled && state.agentSelection.catalog == nil && !state.models.isEmpty ? reloadModels(&state) : .none
      // Already listed for this folder: the chip shows that list.
      if !state.primaryAgents.isEmpty, state.agentSelection.listedDirectory == ListedDirectory(directory: directory) {
        return models
      }
      let server = state.server
      let clock = clock
      return .merge(models, .run { send in
        // The chip asks once, when it mounts: a dropped request would leave
        // the menu on "Loading Agents…" until the app restarts, so a failure
        // retries a few times before giving up.
        var attempt = 0
        while true {
          do throws(OpenCodeClientError) {
            await send(.agentsResponse(.success(try await openCodeClient.primaryAgents(server, directory))))
            return
          } catch {
            attempt += 1
            guard attempt < Self.agentsAttempts, !Task.isCancelled else {
              await send(.agentsResponse(.failure(error)))
              return
            }
            try? await clock.sleep(for: .seconds(1 << (attempt - 1)))
          }
        }
      }
      .cancellable(id: CancelID.agents, cancelInFlight: true))

    case let .agentsResponse(.success(agents)):
      // A momentarily empty answer never replaces a list already shown.
      guard !agents.isEmpty || state.primaryAgents.isEmpty else { return .none }
      if state.primaryAgents != agents { state.primaryAgents = agents }
      let listed = ListedDirectory(directory: state.effectiveDirectory)
      if !agents.isEmpty, state.agentSelection.listedDirectory != listed { state.agentSelection.listedDirectory = listed }
      if !agents.isEmpty, state.knownPrimaryAgents != agents {
        state.agentSelection.$knownPrimaryAgents.withLock { $0 = agents }
      }
      state.chooseDraftModel()
      return .none

    case let .agentsResponse(.failure(error)):
      AppLog.network.notice("Couldn’t load agents: \(error.logSummary)")
      return .none

    case let .agentPicked(id):
      guard id != state.currentAgentID else { return .none }
      haptics.play(.selection)
      state.pickAgent(id)
      return .none

    case let .agentApplied(sessionID, agent):
      state.agentApplied(agent, sessionID: sessionID)
      return .none

    default:
      return .none
    }
  }

  /// A queued send's message started with its agent still waiting.
  func applyDueAgentPick(_ state: inout State) -> Effect<Action> {
    guard let agent = state.queuedAgentPickDue else { return .none }
    state.queuedAgentPickDue = nil
    guard let session = state.session else { return .none }
    return applyQueuedAgentPick(agent, sessionID: session.id, in: &state)
  }

  /// Applies a queued send's agent once its message starts or becomes a
  /// steer. A refusal leaves the pick waiting, so the next send applies it
  /// (and fails, saying why, if it's still refused).
  func applyQueuedAgentPick(_ agent: String, sessionID: String, in state: inout State) -> Effect<Action> {
    state.startAgentSwitch(agent)
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        try await openCodeClient.switchAgent(server, sessionID, agent)
        await send(.agentApplied(sessionID: sessionID, agent))
      } catch {
        AppLog.send.notice("Queued agent pick not applied: \(OpenCodeClient.logDescription(error))")
      }
    }
  }

  /// A draft's pick (or the default it started with) waits on its session.
  func adoptDraftAgent(_ session: OpenCodeSession, in state: inout State) {
    let picked = state.chosenDraftAgent
    state.draftAgent = nil
    guard state.agentSelection.isEnabled, let picked else { return }
    state.setAgentChoice(SessionAgentChoice(picking: picked, over: session.agent), sessionID: session.id)
  }
}

extension SessionFeature.State {
  var primaryAgents: [OpenCodeAutocompleteAgent] {
    get { agentSelection.primaryAgents }
    set { agentSelection.primaryAgents = newValue }
  }
  var draftAgent: String? {
    get { agentSelection.draftAgent }
    set { agentSelection.draftAgent = newValue }
  }
  var queuedAgentPicks: [String: String] {
    get { agentSelection.queuedPicks }
    set { agentSelection.queuedPicks = newValue }
  }
  var queuedAgentPickDue: String? {
    get { agentSelection.queuedPickDue }
    set { agentSelection.queuedPickDue = newValue }
  }
  var sessionAgents: [String: StoredAgentPick] { agentSelection.sessionAgents }
  var defaultAgentID: String { agentSelection.defaultAgentID }
  var knownPrimaryAgents: [OpenCodeAutocompleteAgent] { agentSelection.knownPrimaryAgents }

  /// The session's pick, unless the agent it's known to run as replaced it.
  var agentChoice: SessionAgentChoice {
    guard let session, let stored = sessionAgents[session.id] else { return .server }
    return SessionAgentChoice(stored: stored).after(.observed(session.agent, inFlight: agentSelection.sync.inFlight))
  }

  /// A switch to `agent` is on its way to the server.
  mutating func startAgentSwitch(_ agent: String) {
    syncAgents(.started(agent))
  }

  private mutating func syncAgents(_ event: SessionAgentSync.Event) {
    let next = agentSelection.sync.after(event)
    if next != agentSelection.sync { agentSelection.sync = next }
  }

  /// The server has `agent` for `sessionID`: a pick it matches no longer
  /// waits, so the composer follows later switches made elsewhere.
  mutating func agentApplied(_ agent: String, sessionID: String) {
    if let index = familySessions.firstIndex(where: { $0.id == sessionID }), familySessions[index].agent != agent {
      familySessions[index].agent = agent
    }
    if session?.id == sessionID {
      if session?.agent != agent { session?.agent = agent }
      refresh?.agentChanged = true
      syncAgents(.landed(agent))
    }
    reconcileAgentChoice(.applied(agent), sessionID: sessionID)
    // A call on a family member off screen holds its own copy.
    if voice?.target.sessionID == sessionID, voice?.pendingAgent == agent { voice?.pendingAgent = nil }
  }

  /// Reconciles the waiting pick with the agent the server reports for
  /// `observed`, before it replaces the session shown. Returns `observed`
  /// with the agent to keep.
  mutating func adoptServerAgent(_ observed: OpenCodeSession) -> OpenCodeSession {
    guard let current = session, current.id == observed.id else { return observed }
    let inFlight = agentSelection.sync.inFlight
    reconcileAgentChoice(.observed(observed.agent, inFlight: inFlight), sessionID: current.id)
    if let agent = observed.agent, agent != current.agent, inFlight.contains(agent) {
      syncAgents(.observed(agent))
      refresh?.agentChanged = true
    }
    // Switching to the agent a session already ran as stores nothing on the
    // server, so the one applied here stays.
    var kept = observed
    if kept.agent == nil { kept.agent = current.agent }
    return kept
  }

  /// `adoptServerAgent` for Home's list, which may have been read before a
  /// switch made here. `needsRead`: only a read of the session can say.
  mutating func adoptSnapshotAgent(_ snapshot: OpenCodeSession) -> (session: OpenCodeSession, needsRead: Bool) {
    guard let current = session, current.id == snapshot.id,
          let agent = snapshot.agent, agent != current.agent,
          agentSelection.sync.snapshots == .unverified else {
      return (adoptServerAgent(snapshot), false)
    }
    var kept = snapshot
    kept.agent = current.agent
    return (kept, true)
  }

  /// A session a call created couldn't take `agent`: it waits there.
  mutating func keepAgentWaiting(_ agent: String, sessionID: String) {
    guard SessionAgentChoice(stored: sessionAgents[sessionID]).waiting != agent else { return }
    let known = session?.id == sessionID ? session : familySessions.first { $0.id == sessionID }
    setAgentChoice(SessionAgentChoice(picking: agent, over: known?.agent), sessionID: sessionID)
  }

  private mutating func reconcileAgentChoice(_ event: SessionAgentChoice.Event, sessionID: String) {
    guard let stored = sessionAgents[sessionID] else { return }
    setAgentChoice(SessionAgentChoice(stored: stored).after(event), sessionID: sessionID)
  }

  mutating func setAgentChoice(_ choice: SessionAgentChoice, sessionID: String) {
    let stored = choice.stored
    guard sessionAgents[sessionID] != stored else { return }
    agentSelection.$sessionAgents.withLock { $0[sessionID] = stored }
  }

  /// The agent a draft was given: its pick, else the Settings default.
  var chosenDraftAgent: String? {
    draftAgent ?? DefaultAgentChoice(saved: defaultAgentID, available: primaryAgents).id
  }

  /// The agent the composer shows: this session's pick, else the agent the
  /// server reports for it; a draft's pick, else the Settings default.
  var currentAgentID: String? {
    if let session {
      return agentChoice.waiting ?? session.agent ?? primaryAgents.first?.id
    }
    return chosenDraftAgent ?? primaryAgents.first?.id
  }

  var currentAgentName: String {
    let id = currentAgentID
    return primaryAgents.first { $0.id == id }?.displayName
      ?? AgentDisplayName.of(id)
      ?? "Agent"
  }

  /// The agent the next send runs as. With Agent Selection off a draft sends
  /// none, so it's the server's default, which the server lists first.
  private var modelAgent: OpenCodeAutocompleteAgent? {
    guard agentSelection.isEnabled else { return primaryAgents.first }
    let id = currentAgentID
    return primaryAgents.first { $0.id == id }
  }

  /// The agent's model until a hand pick: its own while the server offers
  /// it, else the one any new session starts on.
  private var agentDefaultModel: OpenCodeModelRef? {
    let last = session == nil && !lastSessionUsedItsAgentsModel ? lastSessionModel : nil
    return models.offered(modelAgent?.model, levels: modelVariants)
      ?? agentSelection.catalog?.newSessionModel(levels: modelVariants, recents: recentModelIDs, lastSession: last)
  }

  /// The last session was on the model its own agent is set to, which says
  /// nothing about what another agent should start on.
  private var lastSessionUsedItsAgentsModel: Bool {
    let id = agentSelection.lastSessionAgent ?? primaryAgents.first?.id
    guard let model = primaryAgents.first(where: { $0.id == id })?.model else { return false }
    return model.id == lastSessionModel?.id && model.providerID == lastSessionModel?.providerID
  }

  /// Chooses a draft's model again as its agents or models arrive, unless
  /// one was picked by hand.
  mutating func chooseDraftModel() {
    guard session == nil, currentModel == automaticModel else { return }
    let model = agentDefaultModel
    if currentModel != model { currentModel = model }
    if automaticModel != model { automaticModel = model }
  }

  /// The model follows the agent, as on desktop: the last agent's is kept for
  /// it, and the new agent's comes back while the server offers it. In a
  /// session it waits for the next send, as a hand pick does.
  mutating func pickAgent(_ id: String) {
    if let previous = currentAgentID {
      agentSelection.modelPicks[previous] = session == nil && currentModel == automaticModel ? nil : currentModel
    }
    guard let session else {
      draftAgent = id
      automaticModel = agentDefaultModel
      currentModel = agentSelection.modelPicks[id] ?? automaticModel
      return
    }
    let kept = agentSelection.modelPicks[id].flatMap { models.isEmpty || SessionFeature.catalog(models, offers: $0) ? $0 : nil }
    setAgentChoice(SessionAgentChoice(picking: id, over: session.agent), sessionID: session.id)
    guard let model = kept ?? agentDefaultModel else { return }
    currentModel = model
    pendingModel = model == session.model ? nil : model
  }

  /// The agent a send applies first, or nil when the session already has it.
  var sendAgent: String? {
    session == nil ? chosenDraftAgent : agentChoice.waiting
  }

  /// The pick a send or a call's request would apply now, while Agent
  /// Selection is on.
  var waitingAgent: String? { agentSelection.isEnabled ? sendAgent : nil }
}
