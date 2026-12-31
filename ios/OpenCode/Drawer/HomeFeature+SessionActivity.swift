import ComposableArchitecture
import Foundation

/// Session Live Activity (Experimental): a send from this phone starts the
/// run's activity while the app is on screen (ActivityKit starts one only
/// then), and Home keeps it current while the app runs. Away, the stream's
/// half minute and one background wait are all it gets: there is no push,
/// so a run still going after that shows its last state until the app
/// runs again.
extension HomeFeature.State {
  /// A run start signal on the followed session. The first acknowledgement
  /// of the send that started this activity belongs to the same run: keep its
  /// generation (and any background wait bound to it) valid. A start for an
  /// already-active run is that run's own; any other start supersedes any
  /// terminal wait or settled preview left by the run before, so a late
  /// answer from the old run can never settle the active one.
  mutating func noteSessionActivityRunStarted(_ sessionID: String, wasActive: Bool) {
    guard sessionActivity?.attributes.sessionID == sessionID else { return }
    if sessionActivity?.awaitsStartAcknowledgement == true {
      sessionActivity?.awaitsStartAcknowledgement = false
      return
    }
    guard !wasActive else { return }
    sessionActivity?.generation &+= 1
    sessionActivity?.awaitsFinalReply = false
    sessionActivity?.settledItems = nil
  }

  /// The followed run reached a terminal/end evidence, so a later start is a
  /// new run rather than the acknowledgement of this send.
  mutating func noteSessionActivityRunEnded(_ sessionID: String) {
    guard sessionActivity?.attributes.sessionID == sessionID else { return }
    sessionActivity?.awaitsStartAcknowledgement = false
  }

  func sessionActivityTitle(for sessionID: String, fallback: String) -> String {
    sessions.first(where: { $0.id == sessionID })?.title.nonEmpty
      ?? (sessionDetail?.session?.id == sessionID ? sessionDetail?.session?.title.nonEmpty : nil)
      ?? fallback
  }

  /// The tracked run as the activity shows it.
  var sessionActivityRun: SessionLiveActivity.Run? {
    guard let tracked = sessionActivity else { return nil }
    let id = tracked.attributes.sessionID
    let detail = sessionDetail?.session?.id == id ? sessionDetail : nil
    let title = sessionActivityTitle(for: id, fallback: tracked.content.title)
    // Over, with all it can show: nothing left to read.
    if tracked.content.phase == .failed || (tracked.content.phase == .done && tracked.content.preview != nil) {
      return SessionLiveActivity.Run(
        title: title, isServerActive: false, isWorking: false, needsInput: false, preview: tracked.content.preview
      )
    }
    let isServerActive = activeSessionIDs.contains(id)
    let waitedIdle = tracked.settledItems != nil
    // Keep waiting while the followed session is off screen, or while its open
    // screen only shows a cached copy and has not read authoritative items.
    let awaitsReply = tracked.awaitsFinalReply && detail?.initialTranscriptIsFresh != true
    let isWorking: Bool = if waitedIdle {
      false
    } else if awaitsReply {
      // Off screen, the run ended and its final reply is being read: don't
      // settle from a possibly partial cached copy before that read resolves.
      true
    } else if let detail {
      // The open screen awaits the reply from the send on.
      detail.isRunning || isServerActive
    } else {
      // Elsewhere, it works until the server has run it and stopped.
      isServerActive || !tracked.sawServerRun
    }
    let needsInput = !waitedIdle && (attentionSessionIDs.contains(id) || detail?.dockRequestID != nil)
    var run = SessionLiveActivity.Run(
      title: title, isServerActive: isServerActive, isWorking: isWorking, needsInput: needsInput, step: tracked.step
    )
    if !isWorking, !needsInput, !awaitsReply, let items = tracked.settledItems ?? detail?.items ?? transcriptCache[id] {
      run.outcome = WorkingRun.outcome(of: items)
      run.preview = SessionLiveActivity.preview(in: items)
    }
    return run
  }

  /// Clears the followed activity and its wait, returning the effect that
  /// removes it from the Lock Screen and Dynamic Island.
  @discardableResult
  mutating func endSessionActivity() -> Effect<HomeFeature.Action> {
    guard sessionActivity != nil else { return .none }
    @Dependency(\.sessionLiveActivity) var sessionLiveActivity
    let client = sessionLiveActivity
    sessionActivity = nil
    return .merge(
      .cancel(id: HomeFeature.CancelID.sessionActivityWait),
      .run { _ in await client.update(nil, nil) }
    )
  }

  /// Ends the followed activity when it belongs to `sessionID`, as on its
  /// confirmed deletion.
  @discardableResult
  mutating func endSessionActivityIfFollowing(_ sessionID: String) -> Effect<HomeFeature.Action> {
    guard sessionActivity?.attributes.sessionID == sessionID else { return .none }
    return endSessionActivity()
  }

