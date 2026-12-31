import ComposableArchitecture
import Foundation

/// Actions for the client-owned sidebar preferences, custom sections,
/// collapse state, and Hide/Unhide.
nonisolated enum SidebarAction: Equatable, Sendable {
  case setSort(SidebarSort)
  case setGroupBy(SidebarGroupBy)
  case toggleShowTime
  case toggleShowProject
  case toggleShowServer
  case toggleShowCount
  case toggleActionPin
  case toggleActionMarkRead
  case setActionHide(SidebarHideAction)
  case toggleSectionCollapsed(String)
  case hideSession(sessionID: String, choice: SidebarHideChoice)
  case hideAll(serverID: String, sectionID: String?, sessionIDs: [String], choice: SidebarHideChoice)
  case markAllRead(serverID: String, sessionIDs: [String])
  case moveManualSession(sessionID: String, delta: Int)
  case promptNewSection(initialSessionID: String?)
  case promptRenameSection(sectionID: String)
  case dismissSectionPrompt
  /// Carries `kind` so SwiftUI dismissing the alert before invoking the submit
  /// button cannot drop the submission.
  case submitSectionPrompt(kind: SidebarSectionPrompt.Kind, name: String)
  case deleteSection(String)
  case assignSessionToSection(sessionID: String, sectionID: String?)
  case newSessionInProject(projectID: String)
  case listOptionsShown(Bool)
  case hidePromptShown(sessionID: String?)
  case attentionBreakdownRefreshed(serverID: String, attention: OpenCodeAttention)
  case pruneHiddenSessions

  /// Session ID that may live only in `sessionPages.search` and should be
  /// adopted before reducing this action.
  var adoptableSessionID: String? {
    switch self {
    case let .hideSession(id, _),
         let .moveManualSession(id, _),
         let .assignSessionToSection(id, _):
      id
    case let .hidePromptShown(id?),
         let .promptNewSection(id?):
      id
    default:
      nil
    }
  }
}

extension HomeFeature.State {
  var sidebarPreferences: SidebarPreferences { sidebarBox.preferences.wrappedValue }
  var sidebarSections: [SidebarSection] { sidebarBox.sections.wrappedValue }
  var sidebarHiddenEntries: [String: SidebarHiddenEntry] { sidebarBox.hiddenEntries.wrappedValue }
  var sidebarManualOrder: [String: [String]] { sidebarBox.manualOrder.wrappedValue }
  var sidebarCollapsedIDs: [String: Set<String>] { sidebarBox.collapsedIDs.wrappedValue }
  var sidebarNeedsAttentionOnly: Bool { sidebarBox.needsAttentionOnly.wrappedValue }

  var sidebarUI: SidebarUIState {
    get { sidebarBox.ui }
    set { sidebarBox.ui = newValue }
  }

  /// Effective hidden entries for this server, combining `sidebarHiddenEntries`
  /// with legacy `hiddenSessionKeys` (treated as `.forever`).
  var effectiveHiddenEntries: [String: SidebarHiddenEntry] {
    let prefix = server.persistenceID + "|"
    var result: [String: SidebarHiddenEntry] = [:]
    for key in hiddenSessionKeys where key.hasPrefix(prefix) {
      result[String(key.dropFirst(prefix.count))] = .forever
    }
    for (key, entry) in sidebarHiddenEntries where key.hasPrefix(prefix) {
      result[String(key.dropFirst(prefix.count))] = entry
    }
    return result
  }

  /// Collapsed section IDs for the current server.
  var currentCollapsedSectionIDs: Set<String> {
    sidebarCollapsedIDs[server.persistenceID] ?? []
  }

