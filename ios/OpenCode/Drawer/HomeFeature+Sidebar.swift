import ComposableArchitecture
import Foundation

/// Actions for the client-owned sidebar preferences, custom sections,
/// collapse state, Hide/Unhide, and Home overview.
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
  case hideAll(sessionIDs: [String], choice: SidebarHideChoice)
  case markAllRead(sessionIDs: [String])
  case moveManualSession(sessionID: String, delta: Int)
  case promptNewSection(initialSessionID: String?)
  case promptRenameSection(sectionID: String)
  case dismissSectionPrompt
  case submitSectionPrompt(name: String)
  case deleteSection(String)
  case assignSessionToSection(sessionID: String, sectionID: String?)
  case newSessionInProject(projectID: String)
  case homeShown(Bool)
  case listOptionsShown(Bool)
  case hidePromptShown(sessionID: String?)
  case questionSessionsUpdated(Set<String>)
  case pruneHiddenSessions
}

extension HomeFeature.State {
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

  /// The custom section currently containing `sessionID`, if any.
  func sidebarSectionID(for sessionID: String) -> String? {
    let key = sessionKey(sessionID)
    return sidebarSections.first(where: { $0.sessionKeys.contains(key) })?.id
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
      $sidebarHiddenEntries.withLock { _ = $0.removeValue(forKey: key) }
      removed = true
    }
    return removed
  }

  /// Wakes expired timed hides and replied `untilReply` hides, marking replied
  /// sessions unread unless currently selected.
  mutating func pruneHiddenSessions(at now: @autoclosure () -> Date) {
    guard !sidebarHiddenEntries.isEmpty else { return }
    let (unhideKeys, markUnreadIDs) = SidebarHideRules.expiredOrReplied(
      serverID: server.persistenceID,
      entries: sidebarHiddenEntries,
      sessions: sessions,
      status: statusSnapshot(),
      selectedSessionID: sessionDetail?.session?.id,
      now: now()
    )
    if !unhideKeys.isEmpty {
      $sidebarHiddenEntries.withLock { entries in
        for key in unhideKeys { entries.removeValue(forKey: key) }
      }
      let legacyOverlap = unhideKeys.filter(hiddenSessionKeys.contains)
      if !legacyOverlap.isEmpty {
        $hiddenSessionKeys.withLock { keys in
          for key in legacyOverlap { keys.remove(key) }
        }
      }
    }
    for id in markUnreadIDs {
      if let session = sessions.first(where: { $0.id == id }) {
        markUnreadLocally(session)
      }
    }
  }
}

