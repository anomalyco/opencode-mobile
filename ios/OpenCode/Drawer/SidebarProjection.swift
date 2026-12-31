import Foundation

/// Vertical guide-rail segment drawn beside a row nested under a project header.
nonisolated enum DrawerRailSegment: Equatable, Sendable {
  case none
  case single
  case first
  case middle
  case last

  static func at(index: Int, count: Int) -> DrawerRailSegment {
    guard count > 0 else { return .none }
    if count == 1 { return .single }
    if index == 0 { return .first }
    if index == count - 1 { return .last }
    return .middle
  }
}

/// Pure status classification matching Desktop's `navigation/source.rs`.
nonisolated enum SidebarSessionStatus: Equatable, Sendable {
  case question
  case approval
  case working
  case failed
  case unread
  case idle

  var needsYou: Bool { self == .question || self == .approval }
}

/// Leading glyph on a sidebar section header.
nonisolated enum DrawerHeaderLeading: Equatable, Sendable {
  case none
  case project(OpenCodeProject)
  case noProjectFolder
}

/// What kind of section a header describes, used for its context menu and
/// accessibility metadata.
nonisolated enum DrawerHeaderRole: Equatable, Sendable {
  case pinned
  case main
  case statusNeedsYou
  case statusRunning
  case statusIdle
  case projectsWrapper
  case project(projectID: String?)
  case userSection(sectionID: String)
  case hidden
}

/// Value-type descriptor for one `DrawerListHeaderCell`.
nonisolated struct DrawerListHeader: Equatable, Sendable {
  var id: String
  var role: DrawerHeaderRole
  /// Only `.pinned` and the first non-pinned header carry a `DrawerPinDrag`
  /// marker so drag-to-pin never confuses nested headers for the recents head.
  var markerKind: DrawerSectionHeaderKind?
  var title: String
  var isCollapsible: Bool
  var isCollapsed: Bool
  var collapsedCount: Int?
  var status: HomeFeature.State.Indicator = .none
  var leading: DrawerHeaderLeading = .none
  var showsOptionsButton = false
  var showsAddButton = false
  /// Extra vertical room above the 44 pt header band.
  var spacingAbove: CGFloat = 14
  /// Idle, unread, and failed session IDs eligible for `Hide all` (excludes
  /// working, question, and approval sessions, matching Desktop).
  var hideableSessionIDs: [String] = []
  /// Unread or failed session IDs eligible for `Mark all as read`.
  var unreadSessionIDs: [String] = []
  var server: OpenCodeServer?
}

/// Pure auto-wake rules for locally hidden sessions, matching Desktop's
/// `navigation/hide.rs`.
nonisolated enum SidebarHideRules {
  /// The watermark a hide records. A session that never ran has no idle time,
  /// so its `time.updated` stands in for spotting a later request.
  static func activityMilliseconds(for session: OpenCodeSession) -> Int64 {
    session.idleMilliseconds ?? updatedMilliseconds(for: session)
  }

  private static func updatedMilliseconds(for session: OpenCodeSession) -> Int64 {
    Int64(session.updatedAt.timeIntervalSince1970 * 1_000)
  }

  /// Only a finished run advances `time.idle`; `time.updated` also moves on
  /// metadata edits, so it never counts as a reply.
  private static func hasReplied(_ session: OpenCodeSession, since hiddenAt: Int64) -> Bool {
    guard let idle = session.idleMilliseconds else { return false }
    return idle > hiddenAt
  }

  static func expiredOrReplied(
    serverID: String,
    entries: [String: SidebarHiddenEntry],
    sessions: [OpenCodeSession],
    status: HomeFeature.State.StatusSnapshot,
    selectedSessionID: String?,
    now: Date
  ) -> (unhideKeys: [String], markUnreadIDs: [String]) {
    guard !entries.isEmpty else { return ([], []) }
    let prefix = serverID + "|"
    let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var unhide: [String] = []
    var markUnread: [String] = []
    for (key, entry) in entries where key.hasPrefix(prefix) {
      let id = String(key.dropFirst(prefix.count))
      switch entry {
      case let .until(deadline):
        if deadline <= now { unhide.append(key) }
      case let .untilReply(hiddenAt):
        guard let session = byID[id] else { continue }
        let hasNewRequest = status.attention.contains(id) && updatedMilliseconds(for: session) > hiddenAt
        let isWorking = status.busy.contains(id)
        let hasNewReply = hasReplied(session, since: hiddenAt) && !isWorking
        if hasNewRequest || hasNewReply {
          unhide.append(key)
          if id != selectedSessionID { markUnread.append(id) }
        }
      case .forever:
        break
      }
    }
    return (unhide.sorted(), markUnread.sorted())
  }
}

