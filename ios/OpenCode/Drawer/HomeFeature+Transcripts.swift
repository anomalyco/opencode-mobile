import ComposableArchitecture
import Foundation

extension HomeFeature {
  /// Stops speculative drawer, prefetch and active-ancestry reads so the selected
  /// session's own foreground requests have the connection to themselves.
  func cancelBackgroundTranscriptReads(
    _ state: inout State,
    including extraSessionIDs: Set<String> = []
  ) -> Effect<Action> {
    let activeIDs = Set(state.backgroundTranscriptReads.keys)
    let cancelledCached = activeIDs.subtracting(extraSessionIDs)
    let refreshing = activeIDs.union(extraSessionIDs)
    for read in state.backgroundTranscriptReads.values { read.cancel() }
    state.backgroundTranscriptReads.removeAll()
    for sessionID in activeIDs {
      if var slot = state.transcriptSlots[sessionID] {
        slot.cancel()
        state.transcriptSlots[sessionID] = slot
      }
    }
    for sessionID in cancelledCached where state.transcriptCache[sessionID] != nil {
      state.markTranscriptDirty(sessionID)
    }
    for sessionID in extraSessionIDs {
      state.invalidateTranscriptSlot(sessionID)
    }
    let cancelCached = refreshing.sorted().map { Effect<Action>.cancel(id: CancelID.cachedTranscript($0)) }
    state.jobsRefreshGate.pauseAncestryHoldIfActive()
    return .merge(
      [
        .cancel(id: CancelID.prefetch),
        .cancel(id: CancelID.activeAncestry),
      ] + cancelCached
    )
  }

  /// Drops an in-flight background read for a session without a cached window
  /// so a live event or status/idle transition never lets `sessionTapped` adopt
  /// a snapshot that predates the change.
  func cancelUncachedBackgroundRead(_ state: inout State, sessionID: String) -> Effect<Action> {
    guard state.transcriptCache[sessionID] == nil,
          let read = state.backgroundTranscriptReads[sessionID] else { return .none }
    // A followed run's terminal reply is a real demand, not a speculative
    // preflight: keep the read on the wire (marked dirty by its caller so the
    // answer is stale and non-adoptable), and let its completion spend the
    // same bounded one-shot follow-up as a cached read.
    if sessionActivityAwaitsFinalReply(state, sessionID: sessionID),
       state.sessions.contains(where: { $0.id == sessionID }),
       !state.recentlyDeletedIDs.contains(sessionID) {
      return .none
    }
    state.backgroundTranscriptReads.removeValue(forKey: sessionID)
    read.cancel()
    state.transcriptSlots[sessionID] = nil
    return .cancel(id: CancelID.cachedTranscript(sessionID))
  }

  /// Re-triggers unresolved active ancestry discovery and refreshes Catch Up's
  /// cached preview card once a foreground transcript load settles.
  func settleForegroundTranscriptLoad(_ state: inout State) -> Effect<Action> {
    guard state.isConnected, !state.isInitialTranscriptInFlight else { return .none }
    let ancestry = resolveActiveAncestry(state)
    let flush = state.jobsRefreshGate.clearPausedAncestryHold()
      ? flushDeferredDoneNotices(&state)
      : .none
    return .merge(
      ancestry,
      flush,
      refreshCatchUpPreview(&state),
      resumeSessionActivityRunEndRead(&state)
    )
  }

  /// Catch Up's next card is a preview rendered from `transcriptCache`: once
  /// the open card's foreground read settles, refresh a cached preview that's
  /// no longer current. Uncached previews are warmed by `prefetchTranscripts`.
  func refreshCatchUpPreview(_ state: inout State) -> Effect<Action> {
    guard let previewID = state.catchUpPreviewID,
          state.transcriptCache[previewID] != nil else { return .none }
    return refreshCachedTranscript(&state, previewID)
  }

  /// Keeps a paused running-jobs ancestry hold only while connected, a
  /// foreground transcript load is actually in flight, and an unattributed
  /// running-job owner remains; otherwise resumes the lookup or releases and
  /// flushes deferred Done notices.
  func reconcilePausedAncestryHold(_ state: inout State) -> Effect<Action> {
    guard state.jobsRefreshGate.isAncestryPaused else { return .none }
    guard state.isConnected, hasUnattributedRunningJobOwner(state) else {
      return state.jobsRefreshGate.clearPausedAncestryHold()
        ? flushDeferredDoneNotices(&state)
        : .none
    }
    guard !state.isInitialTranscriptInFlight else { return .none }
    return resolveActiveAncestry(state)
  }

