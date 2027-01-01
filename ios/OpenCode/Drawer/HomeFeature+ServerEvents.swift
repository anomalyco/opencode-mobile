import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceServerEvent(into state: inout State, event: OpenCodeServerEvent) -> Effect<Action> {
    switch event {
    case let .sessionViewChanged(sessionID, idle):
      // The event carries the watermark, so unread updates in place rather
      // than refetching the list on every view (which also cancelled the
      // snapshot in flight). `OpenCodeClient` consumes the SSE echo of this
      // device's own `POST /view`, so an event here means another client read
      // the session.
      var becameRead = true
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }) {
        let next = max(state.sessions[index].viewedMilliseconds ?? 0, idle)
        if state.sessions[index].viewedMilliseconds != next { state.sessions[index].viewedMilliseconds = next }
        if let sessionIdle = state.sessions[index].idleMilliseconds {
          becameRead = idle >= sessionIdle
        }
      }
      if becameRead, state.sessionDetail?.session?.id == sessionID {
        state.sessionDetail?.awaitsInitialViewReceipt = false
      }
      let key = state.sessionKey(sessionID)
      if state.manuallyUnreadSessionKeys.contains(key) {
        state.$manuallyUnreadSessionKeys.withLock { _ = $0.remove(key) }
      }
      if becameRead {
        state.clearUnseenBaseline(for: sessionID)
      }
      return .none

    case .connected:
      // A new stream may have missed events; its snapshot is the truth.
      state.noteStreamEpochChanged()
      state.runChangesDuringRefresh = [:]
      state.jobsRefreshGate.reset()
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
      @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
      if supportByServer[state.server.persistenceID] != nil {
        $supportByServer.withLock { $0.removeValue(forKey: state.server.persistenceID) }
      }
      // It may have been set up, updated or come back since: what Voice
      // Provider knew of it, and anything still being asked, no longer counts.
      VoiceModelsCache.invalidate(serverID: state.server.persistenceID)
      if state.sessionDetail?.voice?.serverVoiceSupport != nil,
         state.sessionDetail?.voice?.serverVoiceSupport != .unknown {
        state.sessionDetail?.voice?.serverVoiceSupport = .unknown
      }
      let voiceReconnect: Effect<Action> = state.sessionDetail?.voice?.hasActiveSessionDelegatorTurn == true
        ? .send(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorStreamReconnected)))))
        : .none
      return .merge(.cancel(id: CancelID.runningJobs), familyAndListRefresh(&state), voiceReconnect)

    case let .sessionCreated(sessionID, parentID):
      guard let parentID else { return familyAndListRefresh(&state) }
      // A subagent: the root list is unchanged, and its parent never changes.
      if state.activeSessionParents[sessionID] != parentID {
        state.activeSessionParents[sessionID] = parentID
      }
      let parents = state.knownParents
      state.invalidateSnapshotFamilyReads { $0.family.contains { $0.id == parentID } }
      let rereadDetail: Bool
      if let detail = state.sessionDetail {
        rereadDetail = detail.session == nil
          || detail.familySessions.contains(where: { $0.id == parentID })
          || Self.joinsUnlisted(detail, sessionID, parents: parents)
          || !state.isAttributed(parentID, parents: parents)
      } else {
        rereadDetail = false
      }
      if rereadDetail, state.sessionDetail?.familyReadAt != nil {
        state.sessionDetail?.familyReadAt = nil
      }
      for id in state.subagentStack.ids {
        if let screen = state.subagentStack[id: id],
           screen.familySessions.contains(where: { $0.id == parentID })
             || Self.joinsUnlisted(screen, sessionID, parents: parents) {
          state.subagentStack[id: id]?.familyReadAt = nil
        }
      }
      return .merge(
        rereadDetail ? .send(.sessionDetail(.presented(.familyRefreshRequested))) : .none,
        forwardToSubagentFamilies(state, member: parentID, .familyRefreshRequested)
      )

    case let .contentBatch(sessionID, events):
      noteSessionActivityStep(&state, sessionID: sessionID, events: events)
      // Like the TUI's subagent footer, a new step means the session runs,
      // even when its start came before this stream connected. (An open
      // session's screen reads the batch itself.) A start supersedes an old
      // terminal demand before stale-read cleanup decides what to keep.
      let started: Effect<Action>
      if !state.activeSessionIDs.contains(sessionID),
         events.contains(where: { if case .stepStarted = $0 { true } else { false } }) {
        started = noteRunStarted(&state, sessionID: sessionID)
      } else {
        started = .none
      }
      // A cached session's copy follows its live events by marking dirty only;
      // an uncached speculative read predates the live event and is dropped,
      // while a followed run's terminal read stays dirty and on the wire.
      state.markTranscriptDirty(sessionID)
      let refresh = cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      return .merge(
        started,
        notifyVoiceContentBatch(state, sessionID: sessionID, events: events),
        refresh
      )

    case let .messageInvalidated(sessionID):
      // A cached copy off screen is stale until its next demand read.
      state.markTranscriptDirty(sessionID)
      return .merge(
        cancelUncachedBackgroundRead(&state, sessionID: sessionID),
        forwardToSession(state, sessionID: sessionID, .messageInvalidated(sessionID: sessionID))
      )

    case let .revertChanged(sessionID, messageID, committed):
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[index].revertMessageID != messageID {
        state.sessions[index].revertMessageID = messageID
      }
      if let snapshot = state.sessionSnapshots[sessionID], snapshot.session.revertMessageID != messageID {
        state.sessionSnapshots[sessionID]?.session.revertMessageID = messageID
      }
      state.markTranscriptDirty(sessionID)
      let cancelStale = cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      guard state.sessionDetail?.session?.id == sessionID else { return cancelStale }
      return .merge(
        cancelStale,
        .send(.sessionDetail(.presented(.revertChanged(sessionID: sessionID, messageID: messageID, committed: committed))))
      )

    case let .inputQueueChanged(sessionID, inputID):
      // A send of this phone's delivered while its session was off screen
      // shows as sent when the session opens.
      let cancelStale: Effect<Action>
      if let inputID {
        promptOutbox.markDelivered(inputID)
        // Off screen, its pending row would otherwise come back on entry.
        removeSnapshotQueuedInput(&state, sessionID: sessionID, inputID: inputID)
        // The delivered prompt starts a new turn: a cached copy read before
        // it is stale until its next demand read.
        state.markTranscriptDirty(sessionID)
        cancelStale = cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      } else {
        cancelStale = .none
      }
      // Queued work lives outside projected history, so only the open
      // session cares; the list already reorders on execution events.
      return .merge(
        cancelStale,
        forwardToSession(state, sessionID: sessionID, .inputQueueChanged(deliveredID: inputID))
      )

    case let .inputEnqueued(sessionID, input):
      return forwardToSession(state, sessionID: sessionID, .inputEnqueued(input))

    case let .inputCancelled(sessionID, inputID):
      promptOutbox.forgetAdmitted(inputID)
      removeSnapshotQueuedInput(&state, sessionID: sessionID, inputID: inputID)
      return forwardToSession(state, sessionID: sessionID, .inputCancelled(inputID))

    case let .attentionChanged(askedSessionID):
      // A request on a root we already list can light up now; the
      // authoritative refetch settles child-owned requests and removals.
      if let askedSessionID, !state.attentionSessionIDs.contains(askedSessionID),
         state.sessions.contains(where: { $0.id == askedSessionID }) {
        state.attentionSessionIDs.insert(askedSessionID)
      }
      return .merge(
        refreshAttention(state),
        forwardToScreens(state, .requestsChanged) { $0.session != nil }
      )

    case let .shellStarted(shell):
      guard let sessionID = shell.sessionID else { return .none }
      return forwardToSession(state, sessionID: sessionID, .shellStarted(shell))

    case let .shellEnded(shellID):
      for id in state.sessionSnapshots.keys where state.sessionSnapshots[id]?.shells.contains(where: { $0.id == shellID }) == true {
        state.sessionSnapshots[id]?.shells.removeAll { $0.id == shellID }
      }
      return forwardToScreens(state, .shellEnded(shellID))

    case let .jobUpdated(job):
      var ancestry: Effect<Action> = .none
      var attention: Effect<Action> = .none
      let wasTracked = state.runningJobs[job.id] != nil
      if job.kind == .codemode || job.kind == .shell || wasTracked {
        // Keep job state independent of optimistic row hiding so a failed
        // delete sees starts and finishes that happened while hidden;
        // confirmed deletions remove jobs via `purgeSession`.
        let keep = job.isWorkingBackground
        let membershipChanged = keep != wasTracked
        let previousDirectories = membershipChanged ? Self.attentionDirectories(state) : []
        if state.jobsRefreshGate.isInFlight {
          state.jobChangesDuringRefresh.updateValue(keep ? job : nil, forKey: job.id)
        }
        if keep {
          if state.runningJobs[job.id] != job { state.runningJobs[job.id] = job }
          if !wasTracked {
            let parents = state.knownParents
            state.recordActiveAncestry(of: [job.ownerSessionID], parents: parents)
            if !state.isAttributed(job.ownerSessionID, parents: parents) {
              ancestry = resolveActiveAncestry(state)
            }
          }
        } else if wasTracked {
          state.runningJobs[job.id] = nil
        }
        if membershipChanged, state.isConnected,
           Set(Self.attentionDirectories(state)) != Set(previousDirectories) {
          attention = refreshAttention(state)
        }
      }
      for id in state.sessionSnapshots.keys {
        guard var snapshot = state.sessionSnapshots[id] else { continue }
        snapshot.apply(job)
        if snapshot != state.sessionSnapshots[id] { state.sessionSnapshots[id] = snapshot }
      }
      // Each screen keeps the jobs of its own tree.
      return .merge(ancestry, attention, forwardToScreens(state, .jobUpdated(job)) { $0.session != nil })

    case let .goalChanged(sessionID, goal):
      state.sessionSnapshots[sessionID]?.goal = goal
      return forwardToScreens(state, .goalChanged(sessionID: sessionID, goal)) { $0.session?.id == sessionID }

    case let .executionStarted(sessionID):
      let parents = state.knownParents
      let unattributed = !state.isAttributed(sessionID, parents: parents)
      if unattributed {
        state.invalidateSnapshotFamilyReads { !$0.family.contains { $0.id == sessionID } }
      }
      if state.sessionDetail?.voice?.replyWatch.activeSessionIDs.contains(sessionID) == false {
        state.sessionDetail?.voice?.replyWatch.setSessionActive(sessionID, true)
      }
      // A new turn can change the transcript (a confirmed prompt, a new
      // output row), so a cached copy off screen is stale until read again.
      // Start bookkeeping first: a genuinely new run supersedes an old
      // terminal demand before stale-read cleanup decides what to keep.
      let started = noteRunStarted(&state, sessionID: sessionID)
      state.markTranscriptDirty(sessionID)
      let cancelStale = cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      let changed = SessionFeature.Action.familyRunStateChanged(sessionID: sessionID, isRunning: true)
      // Every open screen whose family it may belong to hears it, listed or
      // not. One whose family Home's parent links say it joins, but that
      // hasn't listed it, reads again: its last read's active status may
      // predate this start, and the ancestry pass only follows sessions that
      // status reports running.
      let reread = { (screen: SessionFeature.State) in Self.joinsUnlisted(screen, sessionID, parents: parents) }
      let receivesRunState = { (screen: SessionFeature.State) in
        Self.shouldForwardFamilyRunState(to: screen, sessionID: sessionID, unattributed: unattributed, parents: parents)
      }
      let pushed = Effect<Action>.merge(
        forwardToSubagents(state, changed, where: receivesRunState),
        forwardToSubagents(state, .familyRefreshRequested, where: reread)
      )
      guard let detail = state.sessionDetail, detail.session != nil else { return .merge(cancelStale, started, pushed) }
      return .merge(
        cancelStale,
        started,
        pushed,
        receivesRunState(detail) ? .send(.sessionDetail(.presented(changed))) : .none,
        reread(detail) ? .send(.sessionDetail(.presented(.familyRefreshRequested))) : .none
      )

    case let .executionEnded(sessionID):
      // A terminal edge is new transcript content (the failure or final reply
      // row may never arrive as its own content event): mark the cached copy
      // dirty unconditionally, even when no Live Activity demands a read, so a
      // pre-failure copy or in-flight GET can never stay or finish current.
      state.markTranscriptDirty(sessionID)
      let cancelStale = cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      // A followed run ending off screen needs its final reply once for the
      // Live Activity's done preview; this is the only background read the
      // transition asks for.
      state.noteSessionActivityRunEnded(sessionID)
      let activityPreview = refreshSessionActivityPreviewOnRunEnd(&state, sessionID: sessionID)
      if let idx = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[idx].busyMilliseconds != nil {
        state.sessions[idx].busyMilliseconds = nil
      }
      if state.activeSessionIDs.remove(sessionID) != nil { state.persistSnapshot(at: snapshotDate.now) }
      state.recordRunChangeDuringSnapshot(sessionID, isRunning: false)
      let parents = state.knownParents
      let unattributed = !state.isAttributed(sessionID, parents: parents)
      let receivesRunState = { (screen: SessionFeature.State) in
        Self.shouldForwardFamilyRunState(to: screen, sessionID: sessionID, unattributed: unattributed, parents: parents)
      }
      let notifyVoice = Effect<Action>.merge(
        notifyVoiceExecutionEnded(&state, sessionID: sessionID),
        forwardToSubagents(state, .familyRunStateChanged(sessionID: sessionID, isRunning: false), where: receivesRunState)
      )
      // Refetch for updatedAt/ordering; if the finished run belongs to
      // the open session, stop its working indicator and pull the reply.
      // Unlisted members too, as for a start.
      guard let detail = state.sessionDetail, detail.session != nil else {
        return .merge(cancelStale, refreshSnapshot(&state), notifyVoice, activityPreview)
      }
      return .merge(
        cancelStale,
        refreshSnapshot(&state),
        receivesRunState(detail)
          ? .send(.sessionDetail(.presented(.familyRunStateChanged(sessionID: sessionID, isRunning: false))))
          : .none,
        notifyVoice,
        activityPreview
      )

    case let .sessionRenamed(sessionID, title):
      return applySessionRenamed(into: &state, sessionID: sessionID, title: title)

    case let .sessionDeleted(sessionID):
      // A pushed subagent that went away goes back to its parent, before the
      // purge, so popping can't save it again.
      if let index = state.subagentStack.firstIndex(where: { $0.session?.id == sessionID }) {
        state.popSubagents(toDepth: index)
      }
      let cancelSelected: Effect<Action>
      if state.selectedTranscriptFetch?.sessionID == sessionID {
        state.cancelSelectedTranscriptFetch()
        cancelSelected = .cancel(id: CancelID.selectedTranscript)
      } else {
        cancelSelected = .none
      }
      let purge = state.purgeSession(sessionID)
      state.recentlyDeletedIDs.remove(sessionID)
      let voiceDeleted: Effect<Action> = state.sessionDetail?.voice?.usesSessionDelegator == true
        ? .send(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorSessionDeleted(sessionID))))))
        : .none
      let pushed = forwardToSubagentFamilies(state, member: sessionID, .familySessionDeleted(sessionID))
      // A subagent the family read hasn't listed may still own a docked request.
      guard let detail = state.sessionDetail,
            detail.familySessions.contains(where: { $0.id == sessionID }) || detail.waitingSessionIDs.contains(sessionID)
      else { return .merge(cancelSelected, purge, voiceDeleted, pushed) }
      if detail.familyRootID == sessionID {
        state.sessionDetail = state.makeDraft(reason: VoiceFeature.State.MoveReason.sessionWentAway)
        return .merge(cancelSelected, purge, voiceDeleted)
      }
      return .merge(cancelSelected, purge, voiceDeleted, .send(.sessionDetail(.presented(.familySessionDeleted(sessionID)))), pushed)

    case let .sessionArchiveChanged(sessionID, isArchived):
      // Kept in place, so an open session stays open; the lists hide it.
      // The refresh replaces a snapshot read before the change, and brings
      // back one unarchived elsewhere that fell off the listed page.
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }),
         state.sessions[index].isArchived != isArchived {
        state.sessions[index].archivedMilliseconds = isArchived ? Int64(now.timeIntervalSince1970 * 1_000) : nil
      }
      if isArchived {
        state.sessionPages.search?.results.removeAll { $0.id == sessionID }
        state.markGone(sessionID)
        // The Archived page lists it first, once its list is read.
        if let session = state.sessions.first(where: { $0.id == sessionID }) {
          state.inboxSidebarStatus.archived.insert(session)
        }
      } else {
        state.sessionPages.olderGoneIDs.remove(sessionID)
        state.sessionPages.searchGoneIDs.remove(sessionID)
        state.inboxSidebarStatus.archived.remove(sessionID)
      }
      // Supersede any in-flight snapshot started before the archive event so
      // it can't temporarily restore a pinned/open session from stale state.
      return refreshSnapshot(&state, cancelsInFlight: true)

    case let .projectUpdated(project):
      // An echo of what Home has already changes nothing, and so writes nothing.
      if !state.projects.contains(project) { state.projects.upsert(project) }
      if state.sessionDetail?.projects.contains(project) == false { state.sessionDetail?.projects.upsert(project) }
      if state.sessionDetail?.draftProject?.id == project.id, state.sessionDetail?.draftProject != project {
        state.sessionDetail?.draftProject = project
      }
      for index in state.subagentStack.indices where !state.subagentStack[index].projects.contains(project) {
        state.subagentStack[index].projects.upsert(project)
      }
      return .none

    case let .catalogChanged(kind, directory):
      // A screen on the server's own folder (no directory) can't tell, so
      // it reads again too.
      return forwardToScreens(state, .catalogChanged(kind)) { screen in
        directory == nil || screen.effectiveDirectory == nil || screen.effectiveDirectory == directory
      }

    case let .sessionMoved(sessionID, directory):
      // REST stays authoritative: the next snapshot and reads replace this.
      return .merge(
        cancelUncachedBackgroundRead(&state, sessionID: sessionID),
        sessionMoved(&state, sessionID: sessionID, directory: directory),
        forwardToSession(state, sessionID: sessionID, .messageInvalidated(sessionID: sessionID))
      )
    }
  }

  /// Home's record of a run starting: kept over the next snapshot, with the
  /// family link that keeps its root lit after a switch away, and persisted.
  /// A newly spawned child may not be discovered yet: refreshes metadata so
  /// its ancestors light up even when that parent isn't open.
  func noteRunStarted(_ state: inout State, sessionID: String) -> Effect<Action> {
    // A new run supersedes the previous turn's terminal wait or settled
    // preview: an old read must never settle the run that just started.
    let wasActive = state.activeSessionIDs.contains(sessionID)
    state.noteSessionActivityRunStarted(sessionID, wasActive: wasActive)
    let parents = state.knownParents
    state.recordActiveAncestry(of: [sessionID], parents: parents)
    let started = state.activeSessionIDs.insert(sessionID).inserted
    state.recordRunChangeDuringSnapshot(sessionID, isRunning: true)
    if started { state.persistSnapshot(at: snapshotDate.now) }
    return state.isAttributed(sessionID, parents: parents) ? .none : refreshSnapshot(&state)
  }

  /// A new stream or a new root: every family may have changed.
  func familyAndListRefresh(_ state: inout State) -> Effect<Action> {
    state.invalidateSnapshotFamilyReads()
    state.sessionDetail?.familyReadAt = nil
    for id in state.subagentStack.ids { state.subagentStack[id: id]?.familyReadAt = nil }
    let refresh = Effect<Action>.merge(refreshSnapshot(&state), forwardToSubagents(state, .familyRefreshRequested))
    guard state.sessionDetail != nil else { return refresh }
    return .merge(refresh, .send(.sessionDetail(.presented(.familyRefreshRequested))))
  }

  private func removeSnapshotQueuedInput(_ state: inout State, sessionID: String, inputID: String) {
    state.sessionSnapshots[sessionID]?.queued.removeAll { $0.id == inputID }
    state.sessionSnapshots[sessionID]?.positions[inputID] = nil
  }
}