  /// Whether `DrawerPinDrag`'s uniform-row-stride geometry applies to the
  /// current sidebar configuration.
  func supportsPinDrag(serverCount: Int) -> Bool {
    let prefs = sidebarPreferences
    let groupBy = prefs.effectiveGroupBy
    let showsServer = prefs.showServer && serverCount > 1
    let prefix = server.persistenceID + "|"
    let hasUserSectionOnServer = sidebarSections.contains { sec in
      sec.sessionKeys.contains { $0.hasPrefix(prefix) }
    }
    guard prefs.sort == .recent,
          groupBy == .none || groupBy == .status,
          !prefs.showProject,
          !showsServer,
          !hasUserSectionOnServer
    else { return false }
    guard search.isEmpty else { return true }
    let collapsed = currentCollapsedSectionIDs
    guard !SidebarSectionID.isCollapsed(SidebarSectionID.pinned, in: collapsed) else { return false }
    switch groupBy {
    case .none:
      return !SidebarSectionID.isCollapsed(SidebarSectionID.main, in: collapsed)
    case .status:
      return !SidebarSectionID.isCollapsed(SidebarSectionID.statusNeedsYou, in: collapsed)
        && !SidebarSectionID.isCollapsed(SidebarSectionID.statusRunning, in: collapsed)
        && !SidebarSectionID.isCollapsed(SidebarSectionID.statusIdle, in: collapsed)
    case .project:
      return false
    }
  }

  /// Single shared projection used by both `DrawerListModel` and
  /// `SessionKeyboardShortcuts` so visible order never drifts.
  /// `pinnedIDsOverride` accepts raw session IDs (without the `serverID|` prefix).
  func sidebarProjection(
    selectedSessionID: String?,
    serverCount: Int,
    hasLeadingShortcuts: Bool,
    status: StatusSnapshot? = nil,
    now: Date,
    pinnedIDsOverride: [String]? = nil
  ) -> SidebarProjection.Output {
    let prefix = server.persistenceID + "|"
    let pinnedIDs = pinnedIDsOverride ?? pinnedSessionKeys.compactMap {
      $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil
    }
    return SidebarProjection.build(SidebarProjection.Input(
      server: server,
      serverCount: max(serverCount, 1),
      sessions: sidebarCandidateSessions,
      projects: projects,
      pinnedIDs: pinnedIDs,
      hiddenEntries: effectiveHiddenEntries,
      userSections: sidebarSections,
      manualOrder: sidebarManualOrder[server.persistenceID] ?? [],
      collapsedIDs: currentCollapsedSectionIDs,
      preferences: sidebarPreferences,
      needsAttentionOnly: ExperimentalFeature.sidebarNeedsAttentionOnly.isActive(sidebarNeedsAttentionOnly),
      status: status ?? statusSnapshot(),
      questionSessionIDs: sidebarUI.questionSessionIDs,
      selectedSessionID: selectedSessionID,
      search: search,
      hasLeadingShortcuts: hasLeadingShortcuts,
      now: now
    ))
  }

  /// The custom section currently containing `sessionID`, if any.
  func sidebarSectionID(for sessionID: String) -> String? {
    let key = sessionKey(sessionID)
    return sidebarSections.first(where: { $0.sessionKeys.contains(key) })?.id
  }

  /// Earliest timed-hide deadline on the current server, if any.
  var nextHiddenExpiry: Date? {
    let entries = sidebarHiddenEntries
    guard !entries.isEmpty else { return nil }
    let prefix = server.persistenceID + "|"
    var earliest: Date?
    for (key, entry) in entries where key.hasPrefix(prefix) {
      if case let .until(deadline) = entry {
        if let current = earliest {
          if deadline < current { earliest = deadline }
        } else {
          earliest = deadline
        }
      }
    }
    return earliest
  }

  /// Clears both `sidebarHiddenEntries` and legacy `hiddenSessionKeys` for
  /// `sessionID`. Returns true if the session was hidden.
  @discardableResult
  mutating func clearHiddenSession(_ sessionID: String) -> Bool {
    let key = sessionKey(sessionID)
    var removed = false
    if hiddenSessionKeys.contains(key) {
      $hiddenSessionKeys.withLock { _ = $0.remove(key) }
      removed = true
    }
    if sidebarHiddenEntries[key] != nil {
      sidebarBox.hiddenEntries.withLock { _ = $0.removeValue(forKey: key) }
      removed = true
    }
    return removed
  }