  /// Whether a fast stream action can change what the followed run shows.
  /// Settled, only a missing Done preview can still catch up, and only its
  /// own session's items bring it; failed or Done with a preview, stream
  /// traffic changes nothing (a rename comes by the full path).
  func streamMovesSessionActivity(_ action: HomeFeature.Action) -> Bool {
    guard let tracked = sessionActivity else { return false }
    guard tracked.content.phase.isSettled else { return true }
    guard tracked.content.phase == .done, tracked.content.preview == nil else { return false }
    let id = tracked.attributes.sessionID
    switch action {
    case let .serverEvent(.contentBatch(sessionID, _)), let .serverEvent(.messageInvalidated(sessionID)),
         let .transcriptPrefetched(sessionID, _), let .cachedTranscriptRefreshed(sessionID, _):
      return sessionID == id
    case .sessionDetail:
      return sessionDetail?.session?.id == id
    default:
      return true
    }
  }
}

extension HomeFeature {
  /// A followed run ending off screen needs its final reply once for the
  /// Live Activity's done preview; fetch it on demand instead of refreshing
  /// cached sessions on every live event. A cached stop is never trusted on
  /// its own: it may belong to an earlier turn, so the terminal read always
  /// runs once and its answer decides the outcome.
  func refreshSessionActivityPreviewOnRunEnd(
    _ state: inout State,
    sessionID: String
  ) -> Effect<Action> {
    guard let tracked = state.sessionActivity,
          tracked.attributes.sessionID == sessionID,
          tracked.settledItems == nil,
          tracked.content.preview == nil,
          tracked.content.phase != .failed else { return .none }
    state.noteSessionActivityRunEnded(sessionID)
    let offScreen = state.sessionDetail?.session?.id != sessionID
      && state.topDetail?.session?.id != sessionID
    let canRead = state.sessions.contains(where: { $0.id == sessionID })
      && !state.recentlyDeletedIDs.contains(sessionID)
    var cancel: Effect<Action> = .none
    if offScreen, canRead {
      if !tracked.awaitsFinalReply {
        // Any read or stamp from before the end may predate the final items
        // (an execution failure adds its error row then): drop it so the
        // terminal demand reads fresh.
        cancel = invalidateTranscriptForRunEnd(&state, sessionID: sessionID)
      }
      state.sessionActivity?.awaitsFinalReply = true
    }
    // In the background the pending wait owns the run's end and reads its
    // final items; an SSE end must not start a competing GET.
    guard !state.connection.isInBackground else { return cancel }
    let refresh = refreshCachedTranscript(&state, sessionID)
    return .concatenate(cancel, refresh)
  }

  /// Drops any background read or trusted stamp from before the run ended so
  /// the terminal demand cannot adopt or skip past a pre-end result.
  func invalidateTranscriptForRunEnd(_ state: inout State, sessionID: String) -> Effect<Action> {
    var cancel: Effect<Action> = .none
    if let read = state.backgroundTranscriptReads.removeValue(forKey: sessionID) {
      read.cancel()
      cancel = .cancel(id: CancelID.cachedTranscript(sessionID))
    }
    if state.transcriptSlots[sessionID] != nil {
      state.invalidateTranscriptSlot(sessionID)
    }
    return cancel
  }

  /// Whether the followed activity still needs its run's final reply.
  func sessionActivityAwaitsFinalReply(_ state: State, sessionID: String) -> Bool {
    guard let tracked = state.sessionActivity else { return false }
    return tracked.attributes.sessionID == sessionID
      && tracked.awaitsFinalReply
      && tracked.settledItems == nil
      && tracked.content.preview == nil
      && tracked.content.phase != .failed
  }

  /// Resumes a followed run's final-reply read once a foreground load or
  /// reconnect stops holding the connection, if the same activity still needs
  /// that preview.
  func resumeSessionActivityRunEndRead(_ state: inout State) -> Effect<Action> {
    guard state.isConnected,
          !state.isInitialTranscriptInFlight,
          let tracked = state.sessionActivity,
          sessionActivityAwaitsFinalReply(state, sessionID: tracked.attributes.sessionID) else { return .none }
    let sessionID = tracked.attributes.sessionID
    guard state.sessionDetail?.session?.id != sessionID,
          state.topDetail?.session?.id != sessionID else { return .none }
    return refreshCachedTranscript(&state, sessionID)
  }

  /// The same one-shot read when a snapshot (rather than the end event) shows
  /// the followed run stopped.
  func refreshSessionActivityPreviewOnSnapshotEnd(
    _ state: inout State,
    previousActiveSessionIDs: Set<String>
  ) -> Effect<Action> {
    guard let tracked = state.sessionActivity,
          previousActiveSessionIDs.contains(tracked.attributes.sessionID),
          !state.activeSessionIDs.contains(tracked.attributes.sessionID) else { return .none }
    return refreshSessionActivityPreviewOnRunEnd(&state, sessionID: tracked.attributes.sessionID)
  }

