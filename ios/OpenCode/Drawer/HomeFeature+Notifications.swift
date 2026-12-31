import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceNotifications(into state: inout State, action: Action) -> Effect<Action> {
    let permission: NotificationPermission
    switch action {
    case let .notificationsLoaded(loaded, _):
      permission = loaded
    case let .notificationsChanged(changed, _, _):
      permission = changed
    default:
      return .none
    }
    guard permission == .enabled, state.notificationPermission != permission else { return .none }
    return .merge(registerForPush(state.server), publishAppBadge(state))
  }

  /// Removes this server's notifications a lost clear left behind: a read or
  /// archived session's, or an answered request's.
  func removeStaleNotifications(_ state: State) -> Effect<Action> {
    guard state.isConnected, state.snapshotLoaded, state.noticeReadiness == .settled else { return .none }
    let status = state.statusSnapshot()
    var read = Set<String>()
    for session in state.sessions where session.parentID == nil {
      if session.isArchived || !status.isUnread(session) {
        read.insert(session.id)
      }
    }
    let waiting = state.attentionSessionIDs
    let serverKey = state.server.persistenceID
    let readIDs = read
    let delivered = deliveredNotifications
    return .run { _ in await delivered.removeStale(serverKey, readIDs, waiting) }
  }

  /// Clears leftover `Always Notify` metadata pointing at this device's callback
  /// so an installed legacy notify plugin stops sending duplicate alerts.
  func clearLegacyAlwaysNotify(_ state: State) -> Effect<Action> {
    var ids: [String] = []
    for session in state.sessions where session.parentID == nil && session.alwaysNotify {
      ids.append(session.id)
    }
    guard !ids.isEmpty else { return .none }
    let server = state.server
    let sessionIDs = ids
    let sessionNotifications = sessionNotifications
    return .run { _ in await sessionNotifications.clearLegacyAlwaysNotify(server, sessionIDs) }
  }

  /// Shows Catch Up's count on the icon, once it can be trusted.
  func publishAppBadge(_ state: State, ledger: AppBadgeLedger? = nil) -> Effect<Action> {
    guard let ledger = ledger ?? state.appBadgeLedger else { return .none }
    let appIconBadge = appIconBadge
    let persistenceID = state.server.persistenceID
    return .run { _ in await appIconBadge.publish(ledger, persistenceID) }
  }

  /// Cheap COW input key for In-App Notices `.onChange` so high-frequency
  /// transcript actions short-circuit by buffer pointer without building a
  /// 50–500 entry `[String: InAppNoticeSignal.Session]` dictionary on every action.
  struct InAppNoticeInput: Equatable {
    var mode: InAppNoticeMode
    var isLive: Bool
    var server: OpenCodeServer?
    var sessions: [OpenCodeSession]
    var activeSessionIDs: Set<String>
    var parents: State.ParentSources
    var attentionSessionIDs: Set<String>
    var sessionReadDates: [String: Date]
    var manuallyUnreadSessionKeys: Set<String>
    var mutedSessionKeys: Set<String>

    static let off = Self(
      mode: .off, isLive: false, server: nil, sessions: [], activeSessionIDs: [],
      parents: .empty, attentionSessionIDs: [],
      sessionReadDates: [:], manuallyUnreadSessionKeys: [], mutedSessionKeys: []
    )

    var signal: InAppNoticeSignal {
      guard mode != .off, isLive, let server else { return .none }
      let status = State.StatusSnapshot(
        serverID: server.persistenceID,
        showsActivity: true,
        busy: parents.busy(activeSessionIDs),
        attention: attentionSessionIDs,
        mutedKeys: mutedSessionKeys,
        manuallyUnreadKeys: manuallyUnreadSessionKeys,
        readDates: sessionReadDates
      )
      var signals: [String: InAppNoticeSignal.Session] = [:]
      signals.reserveCapacity(sessions.count)
      for session in sessions where session.parentID == nil && !session.isArchived && !status.isMuted(session.id) {
        let indicator = status.indicator(for: session)
        signals[session.id] = .init(
          title: session.title,
          needsInput: indicator == .attention,
          unread: indicator.isUnreadLike,
          idle: session.idleMilliseconds,
          suppressedUnread: indicator == .running && status.isUnread(session)
        )
      }
      return InAppNoticeSignal(isLive: true, sessions: signals)
    }
  }

  /// Home's live state as In-App Notices reads it; nothing while it's off.
  func noticeInput(_ state: State) -> InAppNoticeInput {
    var copy = state
    return noticeInput(&copy)
  }

  func noticeInput(_ state: inout State) -> InAppNoticeInput {
    let mode = noticeMode(&state)
    guard mode != .off else { return .off }
    let isLive = state.isConnected && state.hasConnected && state.snapshotLoaded && state.noticeReadiness == .settled
    guard isLive else {
      return InAppNoticeInput(
        mode: mode, isLive: false, server: state.server,
        sessions: [], activeSessionIDs: [], parents: .empty,
        attentionSessionIDs: [], sessionReadDates: [:], manuallyUnreadSessionKeys: [], mutedSessionKeys: []
      )
    }
    return InAppNoticeInput(
      mode: mode,
      isLive: true,
      server: state.server,
      sessions: state.sessions,
      activeSessionIDs: state.workingSessionIDs,
      parents: state.parentSources,
      attentionSessionIDs: state.attentionSessionIDs,
      sessionReadDates: state.sessionReadDates,
      manuallyUnreadSessionKeys: state.manuallyUnreadSessionKeys,
      mutedSessionKeys: state.mutedSessionKeys
    )
  }

  /// Off wherever the drawer button can't show the label.
  func noticeMode(_ state: inout State) -> InAppNoticeMode {
    inAppNoticeSettings.mode().effective(showsDrawerLabel: state.showsDrawerLabel)
  }

  /// Most a session's events are remembered for, so repeats stay quiet.
  static let noticedEventLimit = 200

  /// Re-evaluates deferred Done notices once an in-flight running-jobs
  /// baseline read resolves (including empty or failed responses).
  func flushDeferredDoneNotices(_ state: inout State) -> Effect<Action> {
    guard !state.pendingDoneNoticeIdle.isEmpty else { return .none }
    let input = noticeInput(&state)
    guard input.isLive else { return .none }
    return inAppNoticeSignalChanged(from: input, to: input, state: &state)
  }

  func inAppNoticeSignalChanged(from oldInput: InAppNoticeInput, to newInput: InAppNoticeInput, state: inout State) -> Effect<Action> {
    let mode = newInput.mode
    let old = oldInput.signal
    let new = newInput.signal
    // Turned off, or answered and read anywhere: what it named goes.
    var cleared = false
    if var notice = state.inAppNotice, mode == .off || new.isLive {
      notice.events.removeAll { mode == .off || !new.stillHolds($0) }
      if notice.events.isEmpty {
        state.inAppNotice = nil
        cleared = true
      } else {
        state.inAppNotice = notice
      }
    }
    if new.isLive {
      // A request answered may come back later as a new one.
      state.noticedEvents.removeAll { key in
        key.hasPrefix("input|") && new.sessions[String(key.dropFirst("input|".count))]?.needsInput != true
      }
    }

    var candidates = InAppNoticeSignal.events(from: old, to: new)
    if mode == .off || !new.isLive {
      if !state.pendingDoneNoticeIdle.isEmpty { state.pendingDoneNoticeIdle = [:] }
    } else if old.isLive {
      // Remember a newer idle watermark suppressed by ongoing background work
      // so the Done notice still fires once the last job ends if still unread.
      for (id, session) in new.sessions where session.suppressedUnread {
        guard let before = old.sessions[id],
              let idle = session.idle,
              before.idle.map({ idle > $0 }) ?? true
        else { continue }
        state.pendingDoneNoticeIdle[id] = idle
      }
      // Hold Done candidates while a running-jobs baseline read is in flight
      // so a job that started before reconnect cannot be announced as Done
      // (and deduplicated) before hydration finishes.
      let hasDoneCandidate = candidates.contains { $0.event.kind == .done }
      let deferForJobsSync = (hasDoneCandidate || !state.pendingDoneNoticeIdle.isEmpty)
        && state.jobsRefreshGate.markDeferredDoneIfSyncing()
      if deferForJobsSync {
        candidates.removeAll { candidate in
          guard candidate.event.kind == .done else { return false }
          if let idle = new.sessions[candidate.event.sessionID]?.idle {
            state.pendingDoneNoticeIdle[candidate.event.sessionID] = idle
          }
          return true
        }
        for (id, pendingIdle) in state.pendingDoneNoticeIdle {
          guard let session = new.sessions[id],
                session.suppressedUnread || session.needsInput || (session.unread && session.idle == pendingIdle)
          else {
            state.pendingDoneNoticeIdle[id] = nil
            continue
          }
        }
      } else if !state.pendingDoneNoticeIdle.isEmpty {
        let existingKeys = Set(candidates.map(\.key))
        for (id, pendingIdle) in state.pendingDoneNoticeIdle.sorted(by: { $0.key < $1.key }) {
          guard let session = new.sessions[id] else {
            state.pendingDoneNoticeIdle[id] = nil
            continue
          }
          if session.suppressedUnread || session.needsInput { continue }
          state.pendingDoneNoticeIdle[id] = nil
          let key = "done|\(id)|\(pendingIdle)"
          if session.unread, session.idle == pendingIdle, !existingKeys.contains(key) {
            candidates.append((.init(sessionID: id, title: session.title, kind: .done), key))
          }
        }
      }
    }

    let openIDs = state.openSessionIDs
    let canShow = state.canShowInAppNotice
    var fresh: [InAppNotice.Event] = []
    for (event, key) in candidates where !state.noticedEvents.contains(key) {
      // Passed over now (the drawer open, the session on screen) is passed
      // over for good: it never turns up late.
      state.noticedEvents.append(key)
      guard mode.shows(event.kind), !openIDs.contains(event.sessionID), canShow else { continue }
      fresh.append(event)
    }
    if state.noticedEvents.count > Self.noticedEventLimit {
      state.noticedEvents.removeFirst(state.noticedEvents.count - Self.noticedEventLimit)
    }
    // A new notice's timer replaces the old one in flight.
    guard !fresh.isEmpty else { return cleared ? .cancel(id: CancelID.inAppNotice) : .none }

    var notice = state.inAppNotice ?? {
      state.inAppNoticeGeneration += 1
      return InAppNotice(id: state.inAppNoticeGeneration, events: [])
    }()
    let added = notice.merge(fresh)
    state.inAppNotice = notice
    guard !added.isEmpty else { return .none }
    let urgent = added.contains { $0.kind == .needsInput }
    // A call has its own sounds.
    let inCall = state.sessionDetail?.voice.map { !$0.phase.isTerminal } ?? false
    // With several windows (Multiple Windows), only the one in use speaks up.
    if sceneWindow.isFront {
      if urgent, !inCall { haptics.play(.attention) }
      if !inCall, experimentalFeatures(.soundEffects) { soundEffects.play(urgent ? .needsInput : .replyDone) }
      accessibilityAnnouncer.announce(notice.announcement, urgent)
    }
    let id = notice.id, hold = notice.hold
    return .run { send in
      try await clock.sleep(for: hold)
      await send(.inAppNoticeExpired(id: id))
    }
    .cancellable(id: CancelID.inAppNotice, cancelInFlight: true)
  }
}