  /// Removes all sidebar-local records for a deleted session.
  mutating func purgeSidebarRecords(for sessionID: String) {
    let serverID = server.persistenceID
    let key = sessionKey(sessionID)
    if sidebarUI.hidePromptSessionID == sessionID { sidebarUI.hidePromptSessionID = nil }
    if sidebarUI.questionSessionIDs.contains(sessionID) { sidebarUI.questionSessionIDs.remove(sessionID) }
    if sidebarHiddenEntries[key] != nil {
      sidebarBox.hiddenEntries.withLock { _ = $0.removeValue(forKey: key) }
    }
    if sidebarSections.contains(where: { $0.sessionKeys.contains(key) }) {
      sidebarBox.sections.withLock { sections in
        for idx in sections.indices { sections[idx].sessionKeys.removeAll { $0 == key } }
      }
    }
    if sidebarManualOrder[serverID]?.contains(sessionID) == true {
      sidebarBox.manualOrder.withLock { map in
        map[serverID]?.removeAll { $0 == sessionID }
        if map[serverID]?.isEmpty == true { map[serverID] = nil }
      }
    }
  }

  /// Wakes expired timed hides and replied `untilReply` hides, marking replied
  /// sessions unread unless currently selected. Returns the session IDs marked
  /// unread so the caller can cancel in-flight view receipts.
  @discardableResult
  mutating func pruneHiddenSessions(at now: @autoclosure () -> Date) -> [String] {
    let entries = sidebarHiddenEntries
    guard !entries.isEmpty else { return [] }
    let prefix = server.persistenceID + "|"
    guard entries.keys.contains(where: { $0.hasPrefix(prefix) }) else { return [] }
    let (unhideKeys, markUnreadIDs) = SidebarHideRules.expiredOrReplied(
      serverID: server.persistenceID,
      entries: entries,
      sessions: sessions,
      status: statusSnapshot(),
      selectedSessionID: sessionDetail?.session?.id,
      now: now()
    )
    if !unhideKeys.isEmpty {
      sidebarBox.hiddenEntries.withLock { map in
        for key in unhideKeys { map.removeValue(forKey: key) }
      }
      let legacyOverlap = unhideKeys.filter(hiddenSessionKeys.contains)
      if !legacyOverlap.isEmpty {
        $hiddenSessionKeys.withLock { keys in
          for key in legacyOverlap { keys.remove(key) }
        }
      }
    }
    var woken: [String] = []
    for id in markUnreadIDs {
      if let session = sessions.first(where: { $0.id == id }) {
        markAllReceipts[id] = nil
        markUnreadLocally(session)
        woken.append(id)
      }
    }
    return woken
  }
}

extension HomeFeature {
  /// Prunes expired/replied hidden sessions, cancels in-flight view receipts for
  /// any session woken unread, and schedules the next timed-hide deadline.
  /// Returns `.none` without touching `date.now` when this server has no
  /// hidden entries (unless `cancelIfEmpty` is true after a mutation).
  @inline(never)
  func pruneAndScheduleHidden(_ state: inout State, cancelIfEmpty: Bool = false) -> Effect<Action> {
    let woken = state.pruneHiddenSessions(at: now)
    let cancels = woken.map { Effect<Action>.cancel(id: CancelID.viewReceipt($0)) }
    let timer = scheduleNextHiddenExpiry(state, cancelIfEmpty: cancelIfEmpty)
    if cancels.isEmpty { return timer }
    return .merge(cancels + [timer])
  }

  @inline(never)
  func scheduleNextHiddenExpiry(_ state: State, cancelIfEmpty: Bool = false) -> Effect<Action> {
    guard let deadline = state.nextHiddenExpiry else {
      return cancelIfEmpty ? .cancel(id: CancelID.sidebarHideExpiry) : .none
    }
    let delay = max(0, deadline.timeIntervalSince(now))
    let clock = clock
    return .run { send in
      try await clock.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      await send(.sidebar(.pruneHiddenSessions))
    }
    .cancellable(id: CancelID.sidebarHideExpiry, cancelInFlight: true)
  }

