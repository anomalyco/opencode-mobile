import ComposableArchitecture
import Foundation
import Synchronization

extension HomeFeature {
  func reduceConnection(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case .task:
      return reduceConnectionTask(&state)

    case .transcriptCacheFlushRequested:
      return reduceTranscriptCacheFlush(&state)

    case .sceneEnteredBackground:
      if let sessionID = state.sessionDetail?.session?.id {
        state.syncSeenItemsFromOpenDetail(sessionID: sessionID)
      }
      state.appLeft(at: appAwayDate.now)
      return .merge(publishAppBadge(state), waitToSettleSessionActivity(state))

    case let .serverConnected(server):
      return reduceServerConnected(server, into: &state)

    case .eventStreamFailed:
      state.unsettleNotices()
      state.noteStreamEpochChanged()
      return requestsDisconnected(state)

    case .connectionLost:
      state.unsettleNotices()
      state.noteStreamEpochChanged()
      state.snapshotRefreshGate.reset()
      state.jobsRefreshGate.reset()
      if !state.runChangesDuringRefresh.isEmpty { state.runChangesDuringRefresh = [:] }
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
      // Speculative reads would only retry against a server that's gone;
      // the reconnect's snapshot reads what they were for again.
      return .merge(
        .cancel(id: CancelID.refresh),
        .cancel(id: CancelID.attention),
        .cancel(id: CancelID.runningJobs),
        .cancel(id: CancelID.snapshotRetry),
        cancelBackgroundTranscriptReads(&state),
        requestsDisconnected(state)
      )

    case .snapshotFailed:
      // The failed read's expectations are gone; its retry reads fresh state.
      if !state.runChangesDuringRefresh.isEmpty { state.runChangesDuringRefresh = [:] }
      guard !state.isEventStreamLive else { return .none }
      state.unsettleNotices()
      return requestsDisconnected(state)

    case .snapshotRetryRequested:
      return refreshSnapshot(&state)

    case .lastKnownActivityExpired:
      state.jobsRefreshGate.reset()
      if !state.runningJobs.isEmpty { state.runningJobs = [:] }
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
      return .none

    case .networkRerouted:
      guard state.isStreaming, !state.credentialsRejected else { return .none }
      state.noteStreamEpochChanged()
      guard !state.connection.isInBackground else { return .none }
      state.unsettleNotices()
      state.jobsRefreshGate.reset()
      return .merge(.cancel(id: CancelID.runningJobs), refreshSnapshot(&state, cancelsInFlight: true))

    case .retryConnectionTapped:
      guard !state.credentialsRejected else { return .none }
      state.unsettleNotices()
      state.noteStreamEpochChanged()
      state.jobsRefreshGate.reset()
      return .merge(.cancel(id: CancelID.runningJobs), refreshSnapshot(&state, immediate: true, cancelsInFlight: true))

    case .sceneWillEnterForeground:
      return returnToApp(&state)

    case .sceneBecameActive:
      // Usually decided already on the way in (`sceneWillEnterForeground`);
      // a return that skipped it decides now.
      let returned = returnToApp(&state)
      // Decided on the connection's state before it settles this action.
      let hiddenEffect = pruneAndScheduleHidden(&state)
      guard state.connection.resyncsWhenActive(silence: serverLink.streamSilence(state.server.persistenceID)) else { return .merge(returned, hiddenEffect) }
      state.unsettleNotices()
      state.noteStreamEpochChanged()
      state.jobsRefreshGate.reset()
      return .merge(returned, hiddenEffect, .cancel(id: CancelID.runningJobs), refreshSnapshot(&state, immediate: true))

    case .reconnectingGraceElapsed, .offlineGraceElapsed:
      return .none

    case let .defaultDirectoryLoaded(directory):
      if state.defaultDirectory != directory { state.defaultDirectory = directory }
      if let detail = state.sessionDetail,
         detail.isDraft,
         detail.draftProject == nil,
         !detail.hasPromptContent,
         detail.voice == nil,
         !detail.hasLiveDictation {
        var recents = state.projectsByRecency
        let start = state.newSessionDirectory ?? directory
        if let index = recents.firstIndex(where: { $0.directory == start }) {
          recents.insert(recents.remove(at: index), at: 0)
        }
        if detail.projects != recents { state.sessionDetail?.projects = recents }
        state.sessionDetail?.draftProject = OpenCodeProject.folder(start, among: recents)
      }
      return .none

    case let .snapshotRefreshed(snapshot):
      return reduceSnapshotRefreshed(snapshot, into: &state)

    case let .activeAncestryResolved(parents):
      return reduceActiveAncestryResolved(parents, into: &state)

    case let .attentionRefreshed(sessionIDs):
      return reduceAttentionRefreshed(sessionIDs, into: &state)

    case let .runningJobsRefreshed(serverID, jobs):
      guard state.server.persistenceID == serverID else { return .none }
      return reduceRunningJobsRefreshed(jobs, into: &state)

    default:
      return .none
    }
  }

  @inline(never)
  private func reduceConnectionTask(_ state: inout State) -> Effect<Action> {
    LabMarks.mark("home_task_started")
    // A launch has already chosen its session (`restoreInitialSession`).
    state.forgetAppLeft()
    if state.isConnected { state.initializeInbox() }
    // A restored session was open before any change could publish it.
    eventStreamFocus.publish(sceneWindow.id, state.streamFocusSessionIDs)
    let voiceLiveActivity = voiceLiveActivity
    let dictationLiveActivity = dictationLiveActivity
    let hiddenEffect = pruneAndScheduleHidden(&state)
    return .merge(
      hiddenEffect,
      state.isConnected
        ? .merge(refreshAttention(state), refreshRunningJobs(&state), resolveActiveAncestry(state))
        : refreshSnapshot(&state, immediate: true),
      .run { send in
        for await command in voiceLiveActivity.commands() {
          await send(.voiceCallCommand(command))
        }
      }
      .cancellable(id: CancelID.voiceCallCommands, cancelInFlight: true),
      .run { send in
        for await command in dictationLiveActivity.commands() {
          await send(.dictationCommand(command))
        }
      }
      .cancellable(id: CancelID.dictationCommands, cancelInFlight: true)
    )
  }

  @inline(never)
  private func reduceTranscriptCacheFlush(_ state: inout State) -> Effect<Action> {
    // Leaving the app is when the share sheet becomes reachable: it
    // offers these sessions and sends with this server's credentials.
    shareInbox.publishTargets(state.shareTargetsPublication)
    shareInbox.publishCredentials(ShareCredentials(server: state.server), true)
    return .merge(
      .run { _ in
        await transcriptCachePersistence.flush()
        await backgroundFileWrites.flush()
      },
      flushPersistedComposer(state)
    )
  }

  @inline(never)
  private func reduceServerConnected(_ server: OpenCodeServer, into state: inout State) -> Effect<Action> {
    var server = server
    let switchedServer = state.server.persistenceID != server.persistenceID
    state.jobsRefreshGate.reset()
    if switchedServer {
      if !state.runningJobs.isEmpty { state.runningJobs = [:] }
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
      if !state.pendingDoneNoticeIdle.isEmpty { state.pendingDoneNoticeIdle = [:] }
    }
    state.unsettleNotices()
    // The stream started before any rename since; the name on screen wins.
    server.name = state.server.name
    server.reportedHostname = server.reportedHostname ?? state.server.reportedHostname
    state.server = server
    // The share sheet offers this server's sessions and sends with its
    // credentials, as soon as it's connected.
    shareInbox.publishTargets(state.shareTargetsPublication)
    let openCodeClient = openCodeClient
    let connected = server
    return .merge(
      switchedServer ? .merge(.cancel(id: CancelID.runningJobs), .cancel(id: CancelID.activeAncestry)) : .none,
      .send(.serverEvent(.connected)),
      // Where Settings › Sessions › Start In's Default Directory starts,
      // read again on every connect as Rune desktop does.
      .run { send in
        if let directory = await openCodeClient.defaultDirectory(connected) {
          await send(.defaultDirectoryLoaded(directory))
        }
      },
      state.sessionDetail == nil ? .none : .send(.sessionDetail(.presented(.eventStreamConnected(server)))),
      forwardToSubagents(state, .eventStreamConnected(server)),
      publishShareCredentials(server)
    )
  }

  @inline(never)
  private func reduceSnapshotRefreshed(_ snapshot: OpenCodeHomeSnapshot, into state: inout State) -> Effect<Action> {
    var snapshot = snapshot
    if state.noticeReadiness == .unsettled { state.noticeReadiness = .listed }
      let wasConnected = state.isConnected
      let previousAttentionDirectories = Self.attentionDirectories(state)
      let incomingSessionIDs = Set(snapshot.sessions.map(\.id))
      state.recentlyDeletedIDs = state.recentlyDeletedIDs.filter(incomingSessionIDs.contains)
      snapshot.sessions.removeAll { state.recentlyDeletedIDs.contains($0.id) }
      // Runs that started or ended after the snapshot's active read.
      let readActiveIDs = snapshot.activeSessionIDs
      let runChanges = state.runChangesDuringRefresh
      for (sessionID, isRunning) in runChanges {
        if isRunning { snapshot.activeSessionIDs.insert(sessionID) } else { snapshot.activeSessionIDs.remove(sessionID) }
      }
      state.runChangesDuringRefresh = [:]
      snapshot.activeSessionIDs.subtract(state.recentlyDeletedIDs)
      let previousUpdatedAt = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.updatedAt) })
      let previousIdleMilliseconds = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.idleMilliseconds) })
      let previousBusyMilliseconds = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.busyMilliseconds) })
      let previousOutcome = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.outcome) })
      let previousActiveSessionIDs = state.activeSessionIDs
      for index in snapshot.sessions.indices {
        let sessionID = snapshot.sessions[index].id
        if let local = state.localActivity[sessionID] {
          if snapshot.sessions[index].updatedAt > local.serverUpdatedAt {
            state.localActivity[sessionID] = nil
          } else {
            snapshot.sessions[index].updatedAt = local.sentAt
          }
        }
        guard let local = state.locallyViewedMilliseconds[sessionID] else { continue }
        if (snapshot.sessions[index].viewedMilliseconds ?? -1) >= local {
          state.locallyViewedMilliseconds[sessionID] = nil
        } else {
          snapshot.sessions[index].viewedMilliseconds = local
        }
      }
      // When a snapshot reloads projects (every 5 min, on reconnect, or for an
      // unknown project), icons come along with them. Keeping the
      // same array when nothing changed lets every later comparison of it
      // (the open screen's, the share sheet's, the saved snapshot's) stop at
      // its identity instead of walking each icon.
      if state.projects != snapshot.projects { state.projects = snapshot.projects }
      state.snapshotLoaded = true
      // The list is one page of the newest roots, not the whole server.
      // Whatever is open or pinned and fell off that page is unknown, not
      // gone — deletion arrives as its own event — so keep the last copy
      // instead of kicking the reader to a draft or silently dropping a pin.
      // Older pages the drawer read (or is reading: its cursor follows the
      // rows already listed) stay too, and their cursor goes on, as do
      // search results the person acted on.
      let openRootID = state.sessionDetail?.familyRootID
      let keepsOlderPages = state.sessionPages.olderPagesLoaded > 0 || state.sessionPages.older.isLoading
      let adopted = state.sessionPages.adoptedIDs
      let carried = state.sessions.filter { session in
        !incomingSessionIDs.contains(session.id)
          && !state.recentlyDeletedIDs.contains(session.id)
          && (keepsOlderPages || session.id == openRootID || state.isPinned(session.id) || adopted.contains(session.id))
      }
      let mergedSessions = snapshot.sessions + carried
      if state.sessions != mergedSessions { state.sessions = mergedSessions }
      if !keepsOlderPages, !state.sessionPages.older.isLoading,
         state.sessionPages.older.next != snapshot.nextCursor || state.sessionPages.older.failed {
        state.sessionPages.older.next = snapshot.nextCursor
        state.sessionPages.older.failed = false
      }
      // A search typed before the list knew it had more pages asks now.
      let searchesServer = state.sessionPages.search == nil ? sessionSearchChanged(&state) : .none
      if state.activeSessionIDs != snapshot.activeSessionIDs { state.activeSessionIDs = snapshot.activeSessionIDs }
      // A snapshot showing the followed session running again after idle
      // means a new run superseded any terminal wait or settled preview from
      // the last one.
      if let followedID = state.sessionActivity?.attributes.sessionID,
         !previousActiveSessionIDs.contains(followedID),
         state.activeSessionIDs.contains(followedID) {
        state.noteSessionActivityRunStarted(followedID, wasActive: false)
      }
      state.activeSessionParents.merge(snapshot.activeSessionParents ?? [:]) { _, new in new }
      if state.activeSessionParents.count > Self.parentLinkLimit {
        state.activeSessionParents = SessionActivity.ancestry(of: state.workingSessionIDs, parents: state.activeSessionParents)
      }
      // A run that started mid-request after the active read may belong to
      // a subagent whose ancestry that request didn't look up.
      let parents = runChanges.isEmpty ? [:] : state.knownParents
      let unattributed = runChanges.contains { sessionID, isRunning in
        isRunning && !readActiveIDs.contains(sessionID) && !state.isAttributed(sessionID, parents: parents)
      }
      // Each screen hears what runs through its reducer, so its timers can
      // follow a subagent the list is first to show running.
      let detailActivity: Effect<Action> = state.sessionDetail.map {
        $0.session != nil && $0.activeFamilySessionIDs != snapshot.activeSessionIDs
      } == true ? .send(.sessionDetail(.presented(.activeSessionsRead(snapshot.activeSessionIDs)))) : .none
      let subagentRuns = Effect<Action>.merge(state.subagentStack.compactMap { child -> Effect<Action>? in
        guard let childID = child.session?.id else { return nil }
        let running = snapshot.activeSessionIDs.contains(childID)
        return Effect<Action>.merge(
          child.activeFamilySessionIDs == snapshot.activeSessionIDs
            ? .none : .send(.subagentStack(.element(id: child.id, action: .activeSessionsRead(snapshot.activeSessionIDs)))),
          child.isExternallyActive == running
            ? .none : .send(.subagentStack(.element(id: child.id, action: .externalRunStateChanged(isRunning: running)))),
          wasConnected ? .none : .send(.subagentStack(.element(id: child.id, action: .requestsConnectionChanged(true))))
        )
      })
      if state.sessionDetail?.isVisible == true, state.sessionDetail?.readsOnView == true,
         state.sessionDetail?.awaitsInitialViewReceipt != true,
         let selectedID = state.sessionDetail?.session?.id,
         let selected = state.sessions.first(where: { $0.id == selectedID }) {
        state.markReadLocally(selected)
      }
      let projects = state.projects
      if let openID = state.sessionDetail?.familyRootID,
         !state.sessions.contains(where: { $0.id == openID }) {
        if state.lastViewedSessionIDs[state.server.persistenceID] != nil {
          state.$lastViewedSessionIDs.withLock { $0[state.server.persistenceID] = nil }
        }
        state.sessionDetail = state.makeDraft(reason: VoiceFeature.State.MoveReason.sessionWentAway)
      } else if state.sessionDetail?.isDraft == true {
        // A draft opened before the first snapshot (cold launch, empty
        // cache) has no folders to offer; refresh its choices as the list
        // arrives so the Project picker is never empty on a live server.
        let recents = state.projectsByRecency
        state.sessionDetail?.projects = recents
        if state.sessionDetail?.draftProject == nil {
          let start = state.newSessionDirectory
          state.sessionDetail?.draftProject = start.map { OpenCodeProject.folder($0, among: recents) } ?? recents.first
        }
      } else if let detail = state.sessionDetail, detail.projects != projects {
        // A session finds its project's folder here (Move to).
        state.sessionDetail?.projects = projects
      }
      for id in state.subagentStack.ids where state.subagentStack[id: id]?.projects != projects {
        state.subagentStack[id: id]?.projects = projects
      }
      let currentUpdatedAt = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.updatedAt) })
      let currentIdleMilliseconds = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.idleMilliseconds) })
      let currentBusyMilliseconds = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.busyMilliseconds) })
      let currentOutcome = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.outcome) })
      let currentActiveSessionIDs = state.activeSessionIDs
      // One snapshot-change predicate for both cached copies and uncached
      // in-flight preflight reads: time, idle, busy, outcome or active status
      // changing means a read from before the snapshot predates it.
      let snapshotChanged: (String) -> Bool = { sessionID in
        previousUpdatedAt[sessionID] != currentUpdatedAt[sessionID]
          || previousIdleMilliseconds[sessionID] != currentIdleMilliseconds[sessionID]
          || previousBusyMilliseconds[sessionID] != currentBusyMilliseconds[sessionID]
          || previousOutcome[sessionID] != currentOutcome[sessionID]
          || previousActiveSessionIDs.contains(sessionID) != currentActiveSessionIDs.contains(sessionID)
      }
      // Uncached background reads whose session vanished or changed status/idle/time
      // predate the snapshot and must not be adopted on tap.
      let staleUncachedReads: [Effect<Action>] = Array(state.backgroundTranscriptReads.keys).sorted().compactMap { sessionID in
        guard state.transcriptCache[sessionID] == nil else { return nil }
        let removed = currentUpdatedAt[sessionID] == nil
        guard removed || snapshotChanged(sessionID) else { return nil }
        if !removed { state.markTranscriptDirty(sessionID) }
        return cancelUncachedBackgroundRead(&state, sessionID: sessionID)
      }
      // A cached session whose snapshot state changed (time, idle, busy,
      // outcome or active status) is marked dirty unconditionally, even with
      // no content event or Live Activity, so a snapshot-only terminal edge
      // can't leave a pre-failure copy trusted current.
      let changedCached = state.transcriptCache.keys.filter { sessionID in
        guard currentUpdatedAt[sessionID] != nil else { return false }
        return snapshotChanged(sessionID)
      }
      state.transcriptCache = state.transcriptCache.filter { currentUpdatedAt[$0.key] != nil }
      state.transcriptSlots = state.transcriptSlots.filter { currentUpdatedAt[$0.key] != nil }
      for sessionID in changedCached.sorted() {
        state.markTranscriptDirty(sessionID)
      }
      state.restoreTranscriptCache()
      state.connectionStatus = .connected
      state.connectionErrorMessage = nil
      state.credentialsRejected = false
      state.snapshotFailures = 0
      state.lastKnownActivityDeadline = nil
      if !state.connection.isRecoverySettled { state.connection.settleRecovery() }
      state.initializeInbox()
      let hiddenEffect = pruneAndScheduleHidden(&state)
      let needsAttentionRefresh = !wasConnected
        || !state.isEventStreamLive
        || state.noticeReadiness != .settled
        || Set(Self.attentionDirectories(state)) != Set(previousAttentionDirectories)
      let needsJobsRefresh: Bool = switch state.jobsRefreshGate.baseline {
      case .needed: true
      case .syncing, .unsupported: false
      case .synced: !wasConnected || !state.isEventStreamLive
      }
      let attention = needsAttentionRefresh ? refreshAttention(state) : .none
      let jobs = needsJobsRefresh ? refreshRunningJobs(&state) : .none
      let ancestry = resolveActiveAncestry(state)
      // Reserve a followed run's terminal read before speculative prefetch
      // picks its targets, so the same session never gets duplicate GETs.
      let activityPreview = refreshSessionActivityPreviewOnSnapshotEnd(
        &state,
        previousActiveSessionIDs: previousActiveSessionIDs
      )
      let resumeActivityPreview = resumeSessionActivityRunEndRead(&state)
      let prefetch = prefetchTranscripts(state)
      let voiceSnapshot = Effect<Action>.merge(
        .merge(staleUncachedReads),
        notifyVoiceSnapshot(&state, activeIDs: snapshot.activeSessionIDs),
        .cancel(id: CancelID.snapshotRetry),
        .cancel(id: CancelID.lastKnownActivity),
        .cancel(id: CancelID.connectionGrace),
        unattributed ? refreshSnapshot(&state) : .none,
        hiddenEffect
      )
      // The open screen hears the server is back, a draft too: a draft that
      // becomes a session in place starts its polls from there.
      let detailReconnected: Effect<Action> = wasConnected || state.sessionDetail == nil
        ? .none : .send(.sessionDetail(.presented(.requestsConnectionChanged(true))))
      // A whole run can start and finish while disconnected. Even idle →
      // idle must revalidate the transcript, not just the working indicator.
      if let detail = state.sessionDetail, let openID = detail.session?.id {
        let update = snapshot.sessions.first(where: { $0.id == openID }).map {
          Effect<Action>.send(.sessionDetail(.presented(.sessionSnapshotUpdated($0))))
        } ?? .none
        let runState = snapshot.activeSessionIDs.contains(openID)
        return .merge(
          attention,
          jobs,
          ancestry,
          prefetch,
          activityPreview,
          resumeActivityPreview,
          voiceSnapshot,
          detailActivity,
          subagentRuns,
          searchesServer,
          update,
          detail.isExternallyActive == runState
            ? .none
            : .send(.sessionDetail(.presented(.externalRunStateChanged(isRunning: runState)))),
          detailReconnected
        )
      }
    return .merge(attention, jobs, ancestry, prefetch, activityPreview, resumeActivityPreview, voiceSnapshot, detailActivity, subagentRuns, searchesServer, detailReconnected)
  }

  @inline(never)
  private func reduceActiveAncestryResolved(_ parents: [String: String], into state: inout State) -> Effect<Action> {
    let previousDirectories = Self.attentionDirectories(state)
    var added = false
    var merged = state.activeSessionParents
    for (childID, parentID) in parents where merged[childID] != parentID {
      merged[childID] = parentID
      added = true
    }
    if added { state.activeSessionParents = merged }
    let releasedAncestryHold = state.jobsRefreshGate.markAncestryDelivered()
    guard added else {
      return releasedAncestryHold ? flushDeferredDoneNotices(&state) : .none
    }
    if state.activeSessionParents.count > Self.parentLinkLimit {
      state.activeSessionParents = SessionActivity.ancestry(of: state.workingSessionIDs, parents: state.activeSessionParents)
    }
    state.persistSnapshot(at: snapshotDate.now)
    let known = state.knownParents
    let activeIDs = state.activeSessionIDs
    let reread = { (screen: SessionFeature.State) in
      activeIDs.contains { Self.joinsUnlisted(screen, $0, parents: known) }
    }
    let pushed = forwardToSubagents(state, .familyRefreshRequested, where: reread)
    let detailReread = state.sessionDetail.map {
      reread($0) ? Effect<Action>.send(.sessionDetail(.presented(.familyRefreshRequested))) : .none
    } ?? .none
    // Only a new directory needs a read; the same ones reordered don't.
    let attention = Set(Self.attentionDirectories(state)) == Set(previousDirectories) ? .none : refreshAttention(state)
    let flush = releasedAncestryHold ? flushDeferredDoneNotices(&state) : .none
    return .merge(attention, pushed, detailReread, flush)
  }

  @inline(never)
  private func reduceAttentionRefreshed(_ sessionIDs: Set<String>, into state: inout State) -> Effect<Action> {
    // Fallback path has no question/approval split, so clear any previous
    // question classification rather than keeping a stale one over an approval.
    applyAttentionRefreshed(sessionIDs, questions: [], into: &state)
  }

  @inline(never)
  func applyAttentionRefreshed(_ sessionIDs: Set<String>, questions: Set<String>, into state: inout State) -> Effect<Action> {
    var attentionChanged = false
    if state.attentionSessionIDs != sessionIDs {
      state.attentionSessionIDs = sessionIDs
      attentionChanged = true
    }
    let nextQuestions = questions.intersection(sessionIDs)
    if nextQuestions != state.sidebarUI.questionSessionIDs {
      state.sidebarUI.questionSessionIDs = nextQuestions
      attentionChanged = true
    }
    if attentionChanged, state.cachedHomeSnapshots[state.server.persistenceID] != nil {
      state.persistSnapshot(at: snapshotDate.now)
    }
    let hiddenEffect = pruneAndScheduleHidden(&state)
    // The read the list started: from here on, changes are news.
    if state.noticeReadiness == .listed { state.noticeReadiness = .settled }
    for (id, snapshot) in state.sessionSnapshots {
      let rootID = snapshot.family.first(where: { $0.parentID == nil })?.id
        ?? snapshot.session.parentID ?? id
      guard !sessionIDs.contains(rootID) else { continue }
      // Written back only when pruning changed it: each write reruns the
      // snapshots' `didSet` (busy roots, Catch Up's preview).
      var pruned = snapshot
      pruned.pruneRequests { $0 is OpenCodePermissionRequest || $0.sessionID != "global" }
      if pruned != snapshot { state.sessionSnapshots[id] = pruned }
    }
    return hiddenEffect
  }

  /// Debounced and serialized: event bursts (subagent swarms finishing)
  /// coalesce into one fetch, and cancel-in-flight guarantees an older
  /// response can never land after a newer one and resurrect stale state.
  /// Execution events from here until the response are re-applied over it.
  /// Coalesces `refreshSnapshot` without aborting a snapshot already on the wire:
  /// triggers during the 250 ms debounce window restart the sleep, while triggers
  /// arriving mid-request record one trailing refresh instead of causing `499`
  /// starvation on busy servers. Only `cancelsInFlight: true` (route change) or
  /// `reset()` (connection lost), retry, or archive change supersedes an active request. Ignored by `==`
  /// so exhaustive `TestStore` assertions remain focused on user-visible state.
  nonisolated final class SnapshotRefreshGate: Equatable, Sendable {
    struct Pending: Sendable {
      var server: OpenCodeServer
      var immediate: Bool
    }
    enum Schedule: Sendable {
      case coalesced
      case start(generation: Int, delay: Duration)
    }
    private enum Phase: Sendable {
      case idle
      case debouncing(Int)
      case inFlight(Int, Pending?)
    }
    private struct Storage: Sendable {
      var generation = 0
      var phase: Phase = .idle
    }
    private let storage = Mutex(Storage())

    static func == (_: SnapshotRefreshGate, _: SnapshotRefreshGate) -> Bool { true }

    func schedule(server: OpenCodeServer, immediate: Bool, cancelsInFlight: Bool) -> Schedule {
      storage.withLock { s in
        if case let .inFlight(gen, pending) = s.phase, !cancelsInFlight {
          s.phase = .inFlight(gen, Pending(server: server, immediate: (pending?.immediate ?? false) || immediate))
          return .coalesced
        }
        s.generation &+= 1
        let gen = s.generation
        s.phase = immediate ? .inFlight(gen, nil) : .debouncing(gen)
        return .start(generation: gen, delay: immediate ? .zero : .milliseconds(250))
      }
    }

    func beginFetch(generation: Int) -> Bool {
      storage.withLock { s in
        switch s.phase {
        case .debouncing(generation):
          s.phase = .inFlight(generation, nil)
          return true
        case .inFlight(generation, _):
          return true
        default:
          return false
        }
      }
    }

    func takePending(generation: Int) -> Pending? {
      storage.withLock { s in
        guard case .inFlight(generation, let pending) = s.phase else { return nil }
        guard let pending else {
          s.phase = .idle
          return nil
        }
        s.phase = pending.immediate ? .inFlight(generation, nil) : .debouncing(generation)
        return pending
      }
    }

    func finish(generation: Int) {
      storage.withLock { s in
        switch s.phase {
        case .debouncing(generation), .inFlight(generation, _):
          s.phase = .idle
        default:
          break
        }
      }
    }

    /// Whether a snapshot fetch is actually on the wire. Events that land now
    /// are newer than its active read and must overlay its answer; events
    /// before the request (or after it settled) are already in any next read.
    var isInFlight: Bool {
      storage.withLock { s in
        if case .inFlight = s.phase { true } else { false }
      }
    }

    func reset() {
      storage.withLock { s in
        s.generation &+= 1
        s.phase = .idle
      }
    }
  }

  func refreshSnapshot(
    _ state: inout State,
    immediate: Bool = false,
    cancelsInFlight: Bool = false
  ) -> Effect<Action> {
    let gate = state.snapshotRefreshGate
    let initialServer = state.server
    guard case let .start(generation, initialDelay) = gate.schedule(
      server: initialServer,
      immediate: immediate,
      cancelsInFlight: cancelsInFlight
    ) else { return .none }
    // A fresh fetch reads the server after any earlier run change; only
    // events that land while it is on the wire overlay its answer.
    if !state.runChangesDuringRefresh.isEmpty { state.runChangesDuringRefresh = [:] }
    return .run { send in
      defer { gate.finish(generation: generation) }
      var currentServer = initialServer
      var currentDelay = initialDelay
      while true {
        if currentDelay > .zero {
          do { try await clock.sleep(for: currentDelay) } catch { return }
        }
        guard gate.beginFetch(generation: generation) else { return }
        do {
          LabMarks.mark("home_snapshot_request")
          let snapshot = try await openCodeClient.homeSnapshot(currentServer)
          LabMarks.mark("home_snapshot_response")
          guard !Task.isCancelled else { return }
          await send(.snapshotRefreshed(snapshot))
        } catch {
          guard !Task.isCancelled else { return }
          await send(.snapshotFailed)
          // Preserve an immediate trigger (e.g. foreground activation) that arrived
          // while the failing request was on the wire; non-immediate triggers wait
          // for the connection feature's normal retry backoff.
          guard let next = gate.takePending(generation: generation), next.immediate else { return }
          currentServer = next.server
          currentDelay = .zero
          continue
        }
        guard let next = gate.takePending(generation: generation) else { return }
        currentServer = next.server
        currentDelay = next.immediate ? .zero : .milliseconds(250)
      }
    }
    .cancellable(id: CancelID.refresh, cancelInFlight: true)
  }

  /// Upper bound on directories one attention refresh may query.
  static let attentionDirectoryLimit = 8

  /// Directories that can actually hold a pending request. Every
  /// location-scoped read makes the server boot that directory's full
  /// service graph (MCP servers, watchers, plugins) and keep it for an hour,
  /// so asking about all historical directories on each Home refresh once
  /// booted 152 graphs and ~900 child processes. A request can only pend
  /// inside a booted graph, and a session blocked on one is still running,
  /// so running roots, roots already flagged, and the open session cover it.
  static func attentionDirectories(_ state: State) -> [String] {
    let busy = state.busySessionIDs
    let executing: Set<String>
    if state.runningJobs.isEmpty {
      executing = busy
    } else if state.activeSessionIDs.isEmpty {
      executing = []
    } else {
      executing = state.parentSources.busy(state.activeSessionIDs)
    }
    let openID = state.sessionDetail?.session?.id
    // Keep waiting, open, and execution-active roots strictly ahead of
    // job-only roots so newer background jobs cannot evict them from the cap.
    func isPrimary(_ id: String) -> Bool {
      state.attentionSessionIDs.contains(id) || id == openID || executing.contains(id)
    }
    let hot = state.sessions
      .filter { isPrimary($0.id) || busy.contains($0.id) }
      .sorted { lhs, rhs in
        let lhsPrimary = isPrimary(lhs.id)
        let rhsPrimary = isPrimary(rhs.id)
        if lhsPrimary != rhsPrimary { return lhsPrimary }
        return lhs.updatedAt > rhs.updatedAt
      }
    var seen: Set<String> = []
    return hot.compactMap { seen.insert($0.directory).inserted ? $0.directory : nil }
      .prefix(attentionDirectoryLimit)
      .map { $0 }
  }

  func refreshAttention(_ state: State) -> Effect<Action> {
    let server = state.server
    let roots = state.sessions
    let directories = Self.attentionDirectories(state)
    let fetchBreakdown = openCodeClient.homeAttentionBreakdown
    let fetchAttention = openCodeClient.homeAttention
    let board = voiceSessionBoard
    return .run { send in
      try await clock.sleep(for: .milliseconds(150))
      if let fetchBreakdown {
        if let result = try? await fetchBreakdown(server, roots, directories) {
          await send(.sidebar(.attentionBreakdownRefreshed(serverID: server.persistenceID, attention: result)))
          board.attentionRead(server.persistenceID, true)
        } else if !Task.isCancelled {
          board.attentionRead(server.persistenceID, false)
        }
      } else if let sessionIDs = try? await fetchAttention(server, roots, directories) {
        await send(.attentionRefreshed(sessionIDs))
        board.attentionRead(server.persistenceID, true)
      } else if !Task.isCancelled {
        // Kept rows stay on screen, but the delegator reports them as unknown.
        board.attentionRead(server.persistenceID, false)
      }
    }
    .cancellable(id: CancelID.attention, cancelInFlight: true)
  }

  /// Tracks server-wide running-jobs baseline sync independently of
  /// `noticeReadiness`, plus whether a read is in flight so `purgeSession`
  /// records session tombstones only while a response can race it. Ignored by
  /// `==`, matching `SnapshotRefreshGate`.
  nonisolated final class JobsRefreshGate: Equatable, Sendable {
    enum Baseline: Equatable, Sendable {
      case needed
      case syncing
      case synced
      case unsupported
    }
    enum Outcome: Sendable {
      case synced
      case unsupported
      case transientFailure
    }
    private enum AncestryHold: Equatable, Sendable {
      case none
      /// Waiting for a foreground transcript load to settle before starting
      /// `resolveActiveAncestry` for an unattributed running-job owner.
      case paused(hasDeferredDone: Bool)
      /// A `resolveActiveAncestry` effect with `generation` is in flight (or
      /// has queued `activeAncestryResolved` when `delivering` is true).
      case inFlight(generation: Int, hasDeferredDone: Bool, delivering: Bool)

      var hasDeferredDone: Bool {
        switch self {
        case .none: false
        case let .paused(deferred), let .inFlight(_, deferred, _): deferred
        }
      }
    }
    private struct Storage: Sendable {
      var counter = 0
      var active: Int?
      var baseline: Baseline = .needed
      var hasDeferredDone = false
      var delivering = false
      var ancestry: AncestryHold = .none
    }
    private let storage = Mutex(Storage())

    static func == (_: JobsRefreshGate, _: JobsRefreshGate) -> Bool { true }

    var isInFlight: Bool { storage.withLock { $0.active != nil } }
    var isAwaitingAncestry: Bool { storage.withLock { $0.ancestry != .none } }
    var isAncestryPaused: Bool {
      storage.withLock {
        if case .paused = $0.ancestry { true } else { false }
      }
    }
    var baseline: Baseline { storage.withLock { $0.baseline } }

    /// Starts a read unless one is already in flight.
    func begin() -> Int? {
      storage.withLock { s in
        guard s.active == nil else { return nil }
        s.counter &+= 1
        s.active = s.counter
        s.baseline = .syncing
        s.hasDeferredDone = false
        s.delivering = false
        return s.counter
      }
    }

    /// Returns true when a Done notice should wait for the active jobs read or
    /// a running-jobs ancestry lookup (or either already-queued completion
    /// action) to resolve, ensuring completion is delivered even on empty or
    /// failed responses.
    func markDeferredDoneIfSyncing() -> Bool {
      storage.withLock { s in
        var deferred = false
        if s.active != nil {
          if s.baseline == .syncing {
            s.hasDeferredDone = true
            deferred = true
          } else if s.delivering {
            deferred = true
          }
        }
        switch s.ancestry {
        case .none:
          break
        case .paused:
          s.ancestry = .paused(hasDeferredDone: true)
          deferred = true
        case let .inFlight(generation, _, delivering):
          s.ancestry = .inFlight(generation: generation, hasDeferredDone: true, delivering: delivering)
          deferred = true
        }
        return deferred
      }
    }

    /// Starts (or replaces) a hold for an in-flight ancestry lookup that
    /// includes an unattributed running-job owner.
    func beginAncestryHold(hasDeferredDone: Bool) -> Int {
      storage.withLock { s in
        s.counter &+= 1
        s.ancestry = .inFlight(
          generation: s.counter,
          hasDeferredDone: s.ancestry.hasDeferredDone || hasDeferredDone,
          delivering: false
        )
        return s.counter
      }
    }

    /// Transfers an in-flight ancestry hold to a superseding
    /// `resolveActiveAncestry` request that cancels the prior one in flight.
    func adoptAncestryHold() -> Int? {
      storage.withLock { s in
        guard case let .inFlight(_, deferred, _) = s.ancestry else { return nil }
        s.counter &+= 1
        s.ancestry = .inFlight(generation: s.counter, hasDeferredDone: deferred, delivering: false)
        return s.counter
      }
    }

    /// Records a paused hold when `resolveActiveAncestry` steps aside for a
    /// foreground transcript load without cancelling an already-running lookup.
    func pauseAncestryHold(hasDeferredDone: Bool) {
      storage.withLock { s in
        switch s.ancestry {
        case .none:
          s.ancestry = .paused(hasDeferredDone: hasDeferredDone)
        case let .paused(existing):
          s.ancestry = .paused(hasDeferredDone: existing || hasDeferredDone)
        case let .inFlight(generation, existing, delivering):
          s.ancestry = .inFlight(
            generation: generation,
            hasDeferredDone: existing || hasDeferredDone,
            delivering: delivering
          )
        }
      }
    }

    /// Pauses an in-flight ancestry hold when `CancelID.activeAncestry` is
    /// cancelled for a foreground transcript load, preserving deferred Done
    /// notices until the load settles.
    func pauseAncestryHoldIfActive() {
      storage.withLock { s in
        guard case let .inFlight(_, deferred, _) = s.ancestry else { return }
        s.counter &+= 1
        s.ancestry = .paused(hasDeferredDone: deferred)
      }
    }

    /// Records completion of a held ancestry lookup if `generation` is still
    /// current and returns whether `activeAncestryResolved` should be sent.
    func recordAncestry(_ generation: Int, hasParents: Bool) -> Bool {
      storage.withLock { s in
        guard case let .inFlight(current, deferred, _) = s.ancestry, current == generation else {
          return false
        }
        let shouldDeliver = hasParents || deferred
        s.ancestry = shouldDeliver
          ? .inFlight(generation: generation, hasDeferredDone: deferred, delivering: true)
          : .none
        return shouldDeliver
      }
    }

    /// Clears the hold when the current held ancestry action is delivered.
    func markAncestryDelivered() -> Bool {
      storage.withLock { s in
        guard case .inFlight(_, _, true) = s.ancestry else { return false }
        s.ancestry = .none
        return true
      }
    }

    func finishAncestry(_ generation: Int) {
      storage.withLock { s in
        guard case let .inFlight(current, _, _) = s.ancestry, current == generation else { return }
        s.ancestry = .none
      }
    }

    /// Clears a paused ancestry hold, returning true if one was paused.
    func clearPausedAncestryHold() -> Bool {
      storage.withLock { s in
        guard case .paused = s.ancestry else { return false }
        s.ancestry = .none
        return true
      }
    }

    /// Cancels any active or paused ancestry hold, returning true if one was held.
    func clearAncestryHold() -> Bool {
      storage.withLock { s in
        guard s.ancestry != .none else { return false }
        s.ancestry = .none
        return true
      }
    }

    /// Records `outcome` if `generation` is still active and returns whether
    /// the caller should send `runningJobsRefreshed` (leaving `isInFlight`
    /// true until `finish` runs after the action is delivered).
    func record(_ generation: Int, outcome: Outcome, alwaysDeliver: Bool) -> Bool {
      storage.withLock { s in
        guard s.active == generation else { return false }
        switch outcome {
        case .synced: s.baseline = .synced
        case .unsupported: s.baseline = .unsupported
        case .transientFailure: s.baseline = .needed
        }
        let shouldDeliver = alwaysDeliver || s.hasDeferredDone
        s.hasDeferredDone = false
        s.delivering = shouldDeliver
        return shouldDeliver
      }
    }

    func markDelivered() {
      storage.withLock { s in
        s.delivering = false
      }
    }

    func finish(_ generation: Int) {
      storage.withLock { s in
        guard s.active == generation else { return }
        s.active = nil
        s.hasDeferredDone = false
        s.delivering = false
        if s.baseline == .syncing { s.baseline = .needed }
      }
    }

    func reset() {
      storage.withLock { s in
        s.counter &+= 1
        s.active = nil
        s.baseline = .needed
        s.hasDeferredDone = false
        s.delivering = false
        s.ancestry = .none
      }
    }
  }

  /// Best-effort server-wide read of running background jobs (`GET /api/experimental/job?status=running`).
  /// Older servers that return 404/405/501 clear any prior jobs and stop
  /// retrying until reconnect; transient failures leave live state intact and
  /// keep the baseline marked needed for the next snapshot refresh.
  func refreshRunningJobs(_ state: inout State) -> Effect<Action> {
    let gate = state.jobsRefreshGate
    guard let generation = gate.begin() else { return .none }
    // The new read postdates every job update and deletion already applied.
    if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
    if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
    let server = state.server
    let serverID = server.persistenceID
    let hadJobs = !state.runningJobs.isEmpty
    return .run { send in
      defer { gate.finish(generation) }
      do throws(OpenCodeClientError) {
        let working = try await openCodeClient.allRunningJobs(server).filter(\.isWorkingBackground)
        guard !Task.isCancelled else { return }
        guard gate.record(generation, outcome: .synced, alwaysDeliver: hadJobs || !working.isEmpty) else { return }
        await send(.runningJobsRefreshed(serverID: serverID, working))
      } catch {
        guard !Task.isCancelled else { return }
        if let code = error.statusCode, code == 404 || code == 405 || code == 501 {
          guard gate.record(generation, outcome: .unsupported, alwaysDeliver: hadJobs) else { return }
          await send(.runningJobsRefreshed(serverID: serverID, []))
        } else if gate.record(generation, outcome: .transientFailure, alwaysDeliver: false) {
          await send(.runningJobsRefreshed(serverID: serverID, nil))
        }
      }
    }
    .cancellable(id: CancelID.runningJobs, cancelInFlight: true)
  }

  @inline(never)
  private func reduceRunningJobsRefreshed(_ listed: [OpenCodeJob]?, into state: inout State) -> Effect<Action> {
    state.jobsRefreshGate.markDelivered()
    guard let listed else {
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if !state.deletedSessionsDuringJobsRefresh.isEmpty { state.deletedSessionsDuringJobsRefresh = [] }
      return flushDeferredDoneNotices(&state)
    }
    var jobs = Dictionary(
      listed.filter(\.isWorkingBackground).map { ($0.id, $0) },
      uniquingKeysWith: { _, new in new }
    )
    // Events that raced the read are newer than its snapshot.
    for (id, change) in state.jobChangesDuringRefresh {
      jobs[id] = change
    }
    if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
    if !state.deletedSessionsDuringJobsRefresh.isEmpty {
      let deleted = state.deletedSessionsDuringJobsRefresh
      state.deletedSessionsDuringJobsRefresh = []
      let parents = state.knownParents
      jobs = jobs.filter { _, job in !state.isJobInSessions(job, deleted, parents: parents) }
    }
    guard state.runningJobs != jobs else {
      if state.isConnected, hasUnattributedRunningJobOwner(state) {
        return state.jobsRefreshGate.isAwaitingAncestry
          ? flushDeferredDoneNotices(&state)
          : resolveActiveAncestry(state)
      }
      _ = state.jobsRefreshGate.clearAncestryHold()
      return flushDeferredDoneNotices(&state)
    }
    let previousDirectories = Self.attentionDirectories(state)
    state.runningJobs = jobs
    let parents = state.knownParents
    state.recordActiveAncestry(of: state.workingSessionIDs, parents: parents)
    let attention: Effect<Action> = state.isConnected
      && Set(Self.attentionDirectories(state)) != Set(previousDirectories)
      ? refreshAttention(state) : .none
    if !state.isConnected || !hasUnattributedRunningJobOwner(state) {
      _ = state.jobsRefreshGate.clearAncestryHold()
    }
    let ancestry = resolveActiveAncestry(state)
    let flush = state.jobsRefreshGate.isAwaitingAncestry ? .none : flushDeferredDoneNotices(&state)
    return .merge(attention, ancestry, flush)
  }

  func hasUnattributedRunningJobOwner(_ state: State, unattributed: Set<String>? = nil) -> Bool {
    guard !state.runningJobs.isEmpty else { return false }
    let unattributed = unattributed ?? state.unattributedActiveSessionIDs
    guard !unattributed.isEmpty else { return false }
    return state.runningJobs.values.contains {
      $0.isWorkingBackground && unattributed.contains($0.ownerSessionID)
    }
  }
}