  /// Resolves unknown parent chains for active sessions after the snapshot
  /// publishes, stepping aside while the foreground session loads its own
  /// transcript so ancestry metadata reads never hold up the list or a switch.
  func resolveActiveAncestry(_ state: State) -> Effect<Action> {
    guard state.isConnected else { return .none }
    let unattributed = state.unattributedActiveSessionIDs
    guard !unattributed.isEmpty else { return .none }
    let gate = state.jobsRefreshGate
    let holdsForJob = hasUnattributedRunningJobOwner(state, unattributed: unattributed)
    if state.isInitialTranscriptInFlight {
      if holdsForJob {
        gate.pauseAncestryHold(hasDeferredDone: !state.pendingDoneNoticeIdle.isEmpty)
      }
      return .none
    }
    let server = state.server
    let roots = state.sessions.map(\.id)
    let client = openCodeClient
    let ancestryGeneration = holdsForJob
      ? gate.beginAncestryHold(hasDeferredDone: !state.pendingDoneNoticeIdle.isEmpty)
      : gate.adoptAncestryHold()
    let policy = NetworkRetry.currentPolicy(default: .request)
    return .run { [clock] send in
      defer {
        if let ancestryGeneration { gate.finishAncestry(ancestryGeneration) }
      }
      let parents: [String: String] = (try? await NetworkRetry.run(
        policy,
        idempotency: .idempotent,
        label: "GET /api/session/{id} (activeAncestry)",
        clock: clock,
        operation: { _ throws(OpenCodeClientError) in
          do {
            return try await NetworkRetry.$policy.withValue(.once) {
              try await client.activeSessionParents(server, unattributed, roots)
            }
          } catch let error as OpenCodeClientError {
            throw error
          } catch {
            throw OpenCodeClientError(message: "Couldn’t load active session ancestry")
          }
        }
      )) ?? [:]
      guard !Task.isCancelled else { return }
      if let ancestryGeneration {
        guard gate.recordAncestry(ancestryGeneration, hasParents: !parents.isEmpty) else { return }
      } else {
        guard !parents.isEmpty else { return }
      }
      await send(.activeAncestryResolved(parents))
    }
    .cancellable(id: CancelID.activeAncestry, cancelInFlight: true)
  }

  /// Reads a session's transcript again, outside the open one, so opening it
  /// shows what's new at once: one read per session at a time. A copy the
  /// live stream already keeps current is skipped; a read wanted now (the
  /// drawer opening, a finger on a row) joins one already in flight instead
  /// of restarting it, or starts one with a preflight a tap can adopt.
  func refreshCachedTranscript(
    _ state: inout State,
    _ sessionID: String,
    followUp: Bool = false
  ) -> Effect<Action> {
    guard sessionID != state.topDetail?.session?.id,
          sessionID != state.sessionDetail?.session?.id,
          state.sessions.contains(where: { $0.id == sessionID }),
          !state.recentlyDeletedIDs.contains(sessionID) else { return .none }
    if state.cachedTranscriptIsCurrent(sessionID) { return .none }
    // Offline (or reconnecting), a read would only wait out retries; mark the
    // copy stale for the next demand once connected.
    guard !state.isInitialTranscriptInFlight, state.isConnected else {
      state.markTranscriptDirty(sessionID)
      return .none
    }
    var slot = state.transcriptSlots[sessionID] ?? SyncSlot()
    var decision = slot.begin(epoch: state.streamEpoch)
    if case .current = decision {
      // The slot's stamp matches, but the copy is not current (the stream is
      // not live or there is no cached copy): move the slot on so it reads.
      slot.markDirty()
      decision = slot.begin(epoch: state.streamEpoch)
    }
    state.transcriptSlots[sessionID] = slot
    switch decision {
    case .current:
      return .none
    case .join:
      // A fresh demand joining an in-flight follow-up earns its own one-shot
      // follow-up again if that read still answers stale.
      if !followUp, let existing = state.backgroundTranscriptReads[sessionID] {
        state.backgroundTranscriptReads[sessionID] = .fetching(existing.preflight, followUp: false)
      }
      return .none
    case .start:
      if let existing = state.backgroundTranscriptReads.removeValue(forKey: sessionID) {
        existing.cancel()
      }
      let server = state.server
      let preflight = openCodeClient.beginTranscript(server, sessionID, SessionFeature.initialFetchLimit, false)
      state.backgroundTranscriptReads[sessionID] = .fetching(preflight, followUp: followUp)
      return .run { send in
        let items: [OpenCodeTranscriptItem]?
        if let preflight {
          let outcome = await preflight.value(cancelIfUnadopted: true)
          items = try? outcome.result.get()
        } else {
          items = try? await openCodeClient.transcript(server, sessionID, SessionFeature.initialFetchLimit)
        }
        guard !Task.isCancelled else { return }
        await send(.cachedTranscriptRefreshed(sessionID: sessionID, items: items))
      }
      .cancellable(id: CancelID.cachedTranscript(sessionID), cancelInFlight: true)
    }
  }