  @inline(never)
  func reduceSidebar(into state: inout State, action: SidebarAction) -> Effect<Action> {
    func updatePrefs(_ mutate: (inout SidebarPreferences) -> Void) {
      var next = state.sidebarPreferences
      mutate(&next)
      guard next != state.sidebarPreferences else { return }
      state.sidebarBox.preferences.withLock { $0 = next }
    }

    switch action {
    case let .setSort(sort):
      guard state.sidebarPreferences.sort != sort else { return .none }
      haptics.play(.selection)
      updatePrefs { $0.sort = sort }
      return .none

    case let .setGroupBy(groupBy):
      let isManual = state.sidebarPreferences.sort == .manual
      let allowed = SidebarGroupBy.choices(for: state.sidebarPreferences.sort)
      guard allowed.contains(groupBy) else { return .none }
      let current = isManual ? state.sidebarPreferences.manualGroupBy : state.sidebarPreferences.groupBy
      guard current != groupBy else { return .none }
      haptics.play(.selection)
      updatePrefs {
        if isManual { $0.manualGroupBy = groupBy } else { $0.groupBy = groupBy }
      }
      return .none

    case .toggleShowTime:
      haptics.play(.selection)
      updatePrefs { $0.showTime.toggle() }
      return .none

    case .toggleShowProject:
      haptics.play(.selection)
      updatePrefs { $0.showProject.toggle() }
      return .none

    case .toggleShowServer:
      haptics.play(.selection)
      updatePrefs { $0.showServer.toggle() }
      return .none

    case .toggleShowCount:
      haptics.play(.selection)
      updatePrefs { $0.showCount.toggle() }
      return .none

    case .toggleActionPin:
      haptics.play(.selection)
      updatePrefs { $0.actions.pin.toggle() }
      return .none

    case .toggleActionMarkRead:
      haptics.play(.selection)
      updatePrefs { $0.actions.markRead.toggle() }
      return .none

    case let .setActionHide(hide):
      guard state.sidebarPreferences.actions.hide != hide else { return .none }
      haptics.play(.selection)
      updatePrefs { $0.actions.hide = hide }
      return .none

    case let .toggleSectionCollapsed(id):
      haptics.play(.selection)
      let serverID = state.server.persistenceID
      state.sidebarBox.collapsedIDs.withLock { map in
        var set = map[serverID] ?? []
        if !set.insert(id).inserted { set.remove(id) }
        map[serverID] = set.isEmpty ? nil : set
      }
      return .none

    case let .hideSession(sessionID, choice):
      state.sidebarUI.hidePromptSessionID = nil
      return applyHide([sessionID], choice: choice, requiresIdleOrUnread: false, into: &state)

    case let .hideAll(serverID, sectionID, sessionIDs, choice):
      guard serverID == state.server.persistenceID else { return .none }
      // Re-check live eligibility and section membership so sessions that
      // started working, received a request, or moved into another bucket
      // while the menu was open are never hidden in bulk.
      let allowed: [String]
      if let sectionID {
        let current = state.sidebarProjection(
          selectedSessionID: state.sessionDetail?.session?.id,
          serverCount: 1, hasLeadingShortcuts: false, now: .distantPast
        ).headers[sectionID]?.hideableSessionIDs ?? []
        let currentSet = Set(current)
        allowed = sessionIDs.filter(currentSet.contains)
      } else {
        allowed = sessionIDs
      }
      return applyHide(allowed, choice: choice, requiresIdleOrUnread: true, into: &state)

    case let .markAllRead(serverID, sessionIDs):
      guard serverID == state.server.persistenceID else { return .none }
      let wanted = Set(sessionIDs)
      let status = state.statusSnapshot()
      let archiving = state.inboxSidebarStatus.archivedIDs
      let eligible = state.sessions.filter {
        wanted.contains($0.id) && $0.parentID == nil && !$0.isArchived
          && !archiving.contains($0.id) && status.indicator(for: $0).isUnreadLike
      }
      guard !eligible.isEmpty else { return .none }
      haptics.play(.selection)
      return markReadTogether(eligible, &state)

    case let .moveManualSession(sessionID, delta):
      return moveManualSession(sessionID, delta: delta, into: &state)

    case let .promptNewSection(initialSessionID):
      state.sidebarUI.sectionPrompt = SidebarSectionPrompt(id: uuid(), kind: .create(initialSessionID: initialSessionID))
      return .none

    case let .promptRenameSection(sectionID):
      guard let section = state.sidebarSections.first(where: { $0.id == sectionID }) else { return .none }
      state.sidebarUI.sectionPrompt = SidebarSectionPrompt(id: uuid(), kind: .rename(sectionID: sectionID, originalName: section.name))
      return .none

    case .dismissSectionPrompt:
      state.sidebarUI.sectionPrompt = nil
      return .none

    case let .submitSectionPrompt(kind, rawName):
      state.sidebarUI.sectionPrompt = nil
      let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return .none }
      haptics.play(.tap)
      switch kind {
      case let .create(initialSessionID):
        let key = initialSessionID.map { state.sessionKey($0) }
        let newSection = SidebarSection(id: uuid().uuidString, name: name, sessionKeys: key.map { [$0] } ?? [])
        state.sidebarBox.sections.withLock { sections in
          if let key {
            for idx in sections.indices { sections[idx].sessionKeys.removeAll { $0 == key } }
          }
          sections.append(newSection)
        }
      case let .rename(sectionID, _):
        guard let idx = state.sidebarSections.firstIndex(where: { $0.id == sectionID }),
              state.sidebarSections[idx].name != name else { return .none }
        state.sidebarBox.sections.withLock { $0[idx].name = name }
      }
      return .none

    case let .deleteSection(sectionID):
      guard state.sidebarSections.contains(where: { $0.id == sectionID }) else { return .none }
      haptics.play(.tap)
      state.sidebarBox.sections.withLock { $0.removeAll { $0.id == sectionID } }
      let collapsedKey = SidebarSectionID.user(sectionID)
      if state.sidebarCollapsedIDs.values.contains(where: { $0.contains(collapsedKey) }) {
        state.sidebarBox.collapsedIDs.withLock { map in
          for serverID in Array(map.keys) {
            map[serverID]?.remove(collapsedKey)
            if map[serverID]?.isEmpty == true { map[serverID] = nil }
          }
        }
      }
      return .none

    case let .assignSessionToSection(sessionID, sectionID):
      let key = state.sessionKey(sessionID)
      let current = state.sidebarSectionID(for: sessionID)
      guard current != sectionID else { return .none }
      haptics.play(.selection)
      state.sidebarBox.sections.withLock { sections in
        for idx in sections.indices {
          sections[idx].sessionKeys.removeAll { $0 == key }
        }
        if let sectionID, let idx = sections.firstIndex(where: { $0.id == sectionID }) {
          sections[idx].sessionKeys.append(key)
        }
      }
      return .none

    case let .newSessionInProject(projectID):
      guard state.connectionStatus != .disconnected,
            let project = state.projects.first(where: { $0.id == projectID }) else { return .none }
      haptics.play(.tap)
      state.leaveCatchUp()
      state.sessionDetail = state.makeDraft(directory: project.directory, reason: "you started a new session in \(project.name)")
      state.drawerCloseRequests += 1
      return .none

    case let .listOptionsShown(shown):
      if state.sidebarUI.isListOptionsShown != shown { state.sidebarUI.isListOptionsShown = shown }
      return .none

    case let .hidePromptShown(sessionID):
      if state.sidebarUI.hidePromptSessionID != sessionID { state.sidebarUI.hidePromptSessionID = sessionID }
      return .none

    case let .attentionBreakdownRefreshed(serverID, attention):
      guard serverID == state.server.persistenceID else { return .none }
      return applyAttentionRefreshed(attention.all, questions: attention.questions, into: &state)

    case .pruneHiddenSessions:
      return pruneAndScheduleHidden(&state, cancelIfEmpty: true)
    }
  }

  @inline(never)
  private func moveManualSession(_ sessionID: String, delta: Int, into state: inout State) -> Effect<Action> {
    guard delta != 0, state.search.isEmpty else { return .none }
    let serverID = state.server.persistenceID
    let key = state.sessionKey(sessionID)

    // Custom-section rows render in `section.sessionKeys` order in Manual mode.
    if let secIndex = state.sidebarSections.firstIndex(where: { $0.sessionKeys.contains(key) }) {
      let pinned = Set(state.pinnedSessionKeys)
      let visibleKeys = Set(state.sidebarCandidateSessions.map { state.sessionKey($0.id) }.filter { !pinned.contains($0) })
      let keys = state.sidebarSections[secIndex].sessionKeys
      let visibleIndices = keys.indices.filter { visibleKeys.contains(keys[$0]) }
      guard let pos = visibleIndices.firstIndex(where: { keys[$0] == key }) else { return .none }
      let targetPos = min(max(pos + delta, 0), visibleIndices.count - 1)
      guard targetPos != pos else { return .none }
      haptics.play(.selection)
      let from = visibleIndices[pos]
      let to = visibleIndices[targetPos]
      state.sidebarBox.sections.withLock { sections in
        let moved = sections[secIndex].sessionKeys.remove(at: from)
        sections[secIndex].sessionKeys.insert(moved, at: to)
      }
      return .none
    }

    // Otherwise move among projected siblings (same project bucket when
    // grouped by project), preserving saved ranks for unloaded sessions.
    let projection = state.sidebarProjection(
      selectedSessionID: state.sessionDetail?.session?.id,
      serverCount: 1,
      hasLeadingShortcuts: false,
      now: .distantPast
    )
    var siblings: [String] = []
    var currentGroup: [String] = []
    var found = false
    for item in projection.bodyItems {
      switch item {
      case .header, .groupHeader:
        if found { siblings = currentGroup; break }
        currentGroup = []
      case let .session(id):
        currentGroup.append(id)
        if id == sessionID { found = true }
      default:
        break
      }
      if !siblings.isEmpty { break }
    }
    if siblings.isEmpty, found { siblings = currentGroup }
    guard let pos = siblings.firstIndex(of: sessionID) else { return .none }
    let targetPos = min(max(pos + delta, 0), siblings.count - 1)
    guard targetPos != pos else { return .none }
    let neighborID = siblings[targetPos]

    var order = state.sidebarManualOrder[serverID] ?? []
    let existing = Set(order)
    // Append any unranked visible siblings in their displayed order so swaps
    // are deterministic while keeping all previously ranked unloaded IDs.
    for id in siblings where !existing.contains(id) { order.append(id) }
    guard let from = order.firstIndex(of: sessionID),
          let to = order.firstIndex(of: neighborID) else { return .none }
    haptics.play(.selection)
    let moved = order.remove(at: from)
    order.insert(moved, at: to)
    state.sidebarBox.manualOrder.withLock { $0[serverID] = order }
    return .none
  }

  @inline(never)
  private func applyHide(
    _ sessionIDs: [String],
    choice: SidebarHideChoice,
    requiresIdleOrUnread: Bool,
    into state: inout State
  ) -> Effect<Action> {
    guard !sessionIDs.isEmpty else { return .none }
    let status = state.statusSnapshot()
    let archiving = state.inboxSidebarStatus.archivedIDs
    var seen: Set<String> = []
    var eligible: [OpenCodeSession] = []
    for id in sessionIDs where seen.insert(id).inserted {
      guard let session = state.sessions.first(where: { $0.id == id }),
            session.parentID == nil, !session.isArchived, !archiving.contains(id) else { continue }
      if requiresIdleOrUnread {
        guard !status.busy.contains(id), !status.attention.contains(id) else { continue }
        let ind = status.indicator(for: session)
        guard ind == .none || ind.isUnreadLike else { continue }
      }
      eligible.append(session)
    }
    guard !eligible.isEmpty else { return .none }

    let current: Date? = choice.duration != nil ? now : nil
    var updates: [String: SidebarHiddenEntry] = [:]
    var toRead: [OpenCodeSession] = []
    for session in eligible {
      let key = state.sessionKey(session.id)
      switch choice {
      case .oneHour, .fourHours, .oneDay, .oneWeek:
        updates[key] = .until((current ?? now).addingTimeInterval(choice.duration ?? 3_600))
      case .untilReply:
        // Match Desktop: hiding until reply marks the session read first and
        // records its current activity timestamp.
        toRead.append(session)
        updates[key] = .untilReply(hiddenAtMilliseconds: SidebarHideRules.activityMilliseconds(for: session))
      case .forever:
        updates[key] = .forever
      }
    }
    haptics.play(.tap)
    state.sidebarBox.hiddenEntries.withLock { entries in
      for (key, value) in updates { entries[key] = value }
    }
    let readEffect: Effect<Action> = toRead.isEmpty ? .none : markReadTogether(toRead, &state)
    if toRead.isEmpty { state.reconcileCatchUp() }
    let timer = scheduleNextHiddenExpiry(state, cancelIfEmpty: false)
    return .merge(readEffect, timer)
  }
}