extension HomeFeature {
  /// `sessionID` now lives in `directory` (this phone's Move to, or the
  /// server's `session.moved`): Home's copies follow, so attention reads stop
  /// asking the old folder, and every screen holding it hears.
  func sessionMoved(_ state: inout State, sessionID: String, directory: String) -> Effect<Action> {
    if let index = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[index].directory != directory {
      state.sessions[index].directory = directory
    }
    if let current = state.sessionSnapshots[sessionID]?.session.directory, current != directory {
      state.sessionSnapshots[sessionID]?.session.directory = directory
    }
    for id in state.sessionSnapshots.keys {
      if let index = state.sessionSnapshots[id]?.family.firstIndex(where: { $0.id == sessionID && $0.directory != directory }) {
        state.sessionSnapshots[id]?.family[index].directory = directory
      }
    }
    return forwardToScreens(state, .sessionMoved(sessionID: sessionID, directory: directory)) { screen in
      screen.familySessions.contains { $0.id == sessionID && $0.directory != directory }
        || (screen.voice?.target.sessionID == sessionID && screen.voice?.target.directory != directory)
    }
  }

  /// Applies a confirmed session title everywhere Home caches or shows it,
  /// forwarding to the open session (and pushed subagents) so header and call
  /// titles stay in sync.
  func applySessionRenamed(into state: inout State, sessionID: String, title: String) -> Effect<Action> {
    state.sessionSnapshots[sessionID]?.session.title = title
    for id in state.sessionSnapshots.keys {
      if let index = state.sessionSnapshots[id]?.family.firstIndex(where: { $0.id == sessionID }) {
        state.sessionSnapshots[id]?.family[index].title = title
      }
    }
    if let index = state.sessions.firstIndex(where: { $0.id == sessionID }) {
      state.sessions[index].title = title
    }
    if let index = state.sessionPages.search?.results.firstIndex(where: { $0.id == sessionID }) {
      state.sessionPages.search?.results[index].title = title
    }
    let pushed = forwardToSubagentFamilies(state, member: sessionID, .familySessionRenamed(sessionID: sessionID, title: title))
    guard let detail = state.sessionDetail else { return pushed }
    let inFamily = detail.familySessions.contains(where: { $0.id == sessionID })
    if !inFamily, detail.session?.id == sessionID {
      state.sessionDetail?.session?.title = title
    }
    guard inFamily || detail.voice?.target.sessionID == sessionID else { return pushed }
    return .merge(.send(.sessionDetail(.presented(.familySessionRenamed(sessionID: sessionID, title: title)))), pushed)
  }
}

private extension [OpenCodeProject] {
  /// Replaces the project with its ID, or puts a new one first.
  mutating func upsert(_ project: OpenCodeProject) {
    if let index = firstIndex(where: { $0.id == project.id }) {
      if self[index] != project { self[index] = project }
    } else {
      insert(project, at: 0)
    }
  }
}