  /// Warm the transcript cache for the rows most likely to be opened next, so
  /// the first tap renders instantly instead of waiting a round trip. Only the
  /// top few are ever fetched, so the cache stays bounded to the hot set plus
  /// whatever was actually opened. Staggered so it never competes with the
  /// snapshot or an open session's own fetch.
  func prefetchTranscripts(_ state: State) -> Effect<Action> {
    // Keep speculative history off the connection while an initial or
    // foreground transcript request is in flight, and off a server that
    // isn't answering (the reconnect's snapshot prefetches again).
    guard !state.isInitialTranscriptInFlight, state.isConnected else { return .none }
    let openIDs = Set([
      state.sessionDetail?.session?.id,
      state.topDetail?.session?.id,
      state.selectedTranscriptFetch?.sessionID,
    ].compactMap { $0 })
    let byID = Dictionary(state.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let targets: [String]
    if let catchUp = state.catchUp {
      targets = Array(
        catchUp.queue
          .filter {
            byID[$0] != nil && state.transcriptCache[$0] == nil
              && state.backgroundTranscriptReads[$0] == nil && !openIDs.contains($0)
          }
          .prefix(Self.prefetchCount)
      )
    } else {
      targets = state.sessionsByPriority()
        .prefix(Self.prefetchCount)
        .filter {
          state.transcriptCache[$0.id] == nil
            && state.backgroundTranscriptReads[$0.id] == nil && !openIDs.contains($0.id)
        }
        .map(\.id)
    }
    guard !targets.isEmpty else { return .none }
    let server = state.server
    return .run { send in
      for (index, sessionID) in targets.enumerated() {
        if index > 0 { try await clock.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled else { return }
        guard let items = try? await openCodeClient.transcript(server, sessionID, SessionFeature.initialFetchLimit) else {
          guard !Task.isCancelled else { return }
          continue
        }
        guard !Task.isCancelled else { return }
        await send(.transcriptPrefetched(sessionID: sessionID, items: items))
      }
    }
    .cancellable(id: CancelID.prefetch, cancelInFlight: true)
  }

  func selectedTranscript(
    server: OpenCodeServer,
    sessionID: String
  ) async -> (Result<[OpenCodeTranscriptItem], OpenCodeClientError>, SessionFeature.AuthoritativeRefresh.PageCursor?) {
    let capture = TranscriptContextCapture()
    let result: Result<[OpenCodeTranscriptItem], OpenCodeClientError> = await TranscriptContextCapture.$current.withValue(capture) {
      do throws(OpenCodeClientError) {
        return .success(try await openCodeClient.transcript(server, sessionID, SessionFeature.firstFrameFetchLimit))
      } catch {
        return .failure(error)
      }
    }
    return (result, capture.take()?.pageCursor)
  }

  /// Routed through the session screen so it records the receipt as its own.
  func acknowledgeShownSubagent(_ sessionID: String, idle: Int64, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      do {
        try await openCodeClient.viewSession(server, sessionID, idle)
        await send(.sessionDetail(.presented(.viewAcknowledged(sessionID: sessionID, idle: idle))))
      } catch {
        AppLog.network.notice("Subagent view receipt failed: \(OpenCodeClient.logDescription(error))")
      }
    }
    .cancellable(id: CancelID.viewReceipt(sessionID), cancelInFlight: true)
  }

  /// Settles a deferred uncached open's local read mark, seen watermark, and
  /// `POST /view` receipt once both Frame 1 has committed and a fresh, error-free
  /// transcript is in place (leaving failed or unrendered loads unread on both
  /// phone and server until a later retry or foreground refresh succeeds).
  func acknowledgeInitialViewIfReady(_ state: inout State) -> Effect<Action> {
    guard let detail = state.sessionDetail,
          detail.awaitsInitialViewReceipt,
          detail.hasRenderedFirstContentFrame,
          detail.initialTranscriptIsFresh,
          detail.loadError == nil,
          let sessionID = detail.session?.id else { return .none }
    state.sessionDetail?.awaitsInitialViewReceipt = false
    guard detail.readsOnView,
          let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
    state.markReadLocally(session)
    state.syncSeenItemsFromOpenDetail(sessionID: sessionID)
    return acknowledgeView(session, server: state.server)
  }

  func acknowledgeView(_ session: OpenCodeSession, server: OpenCodeServer) -> Effect<Action> {
    guard let idle = session.idleMilliseconds else { return .none }
    return .run { send in
      do {
        try await openCodeClient.viewSession(server, session.id, idle)
        await send(.viewAcknowledged(sessionID: session.id, idle: idle))
      } catch { /* Keep the server unread state until an acknowledgment succeeds. */ }
    }
    .cancellable(id: CancelID.viewReceipt(session.id), cancelInFlight: true)
  }
}