extension HomeFeature {
  func reduceSidebar(into state: inout State, action: SidebarAction) -> Effect<Action> {
    func updatePrefs(_ mutate: (inout SidebarPreferences) -> Void) {
      var next = state.sidebarPreferences
      mutate(&next)
      guard next != state.sidebarPreferences else { return }
      state.$sidebarPreferences.withLock { $0 = next }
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
      state.$sidebarCollapsedIDs.withLock { map in
        var set = map[serverID] ?? []
        if !set.insert(id).inserted { set.remove(id) }
        map[serverID] = set.isEmpty ? nil : set
      }
      return .none

    case let .hideSession(sessionID, choice):
      state.sidebarUI.hidePromptSessionID = nil
      return applyHide([sessionID], choice: choice, into: &state)

    case let .hideAll(sessionIDs, choice):
      return applyHide(sessionIDs, choice: choice, into: &state)

    case let .markAllRead(sessionIDs):
      var effects: [Effect<Action>] = []
      var changed = false
      for id in sessionIDs {
        guard let session = state.sessions.first(where: { $0.id == id }) else { continue }
        changed = true
        if state.sessionDetail?.session?.id == id { state.sessionDetail?.awaitsInitialViewReceipt = false }
        state.markReadLocally(session)
        state.clearUnseenBaseline(for: id)
        effects.append(acknowledgeView(session, server: state.server))
      }
      if changed { haptics.play(.selection) }
      return .merge(effects)

    case let .moveManualSession(sessionID, delta):
      guard delta != 0 else { return .none }
      let serverID = state.server.persistenceID
      let pinned = Set(state.pinnedSessions.map(\.id))
      let candidates = state.sessions
        .filter { $0.parentID == nil && !$0.isArchived && !pinned.contains($0.id) }
        .sorted(by: SidebarProjection.compareRecent)
        .map(\.id)
      var order = (state.sidebarManualOrder[serverID] ?? []).filter { candidates.contains($0) }
      let known = Set(order)
      order.append(contentsOf: candidates.filter { !known.contains($0) })
      guard let index = order.firstIndex(of: sessionID) else { return .none }
      let target = min(max(index + delta, 0), order.count - 1)
      guard target != index else { return .none }
      haptics.play(.selection)
      let moved = order.remove(at: index)
      order.insert(moved, at: target)
      state.$sidebarManualOrder.withLock { $0[serverID] = order }
      return .none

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

    case let .submitSectionPrompt(rawName):
      guard let prompt = state.sidebarUI.sectionPrompt else { return .none }
      state.sidebarUI.sectionPrompt = nil
      let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return .none }
      haptics.play(.tap)
      switch prompt.kind {
      case let .create(initialSessionID):
        let key = initialSessionID.map { state.sessionKey($0) }
        let newSection = SidebarSection(id: uuid().uuidString, name: name, sessionKeys: key.map { [$0] } ?? [])
        state.$sidebarSections.withLock { sections in
          if let key {
            for idx in sections.indices { sections[idx].sessionKeys.removeAll { $0 == key } }
          }
          sections.append(newSection)
        }
      case let .rename(sectionID, _):
        guard let idx = state.sidebarSections.firstIndex(where: { $0.id == sectionID }),
              state.sidebarSections[idx].name != name else { return .none }
        state.$sidebarSections.withLock { $0[idx].name = name }
      }
      return .none

    case let .deleteSection(sectionID):
      guard state.sidebarSections.contains(where: { $0.id == sectionID }) else { return .none }
      haptics.play(.tap)
      state.$sidebarSections.withLock { $0.removeAll { $0.id == sectionID } }
      return .none

    case let .assignSessionToSection(sessionID, sectionID):
      let key = state.sessionKey(sessionID)
      let current = state.sidebarSectionID(for: sessionID)
      guard current != sectionID else { return .none }
      haptics.play(.selection)
      state.$sidebarSections.withLock { sections in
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
      state.sidebarUI.isHomeShown = false
      state.leaveCatchUp()
      state.sessionDetail = state.makeDraft(directory: project.directory, reason: "you started a new session in \(project.name)")
      state.drawerCloseRequests += 1
      return .none

    case let .homeShown(shown):
      if state.sidebarUI.isHomeShown != shown { state.sidebarUI.isHomeShown = shown }
      return .none

    case let .listOptionsShown(shown):
      if state.sidebarUI.isListOptionsShown != shown { state.sidebarUI.isListOptionsShown = shown }
      return .none

    case let .hidePromptShown(sessionID):
      if state.sidebarUI.hidePromptSessionID != sessionID { state.sidebarUI.hidePromptSessionID = sessionID }
      return .none

    case let .questionSessionsUpdated(ids):
      if state.sidebarUI.questionSessionIDs != ids { state.sidebarUI.questionSessionIDs = ids }
      return .none

    case .pruneHiddenSessions:
      state.pruneHiddenSessions(at: now)
      return .none
    }
  }

  private func applyHide(_ sessionIDs: [String], choice: SidebarHideChoice, into state: inout State) -> Effect<Action> {
    guard !sessionIDs.isEmpty else { return .none }
    let current = now
    var effects: [Effect<Action>] = []
    var updates: [String: SidebarHiddenEntry] = [:]
    for id in sessionIDs {
      guard let session = state.sessions.first(where: { $0.id == id }) else { continue }
      let key = state.sessionKey(id)
      switch choice {
      case .oneHour, .fourHours, .oneDay, .oneWeek:
        updates[key] = .until(current.addingTimeInterval(choice.duration ?? 3_600))
      case .untilReply:
        // Match Desktop: hiding until reply marks the session read first and
        // records its current activity timestamp.
        if state.sessionDetail?.session?.id == id { state.sessionDetail?.awaitsInitialViewReceipt = false }
        state.markReadLocally(session)
        state.clearUnseenBaseline(for: id)
        effects.append(acknowledgeView(session, server: state.server))
        updates[key] = .untilReply(hiddenAtMilliseconds: SidebarHideRules.activityMilliseconds(for: session))
      case .forever:
        updates[key] = .forever
      }
    }
    guard !updates.isEmpty else { return .none }
    haptics.play(.tap)
    state.$sidebarHiddenEntries.withLock { entries in
      for (key, value) in updates { entries[key] = value }
    }
    state.reconcileCatchUp()
    return .merge(effects)
  }
}