  /// An accepted send from the open screen (or the session a draft's send
  /// created) starts following its run, replacing any run before.
  func startSessionActivity(_ state: inout State, sessionID: String) -> Effect<Action> {
    guard experimentalFeatures(.sessionLiveActivity) else { return .none }
    let title = state.sessionActivityTitle(for: sessionID, fallback: "New session")
    let attributes = SessionActivityAttributes(
      serverKey: SessionDirectory.serverKey(for: state.server.persistenceID),
      sessionID: sessionID
    )
    let content = SessionLiveActivity.Content(title: title, phase: .working, startedAt: now)
    let generation = state.sessionActivity.map { $0.generation &+ 1 } ?? 0
    state.sessionActivity = SessionLiveActivity.Tracked(
      attributes: attributes,
      content: content,
      generation: generation,
      awaitsStartAcknowledgement: true
    )
    let sessionLiveActivity = sessionLiveActivity
    return .merge(
      .cancel(id: CancelID.sessionActivityWait),
      .run { _ in await sessionLiveActivity.update(content, attributes) }
    )
  }

  /// The run's steps come from its live events, wherever the session is.
  func noteSessionActivityStep(_ state: inout State, sessionID: String, events: [OpenCodeLiveContentEvent]) {
    guard state.sessionActivity?.attributes.sessionID == sessionID,
          let step = SessionLiveActivity.step(after: events),
          state.sessionActivity?.step != step else { return }
    state.sessionActivity?.step = step
  }

  /// Leaving with the run still going: one long poll for its end inside the
  /// background time the system gives, then a read for its reply.
  func waitToSettleSessionActivity(_ state: State) -> Effect<Action> {
    guard experimentalFeatures(.sessionLiveActivity), let tracked = state.sessionActivity,
          !tracked.content.phase.isSettled, tracked.settledItems == nil
    else { return .none }
    let server = state.server
    let sessionID = tracked.attributes.sessionID
    let generation = tracked.generation
    let openCodeClient = openCodeClient
    let backgroundTask = backgroundTask
    let clock = clock
    return .run { send in
      let end = await backgroundTask.begin("Session activity")
      defer { end() }
      let idle = await withTaskGroup(of: Bool.self) { group in
        group.addTask { (try? await openCodeClient.waitForIdle(server, sessionID)) != nil }
        group.addTask {
          try? await clock.sleep(for: SessionLiveActivity.backgroundWait)
          return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
      }
      guard idle, !Task.isCancelled,
            let items = try? await openCodeClient.transcript(server, sessionID, SessionLiveActivity.settledReadLimit)
      else { return }
      await send(.sessionActivitySettled(sessionID: sessionID, generation: generation, items: items))
    }
    .cancellable(id: CancelID.sessionActivityWait, cancelInFlight: true)
  }

  /// Idle before the server ran it means the send hadn't started its run
  /// yet: not an end.
  func noteSessionActivitySettled(
    _ state: inout State,
    sessionID: String,
    generation: UInt64,
    items: [OpenCodeTranscriptItem]
  ) {
    guard let tracked = state.sessionActivity,
          tracked.attributes.sessionID == sessionID,
          tracked.generation == generation,
          tracked.sawServerRun else { return }
    state.sessionActivity?.settledItems = items
    state.sessionActivity?.awaitsFinalReply = false
    state.sessionActivity?.awaitsStartAcknowledgement = false
  }

  /// A trusted terminal transcript read settles the followed run's activity
  /// from the fetched items directly, never from a cache that may have just
  /// evicted them. A session that is active now belongs to a newer run, so a
  /// stale answer can never settle it.
  func settleSessionActivityPreview(
    _ state: inout State,
    sessionID: String,
    items: [OpenCodeTranscriptItem]
  ) {
    guard let tracked = state.sessionActivity,
          tracked.attributes.sessionID == sessionID,
          sessionActivityAwaitsFinalReply(state, sessionID: sessionID),
          !state.activeSessionIDs.contains(sessionID) else { return }
    state.sessionActivity?.settledItems = items
    state.sessionActivity?.awaitsFinalReply = false
    state.sessionActivity?.awaitsStartAcknowledgement = false
  }

  /// The experiment switched off: the activity goes, and with it the
  /// tracking and any background wait.
  func stopSessionActivity(_ state: inout State) -> Effect<Action> {
    state.endSessionActivity()
  }

  /// Pushed only when what it shows changes.
  func syncSessionActivity(_ state: inout State) -> Effect<Action> {
    guard var tracked = state.sessionActivity else { return .none }
    guard experimentalFeatures(.sessionLiveActivity) else { return stopSessionActivity(&state) }
    let run = state.sessionActivityRun
    if run?.isServerActive == true { tracked.sawServerRun = true }
    guard let content = SessionLiveActivity.content(for: run, previous: tracked.content) else {
      return stopSessionActivity(&state)
    }
    let changed = content != tracked.content
    tracked.content = content
    if content.phase.isSettled {
      tracked.awaitsFinalReply = false
      tracked.awaitsStartAcknowledgement = false
    }
    if state.sessionActivity != tracked { state.sessionActivity = tracked }
    guard changed else { return .none }
    let attributes = tracked.attributes
    let sessionLiveActivity = sessionLiveActivity
    return .run { _ in await sessionLiveActivity.update(content, attributes) }
  }
}