/// Pure, deterministic projection of sessions into Desktop-matching sidebar
/// sections and row metadata.
nonisolated enum SidebarProjection {
  struct Input: Sendable {
    var server: OpenCodeServer
    var serverCount: Int
    var sessions: [OpenCodeSession]
    var projects: [OpenCodeProject]
    var pinnedIDs: [String]
    var hiddenEntries: [String: SidebarHiddenEntry]
    var userSections: [SidebarSection]
    var manualOrder: [String]
    var collapsedIDs: Set<String>
    var preferences: SidebarPreferences
    var needsAttentionOnly: Bool
    var status: HomeFeature.State.StatusSnapshot
    var questionSessionIDs: Set<String>
    var selectedSessionID: String?
    var search: String
    var hasLeadingShortcuts: Bool
    var now: Date
  }

  struct RowMeta: Equatable, Sendable {
    var session: OpenCodeSession
    /// Whether the row is displayed inside the Pinned section.
    var isPinnedSection: Bool
    /// Actual pin membership (stays true when a pinned session is in Hidden).
    var isPinned: Bool
    var isHidden: Bool
    var hiddenNote: String?
    var underProject: Bool
    var rail: DrawerRailSegment
    var showsTile: Bool
    var tileProject: OpenCodeProject?
    var subtitleServer: String?
    var subtitleProject: String?
    var age: String
    var showsTime: Bool
    var inlineActions: SidebarRowActions
    var canHide: Bool
  }

  struct Output: Equatable, Sendable {
    var pinnedItems: [DrawerListItem] = []
    var bodyItems: [DrawerListItem] = []
    var headers: [String: DrawerListHeader] = [:]
    var rows: [RowMeta] = []
    var hasVisibleSessions: Bool { !rows.isEmpty }
  }

  static let firstHeaderSpacing: CGFloat = 4
  static let afterShortcutsSpacing: CGFloat = 2
  static let groupSpacing: CGFloat = 6
  static let underProjectsSpacing: CGFloat = 0
  static let betweenProjectsSpacing: CGFloat = 8

  static func compareRecent(_ a: OpenCodeSession, _ b: OpenCodeSession) -> Bool {
    if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
    return a.id < b.id
  }

  static func effectiveBusyStart(for session: OpenCodeSession) -> Int64 {
    guard let busy = session.busyMilliseconds else { return Int64.max }
    // Ignore a stale run start left over from before the last idle watermark.
    if let idle = session.idleMilliseconds, busy < idle { return Int64.max }
    return busy
  }

  static func compareStarted(_ a: OpenCodeSession, _ b: OpenCodeSession) -> Bool {
    let aStart = effectiveBusyStart(for: a)
    let bStart = effectiveBusyStart(for: b)
    if aStart != bStart { return aStart < bStart }
    return a.id < b.id
  }

  static func classify(
    _ session: OpenCodeSession,
    status: HomeFeature.State.StatusSnapshot,
    questionIDs: Set<String>
  ) -> SidebarSessionStatus {
    switch status.indicator(for: session) {
    case .attention:
      // Approval wins if both a permission and a form are pending (callers
      // exclude approval roots from `questionIDs`).
      return questionIDs.contains(session.id) ? .question : .approval
    case .running:
      return .working
    case .failed:
      return .failed
    case .unread:
      return .unread
    case .none:
      return .idle
    }
  }

  /// Resolves a session's real project, returning nil for projectless scratch
  /// sessions (`projectID` empty or `"global"` with no matching directory).
  static func realProject(
    for session: OpenCodeSession,
    byID: [String: OpenCodeProject],
    byDirectory: [String: OpenCodeProject]
  ) -> OpenCodeProject? {
    if !session.projectID.isEmpty, session.projectID != "global", let match = byID[session.projectID] {
      return match
    }
    if let match = byDirectory[session.directory], match.id != "global", !match.isHomeFolder {
      return match
    }
    return nil
  }

  static func build(_ input: Input) -> Output {
    var out = Output()
    let prefs = input.preferences
    let isSearching = !input.search.isEmpty
    let isManual = prefs.sort == .manual && !isSearching
    let prefix = input.server.persistenceID + "|"
    let lookup = OpenCodeProject.Lookup(input.projects)
    var byProjectID: [String: OpenCodeProject] = [:]
    var byProjectDir: [String: OpenCodeProject] = [:]
    for project in input.projects {
      if byProjectID[project.id] == nil { byProjectID[project.id] = project }
      if byProjectDir[project.directory] == nil { byProjectDir[project.directory] = project }
    }

    let statusOf: (OpenCodeSession) -> SidebarSessionStatus = {
      classify($0, status: input.status, questionIDs: input.questionSessionIDs)
    }

    // Partition hidden vs active (pending attention forces a session active,
    // matching Desktop `view_model.rs:170-173`).
    var activeSessions: [OpenCodeSession] = []
    var hiddenSessions: [OpenCodeSession] = []
    var seenCandidateIDs: Set<String> = []
    for session in input.sessions where seenCandidateIDs.insert(session.id).inserted {
      let entry = input.hiddenEntries[session.id]
      if !isSearching, !isManual, entry != nil, !statusOf(session).needsYou {
        hiddenSessions.append(session)
      } else {
        activeSessions.append(session)
      }
    }

    // Separate pinned sessions in user pin order.
    let pinnedSet = Set(input.pinnedIDs)
    var pinnedByID: [String: OpenCodeSession] = [:]
    var bodySessions: [OpenCodeSession] = []
    for session in activeSessions {
      if pinnedSet.contains(session.id) {
        if pinnedByID[session.id] == nil { pinnedByID[session.id] = session }
      } else {
        bodySessions.append(session)
      }
    }
    var seenPinIDs: Set<String> = []
    let pinned = input.pinnedIDs.compactMap { seenPinIDs.insert($0).inserted ? pinnedByID[$0] : nil }
    var emittedIDs: Set<String> = []

    let manualRank: [String: Int] = isManual
      ? Dictionary(input.manualOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
      : [:]
    let compareBody: (OpenCodeSession, OpenCodeSession) -> Bool = { a, b in
      if isManual {
        let ra = manualRank[a.id] ?? Int.max
        let rb = manualRank[b.id] ?? Int.max
        if ra != rb { return ra < rb }
      }
      return compareRecent(a, b)
    }

    func makeRow(
      _ session: OpenCodeSession,
      isPinned: Bool,
      isHidden: Bool,
      underProject: Bool,
      rail: DrawerRailSegment
    ) -> RowMeta {
      let real = realProject(for: session, byID: byProjectID, byDirectory: byProjectDir)
      let showProject = prefs.showProject && !underProject
      let showServer = prefs.showServer && input.serverCount > 1
      let showsTile = !showProject && !underProject
      let entry = input.hiddenEntries[session.id]
      let hiddenNote: String? = (isHidden && entry?.isUntilReply == true) ? "Hidden until reply" : nil
      var actions = prefs.actions
      if isManual || isHidden { actions.hide = .off }
      return RowMeta(
        session: session,
        isPinnedSection: isPinned,
        isPinned: pinnedSet.contains(session.id),
        isHidden: isHidden,
        hiddenNote: hiddenNote,
        underProject: underProject,
        rail: rail,
        showsTile: showsTile,
        tileProject: showsTile ? lookup.resolved(for: session) : nil,
        subtitleServer: showServer ? input.server.friendlyName : nil,
        // Projectless sessions (including pinned rows) read "No project"
        // instead of a blank line or raw folder name.
        subtitleProject: showProject ? (real?.name ?? "No project") : nil,
        age: SidebarAge.text(for: session.updatedAt, now: input.now),
        showsTime: prefs.showTime,
        inlineActions: actions,
        canHide: !isManual
      )
    }

    var emittedAnyHeader = false
    var assignedRecentsMarker = false
    var assignedOptions = false

    func nextTopSpacing() -> CGFloat {
      if emittedAnyHeader { return groupSpacing }
      return input.hasLeadingShortcuts ? afterShortcutsSpacing : firstHeaderSpacing
    }

    func rollupStatus(_ hidden: [OpenCodeSession]) -> HomeFeature.State.Indicator {
      var hasAttention = false
      var hasUnread = false
      var hasWorking = false
      for session in hidden {
        switch statusOf(session) {
        case .question, .approval: hasAttention = true
        case .failed, .unread: hasUnread = true
        case .working: hasWorking = true
        case .idle: break
        }
      }
      if isManual {
        if hasWorking { return .running }
        if hasAttention { return .attention }
        if hasUnread { return .unread }
        return .none
      }
      if hasAttention { return .attention }
      if hasUnread { return .unread }
      if hasWorking { return .running }
      return .none
    }

    func appendGroup(
      id: String,
      item: DrawerListItem,
      role: DrawerHeaderRole,
      title: String,
      sessions: [OpenCodeSession],
      leading: DrawerHeaderLeading = .none,
      showsAddButton: Bool = false,
      underProject: Bool = false,
      isHiddenSection: Bool = false,
      canOwnOptions: Bool,
      spacingOverride: CGFloat? = nil,
      keepSelectedWhenCollapsed: Bool = true
    ) {
      let collapsed = !isSearching && SidebarSectionID.isCollapsed(id, in: input.collapsedIDs)
      var visible: [OpenCodeSession] = []
      var folded: [OpenCodeSession] = []
      var hideable: [String] = []
      var unreadIDs: [String] = []
      for session in sessions {
        let st = statusOf(session)
        if st == .unread || st == .failed {
          unreadIDs.append(session.id)
          hideable.append(session.id)
        } else if st == .idle {
          hideable.append(session.id)
        }
        if !collapsed || (keepSelectedWhenCollapsed && session.id == input.selectedSessionID) {
          visible.append(session)
        } else {
          folded.append(session)
        }
      }
      let ownsOptions = canOwnOptions && !assignedOptions && !isSearching
      if ownsOptions { assignedOptions = true }
      let marker: DrawerSectionHeaderKind?
      if !assignedRecentsMarker, role != .pinned, role != .hidden {
        marker = .recents
        assignedRecentsMarker = true
      } else {
        marker = nil
      }
      let countBadge: Int? = (collapsed && prefs.showCount && !folded.isEmpty) ? folded.count : nil
      let rolledStatus: HomeFeature.State.Indicator = (collapsed && !isHiddenSection) ? rollupStatus(folded) : .none
      out.headers[id] = DrawerListHeader(
        id: id,
        role: role,
        markerKind: marker,
        title: title,
        isCollapsible: !isSearching,
        isCollapsed: collapsed,
        collapsedCount: countBadge,
        status: rolledStatus,
        leading: leading,
        showsOptionsButton: ownsOptions,
        showsAddButton: showsAddButton,
        spacingAbove: spacingOverride ?? nextTopSpacing(),
        hideableSessionIDs: isManual || isHiddenSection ? [] : hideable,
        unreadSessionIDs: unreadIDs,
        server: input.server
      )
      emittedAnyHeader = true
      out.bodyItems.append(item)
      let uniqueVisible = visible.filter { emittedIDs.insert($0.id).inserted }
      for (index, session) in uniqueVisible.enumerated() {
        let rail: DrawerRailSegment = underProject ? .at(index: index, count: uniqueVisible.count) : .none
        let rowIsHidden = isHiddenSection || (isSearching && input.hiddenEntries[session.id] != nil)
        out.rows.append(makeRow(session, isPinned: false, isHidden: rowIsHidden, underProject: underProject, rail: rail))
        out.bodyItems.append(.session(session.id))
      }
    }

    // 1. Pinned (collapsible; hides all rows when collapsed, no status rollup,
    // matching Desktop `pinned_area/split.rs`).
    if !pinned.isEmpty {
      let collapsed = !isSearching && SidebarSectionID.isCollapsed(SidebarSectionID.pinned, in: input.collapsedIDs)
      out.headers[SidebarSectionID.pinned] = DrawerListHeader(
        id: SidebarSectionID.pinned,
        role: .pinned,
        markerKind: .pinned,
        title: "Pinned",
        isCollapsible: !isSearching,
        isCollapsed: collapsed,
        collapsedCount: (collapsed && prefs.showCount) ? pinned.count : nil,
        spacingAbove: nextTopSpacing(),
        server: input.server
      )
      emittedAnyHeader = true
      out.pinnedItems.append(.header(.pinned))
      if !collapsed {
        for session in pinned where emittedIDs.insert(session.id).inserted {
          let rowIsHidden = isSearching && input.hiddenEntries[session.id] != nil
          out.rows.append(makeRow(session, isPinned: true, isHidden: rowIsHidden, underProject: false, rail: .none))
          out.pinnedItems.append(.session(session.id))
        }
      }
    }

    // 2. While searching, keep a flat Recent list of matches.
    if isSearching {
      let sorted = bodySessions.sorted(by: compareRecent)
      if !sorted.isEmpty {
        appendGroup(
          id: SidebarSectionID.main,
          item: .header(.recents),
          role: .main,
          title: "Recent",
          sessions: sorted,
          canOwnOptions: false
        )
      }
      return out
    }

    // 3. Shared custom user sections (members are removed from main groups).
    var remaining = bodySessions
    if !input.userSections.isEmpty {
      let bodyByID = Dictionary(bodySessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var claimed: Set<String> = []
      for section in input.userSections {
        var seenInSection: Set<String> = []
        let memberIDs = section.sessionKeys.compactMap { key -> String? in
          guard key.hasPrefix(prefix) else { return nil }
          let id = String(key.dropFirst(prefix.count))
          guard bodyByID[id] != nil, !claimed.contains(id), seenInSection.insert(id).inserted else { return nil }
          return id
        }
        guard !memberIDs.isEmpty else { continue }
        claimed.formUnion(memberIDs)
        var members = memberIDs.compactMap { bodyByID[$0] }
        if !isManual { members.sort(by: compareRecent) }
        let id = SidebarSectionID.user(section.id)
        appendGroup(
          id: id,
          item: .groupHeader(id),
          role: .userSection(sectionID: section.id),
          title: section.name,
          sessions: members,
          canOwnOptions: false
        )
      }
      if !claimed.isEmpty {
        remaining.removeAll { claimed.contains($0.id) }
      }
    }

    // 4. Main / automatic groups.
    switch prefs.effectiveGroupBy {
    case .none:
      let sorted = remaining.sorted(by: compareBody)
      if !sorted.isEmpty {
        appendGroup(
          id: SidebarSectionID.main,
          item: .header(.recents),
          role: .main,
          title: isManual ? "Sessions" : "Recent",
          sessions: sorted,
          canOwnOptions: true
        )
      }

    case .status:
      var needs: [OpenCodeSession] = []
      var running: [OpenCodeSession] = []
      var idle: [OpenCodeSession] = []
      for session in remaining {
        switch statusOf(session) {
        case .question, .approval:
          needs.append(session)
        case .failed, .unread:
          if input.needsAttentionOnly { idle.append(session) } else { needs.append(session) }
        case .working:
          running.append(session)
        case .idle:
          idle.append(session)
        }
      }
      // Questions, then approvals, then failed and unread, each newest first
      // (matching Desktop `navigation/view_model.rs:353-362`).
      needs.sort { a, b in
        func tier(_ s: OpenCodeSession) -> Int {
          switch statusOf(s) {
          case .question: 0
          case .approval: 1
          default: 2
          }
        }
        let ta = tier(a), tb = tier(b)
        if ta != tb { return ta < tb }
        return compareRecent(a, b)
      }
      running.sort(by: compareStarted)
      idle.sort(by: compareRecent)

      if !needs.isEmpty {
        appendGroup(
          id: SidebarSectionID.statusNeedsYou,
          item: .groupHeader(SidebarSectionID.statusNeedsYou),
          role: .statusNeedsYou,
          title: input.needsAttentionOnly ? "Needs attention" : "Unread",
          sessions: needs,
          canOwnOptions: true
        )
      }
      if !running.isEmpty {
        appendGroup(
          id: SidebarSectionID.statusRunning,
          item: .groupHeader(SidebarSectionID.statusRunning),
          role: .statusRunning,
          title: "Running",
          sessions: running,
          canOwnOptions: true
        )
      }
      if !idle.isEmpty {
        appendGroup(
          id: SidebarSectionID.statusIdle,
          item: .groupHeader(SidebarSectionID.statusIdle),
          role: .statusIdle,
          title: "Recent",
          sessions: idle,
          canOwnOptions: true
        )
      }

    case .project:
      if !remaining.isEmpty {
        struct Bucket {
          var id: String
          var project: OpenCodeProject?
          var name: String
          var sessions: [OpenCodeSession]
        }
        var buckets: [String: Bucket] = [:]
        for session in remaining {
          let real = realProject(for: session, byID: byProjectID, byDirectory: byProjectDir)
          let key = real.map { SidebarSectionID.project($0.id) } ?? SidebarSectionID.noProject
          if buckets[key] == nil {
            buckets[key] = Bucket(id: key, project: real, name: real?.name ?? "No project", sessions: [])
          }
          buckets[key]?.sessions.append(session)
        }
        let ordered = buckets.values.sorted { a, b in
          let aNone = a.project == nil, bNone = b.project == nil
          if aNone != bNone { return !aNone }
          let cmp = a.name.localizedStandardCompare(b.name)
          if cmp != .orderedSame { return cmp == .orderedAscending }
          return a.id < b.id
        }
        let wrapperCollapsed = SidebarSectionID.isCollapsed(SidebarSectionID.projects, in: input.collapsedIDs)
        let marker: DrawerSectionHeaderKind? = assignedRecentsMarker ? nil : .recents
        if marker != nil { assignedRecentsMarker = true }
        assignedOptions = true
        out.headers[SidebarSectionID.projects] = DrawerListHeader(
          id: SidebarSectionID.projects,
          role: .projectsWrapper,
          markerKind: marker,
          title: "Projects",
          isCollapsible: true,
          isCollapsed: wrapperCollapsed,
          collapsedCount: (wrapperCollapsed && prefs.showCount) ? remaining.count : nil,
          showsOptionsButton: true,
          spacingAbove: nextTopSpacing(),
          server: input.server
        )
        emittedAnyHeader = true
        out.bodyItems.append(.groupHeader(SidebarSectionID.projects))
        if !wrapperCollapsed {
          for (idx, bucket) in ordered.enumerated() {
            appendGroup(
              id: bucket.id,
              item: .groupHeader(bucket.id),
              role: .project(projectID: bucket.project?.id),
              title: bucket.name,
              sessions: bucket.sessions.sorted(by: compareBody),
              leading: bucket.project.map(DrawerHeaderLeading.project) ?? .noProjectFolder,
              showsAddButton: bucket.project != nil,
              underProject: true,
              canOwnOptions: false,
              spacingOverride: idx == 0 ? underProjectsSpacing : betweenProjectsSpacing
            )
          }
        }
      }
    }

    // 5. Fallback list header so List options remains reachable when every
    // session lives in Pinned, custom sections, or Hidden.
    if !assignedOptions, (!pinned.isEmpty || !out.bodyItems.isEmpty || !hiddenSessions.isEmpty) {
      let title = prefs.effectiveGroupBy == .project ? "Projects" : (isManual ? "Sessions" : "Recent")
      let marker: DrawerSectionHeaderKind? = assignedRecentsMarker ? nil : .recents
      assignedOptions = true
      out.headers[SidebarSectionID.main] = DrawerListHeader(
        id: SidebarSectionID.main,
        role: .main,
        markerKind: marker,
        title: title,
        isCollapsible: false,
        isCollapsed: false,
        collapsedCount: nil,
        showsOptionsButton: true,
        spacingAbove: nextTopSpacing(),
        server: input.server
      )
      emittedAnyHeader = true
      out.bodyItems.append(.header(.recents))
    }

    // 6. Bottom Hidden section (Recent sort only, collapsed by default).
    if !hiddenSessions.isEmpty {
      appendGroup(
        id: SidebarSectionID.hidden,
        item: .groupHeader(SidebarSectionID.hidden),
        role: .hidden,
        title: "Hidden",
        sessions: hiddenSessions.sorted(by: compareRecent),
        isHiddenSection: true,
        canOwnOptions: false,
        keepSelectedWhenCollapsed: false
      )
    }

    return out
  }
}