import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct SidebarParityTests {
  private let server = OpenCodeServer(url: "http://localhost:9410", username: "", password: "")
  private let now = Date(timeIntervalSince1970: 1_800_000_000)
  private let web = OpenCodeProject(id: "prj_web", name: "acme-web", directory: "/work/acme-web")
  private let api = OpenCodeProject(id: "prj_api", name: "api-gateway", directory: "/work/api-gateway")

  private func makeSession(
    _ id: String,
    projectID: String = "prj_web",
    dir: String = "/work/acme-web",
    age: TimeInterval,
    unread: Bool = false,
    busyMs: Int64? = nil,
    outcome: String? = nil
  ) -> OpenCodeSession {
    let updated = now.addingTimeInterval(-age)
    let updatedMs = Int64(updated.timeIntervalSince1970 * 1_000)
    return OpenCodeSession(
      id: id,
      title: "Title \(id)",
      projectID: projectID,
      directory: dir,
      updatedAt: updated,
      idleMilliseconds: busyMs == nil ? updatedMs : nil,
      viewedMilliseconds: unread ? updatedMs - 5_000 : updatedMs,
      busyMilliseconds: busyMs,
      outcome: outcome
    )
  }

  private func status(
    busy: Set<String> = [],
    attention: Set<String> = [],
    muted: Set<String> = []
  ) -> HomeFeature.State.StatusSnapshot {
    HomeFeature.State.StatusSnapshot(
      serverID: server.persistenceID,
      showsActivity: true,
      busy: busy,
      attention: attention,
      mutedKeys: Set(muted.map { "\(server.persistenceID)|\($0)" }),
      manuallyUnreadKeys: [],
      readDates: [:]
    )
  }

  private func project(
    sessions: [OpenCodeSession],
    pinned: [String] = [],
    hidden: [String: SidebarHiddenEntry] = [:],
    sections: [SidebarSection] = [],
    manualOrder: [String] = [],
    collapsed: Set<String> = [],
    prefs: SidebarPreferences = SidebarPreferences(),
    needsAttentionOnly: Bool = false,
    status: HomeFeature.State.StatusSnapshot? = nil,
    questions: Set<String> = [],
    selected: String? = nil,
    serverCount: Int = 1,
    search: String = ""
  ) -> SidebarProjection.Output {
    SidebarProjection.build(SidebarProjection.Input(
      server: server,
      serverCount: serverCount,
      sessions: sessions,
      projects: [web, api],
      pinnedIDs: pinned,
      hiddenEntries: hidden,
      userSections: sections,
      manualOrder: manualOrder,
      collapsedIDs: collapsed,
      preferences: prefs,
      needsAttentionOnly: needsAttentionOnly,
      status: status ?? self.status(),
      questionSessionIDs: questions,
      selectedSessionID: selected,
      search: search,
      hasLeadingShortcuts: true,
      now: now
    ))
  }

  @Test func statusGroupingOrdersQuestionsApprovalsThenFailedAndUnreadAndRunningOldestFirst() {
    let approval = makeSession("approval", age: 60, unread: true)
    let question = makeSession("question", age: 300, unread: true)
    let failed = makeSession("failed", age: 120, unread: true, outcome: "failed")
    let unread = makeSession("unread", age: 240, unread: true)
    let runNew = makeSession("run_new", age: 10, busyMs: 2_000)
    let runOld = makeSession("run_old", age: 20, busyMs: 1_000)
    let idle = makeSession("idle", age: 500)

    var prefs = SidebarPreferences()
    prefs.groupBy = .status
    let out = project(
      sessions: [idle, runNew, unread, approval, failed, runOld, question],
      prefs: prefs,
      status: status(busy: ["run_new", "run_old", "approval", "question"], attention: ["approval", "question"]),
      questions: ["question"]
    )

    #expect(out.bodyItems == [
      .groupHeader(SidebarSectionID.statusNeedsYou),
      .session("question"),
      .session("approval"),
      .session("failed"),
      .session("unread"),
      .groupHeader(SidebarSectionID.statusRunning),
      .session("run_old"),
      .session("run_new"),
      .groupHeader(SidebarSectionID.statusIdle),
      .session("idle"),
    ])
    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.title == "Unread")
    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.showsOptionsButton == true)
    #expect(out.headers[SidebarSectionID.statusRunning]?.showsOptionsButton == false)
    #expect(out.headers[SidebarSectionID.statusIdle]?.showsOptionsButton == false)
    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.spacingAbove == SidebarProjection.afterShortcutsSpacing)
  }

  @Test func needsAttentionOnlyMovesFailedAndUnreadToRecent() {
    let question = makeSession("q", age: 300, unread: true)
    let failed = makeSession("f", age: 100, unread: true, outcome: "failed")
    let unread = makeSession("u", age: 200, unread: true)
    let idle = makeSession("i", age: 150)

    var prefs = SidebarPreferences()
    prefs.groupBy = .status
    let out = project(
      sessions: [idle, unread, failed, question],
      prefs: prefs,
      needsAttentionOnly: true,
      status: status(attention: ["q"]),
      questions: ["q"]
    )

    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.title == "Needs attention")
    #expect(out.bodyItems == [
      .groupHeader(SidebarSectionID.statusNeedsYou),
      .session("q"),
      .groupHeader(SidebarSectionID.statusIdle),
      .session("f"),
      .session("i"),
      .session("u"),
    ])
  }

  @Test func projectGroupingSortsNoProjectLastWithGuideRailsAndSuppressesProjectSubtitle() {
    let w1 = makeSession("w1", projectID: "prj_web", dir: "/work/acme-web", age: 60)
    let w2 = makeSession("w2", projectID: "prj_web", dir: "/work/acme-web", age: 120)
    let a1 = makeSession("a1", projectID: "prj_api", dir: "/work/api-gateway", age: 90)
    let scratch = makeSession("scratch", projectID: "global", dir: "/work", age: 30)
    let pinnedScratch = makeSession("pin_scratch", projectID: "global", dir: "/work", age: 10)

    var prefs = SidebarPreferences()
    prefs.groupBy = .project
    prefs.showProject = true
    prefs.showServer = true
    let out = project(
      sessions: [scratch, a1, w2, w1, pinnedScratch],
      pinned: ["pin_scratch"],
      prefs: prefs,
      serverCount: 2
    )

    #expect(out.bodyItems == [
      .groupHeader(SidebarSectionID.projects),
      .groupHeader(SidebarSectionID.project("prj_web")),
      .session("w1"),
      .session("w2"),
      .groupHeader(SidebarSectionID.project("prj_api")),
      .session("a1"),
      .groupHeader(SidebarSectionID.noProject),
      .session("scratch"),
    ])
    #expect(out.headers[SidebarSectionID.projects]?.showsOptionsButton == true)
    #expect(out.headers[SidebarSectionID.project("prj_web")]?.showsAddButton == true)
    #expect(out.headers[SidebarSectionID.noProject]?.showsAddButton == false)
    #expect(out.headers[SidebarSectionID.noProject]?.title == "No project")

    let byID = Dictionary(uniqueKeysWithValues: out.rows.map { ($0.session.id, $0) })
    #expect(byID["w1"]?.rail == .first)
    #expect(byID["w2"]?.rail == .last)
    #expect(byID["a1"]?.rail == .single)
    #expect(byID["w1"]?.showsTile == false)
    #expect(byID["w1"]?.subtitleProject == nil)
    #expect(byID["w1"]?.subtitleServer == server.friendlyName)
    // Projectless pinned row falls back to "No project" when Show > Project is on.
    #expect(byID["pin_scratch"]?.subtitleProject == "No project")
    #expect(byID["pin_scratch"]?.showsTile == false)
  }

  @Test func collapsingSectionsShowsCountBadgeAndRollsUpStatusWhileKeepingSelected() {
    let p1 = makeSession("p1", age: 10)
    let a = makeSession("a", age: 20, unread: true)
    let b = makeSession("b", age: 30, unread: true)
    let c = makeSession("c", age: 40)

    var prefs = SidebarPreferences()
    prefs.groupBy = .status
    let out = project(
      sessions: [p1, a, b, c],
      pinned: ["p1"],
      collapsed: [SidebarSectionID.pinned, SidebarSectionID.statusNeedsYou],
      prefs: prefs,
      status: status(attention: ["a"]),
      selected: "b"
    )

    // Pinned hides all rows when collapsed and has no status rollup.
    #expect(out.pinnedItems == [.header(.pinned)])
    #expect(out.headers[SidebarSectionID.pinned]?.collapsedCount == 1)
    #expect(out.headers[SidebarSectionID.pinned]?.status == .some(.none))
    // Unread keeps only the selected row visible and rolls up attention from `a`.
    #expect(out.bodyItems.prefix(2) == [.groupHeader(SidebarSectionID.statusNeedsYou), .session("b")])
    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.collapsedCount == 1)
    #expect(out.headers[SidebarSectionID.statusNeedsYou]?.status == .attention)
  }

  @Test func customSectionsClaimMembersAndManualSortFollowsUserOrder() {
    let s1 = makeSession("s1", age: 100)
    let s2 = makeSession("s2", age: 200)
    let s3 = makeSession("s3", age: 300)
    let sec = SidebarSection(id: "focus", name: "Focus", sessionKeys: ["\(server.persistenceID)|s2"])

    var prefs = SidebarPreferences()
    prefs.sort = .manual
    let out = project(
      sessions: [s1, s2, s3],
      sections: [sec],
      manualOrder: ["s3", "s1"],
      prefs: prefs
    )

    #expect(out.bodyItems == [
      .groupHeader(SidebarSectionID.user("focus")),
      .session("s2"),
      .header(.recents),
      .session("s3"),
      .session("s1"),
    ])
    #expect(out.headers[SidebarSectionID.user("focus")]?.showsOptionsButton == false)
    #expect(out.headers[SidebarSectionID.main]?.title == "Sessions")
    #expect(out.headers[SidebarSectionID.main]?.showsOptionsButton == true)
    #expect(out.rows.allSatisfy { !$0.canHide })
  }

  @Test func hiddenSectionDefaultsCollapsedForcesAttentionActiveAndAutoWakes() {
    let visible = makeSession("v", age: 60)
    let hiddenTimed = makeSession("ht", age: 120)
    let hiddenReply = makeSession("hr", age: 180)
    let hiddenWaiting = makeSession("hw", age: 240, unread: true)

    let entries: [String: SidebarHiddenEntry] = [
      "ht": .until(now.addingTimeInterval(3_600)),
      "hr": .untilReply(hiddenAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000)),
      "hw": .forever,
    ]
    var flat = SidebarPreferences(); flat.groupBy = .none
    let folded = project(
      sessions: [visible, hiddenTimed, hiddenReply, hiddenWaiting],
      hidden: entries,
      prefs: flat,
      status: status(attention: ["hw"])
    )
    // `hw` has pending attention, so it is forced active out of Hidden.
    #expect(folded.bodyItems == [
      .header(.recents),
      .session("v"),
      .session("hw"),
      .groupHeader(SidebarSectionID.hidden),
    ])
    #expect(folded.headers[SidebarSectionID.hidden]?.isCollapsed == true)
    #expect(folded.headers[SidebarSectionID.hidden]?.collapsedCount == 2)

    // Toggling "hidden" into collapsedIDs opens it (inverted XOR).
    let opened = project(
      sessions: [visible, hiddenTimed, hiddenReply, hiddenWaiting],
      hidden: entries,
      collapsed: [SidebarSectionID.hidden],
      prefs: flat,
      status: status(attention: ["hw"])
    )
    #expect(opened.bodyItems.suffix(3) == [.groupHeader(SidebarSectionID.hidden), .session("ht"), .session("hr")])
    let byID = Dictionary(uniqueKeysWithValues: opened.rows.map { ($0.session.id, $0) })
    #expect(byID["hr"]?.hiddenNote == "Hidden until reply")
    #expect(byID["ht"]?.hiddenNote == nil)

    // Auto-wake: expired timed entry and replied untilReply entry both wake.
    let prefix = server.persistenceID + "|"
    let replied = makeSession("hr", age: 0)
    let wake = SidebarHideRules.expiredOrReplied(
      serverID: server.persistenceID,
      entries: [
        prefix + "ht": .until(now.addingTimeInterval(-1)),
        prefix + "hr": .untilReply(hiddenAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000) - 5_000),
        prefix + "v": .forever,
      ],
      sessions: [visible, hiddenTimed, replied],
      status: status(),
      selectedSessionID: nil,
      now: now
    )
    #expect(wake.unhideKeys == [prefix + "hr", prefix + "ht"])
    #expect(wake.markUnreadIDs == ["hr"])
  }

  @Test func hideUntilReplyMarksReadAndOpeningUnhides() async {
    let s = makeSession("s1", age: 60, unread: true)
    var initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [web], sessions: [s], activeSessionIDs: [])
    )
    initial.hasConnected = true
    let acked = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.date.now = now
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.viewSession = { _, id, _ in acked.withValue { $0.append(id) } }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.holdBackgroundWorkReads()
      $0.openCodeClient.getSession = { _, _ in s }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    defer {
      store.state.sidebarBox.hiddenEntries.withLock { $0 = [:] }
      store.state.$hiddenSessionKeys.withLock { $0 = [] }
      store.state.$sessionReadDates.withLock { $0 = [:] }
      store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] }
    }

    await store.send(.sidebar(.hideSession(sessionID: "s1", choice: .untilReply)))
    #expect(store.state.isHidden("s1"))
    #expect(!store.state.isUnread(store.state.sessions[0]))
    await store.skipReceivedActions()
    #expect(acked.value == ["s1"])

    await store.send(.sessionTapped("s1"))
    #expect(!store.state.isHidden("s1"))
    await store.skipInFlightEffects()
  }

  @Test func firstHeaderSpacingMatchesAcrossAllGroupings() {
    let s1 = makeSession("s1", age: 60, unread: true)
    let s2 = makeSession("s2", age: 120)
    var flat = SidebarPreferences(); flat.groupBy = .none
    var byStatus = SidebarPreferences(); byStatus.groupBy = .status
    var byProject = SidebarPreferences(); byProject.groupBy = .project

    let f = project(sessions: [s1, s2], prefs: flat).headers[SidebarSectionID.main]?.spacingAbove
    let st = project(sessions: [s1, s2], prefs: byStatus).headers[SidebarSectionID.statusNeedsYou]?.spacingAbove
    let pr = project(sessions: [s1, s2], prefs: byProject).headers[SidebarSectionID.projects]?.spacingAbove
    #expect(f == st && st == pr)
  }

  @Test func sidebarAgeMatchesDesktopStrings() {
    #expect(SidebarAge.text(for: now.addingTimeInterval(-30), now: now) == "now")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-5 * 60), now: now) == "5m")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-3 * 3_600), now: now) == "3h")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-2 * 86_400), now: now) == "2d")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-14 * 86_400), now: now) == "2w")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-60 * 86_400), now: now) == "2mo")
    #expect(SidebarAge.text(for: now.addingTimeInterval(-400 * 86_400), now: now) == "1y")
  }
  @Test func deduplicatesSessionsPinsAndCustomSectionMembers() {
    let s1 = makeSession("s1", age: 60)
    let s2 = makeSession("s2", age: 120)
    let s3 = makeSession("s3", age: 180)
    let sec = SidebarSection(
      id: "dup",
      name: "Dup",
      sessionKeys: ["\(server.persistenceID)|s2", "\(server.persistenceID)|s2"]
    )
    let out = project(
      sessions: [s1, s1, s2, s2, s3, s3],
      pinned: ["s1", "s1"],
      sections: [sec]
    )
    let emitted = (out.pinnedItems + out.bodyItems).filter(\.isSession)
    #expect(emitted == [.session("s1"), .session("s2"), .session("s3")])
    #expect(Set(emitted).count == emitted.count)
  }

  @Test func hiddenPinnedSessionKeepsActualPinMembership() {
    let p = makeSession("p", age: 60)
    let out = project(
      sessions: [p],
      pinned: ["p"],
      hidden: ["p": .forever],
      collapsed: [SidebarSectionID.hidden]
    )
    let row = out.rows.first { $0.session.id == "p" }
    #expect(row?.isPinnedSection == false)
    #expect(row?.isPinned == true)
    #expect(row?.isHidden == true)
  }

  @Test func sectionPromptSubmissionSurvivesDismissBeforeSubmitAndPurgeCleansUp() async {
    let s1 = makeSession("s1", age: 60)
    let s2 = makeSession("s2", age: 120)
    let initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [web], sessions: [s1, s2], activeSessionIDs: [])
    )
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.uuid = .incrementing
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    defer {
      store.state.sidebarBox.sections.withLock { $0 = [] }
      store.state.sidebarBox.collapsedIDs.withLock { $0 = [:] }
      store.state.sidebarBox.manualOrder.withLock { $0 = [:] }
    }

    await store.send(.sidebar(.promptNewSection(initialSessionID: "s1")))
    // Simulate SwiftUI clearing isPresented before invoking the submit button.
    await store.send(.sidebar(.dismissSectionPrompt))
    await store.send(.sidebar(.submitSectionPrompt(kind: .create(initialSessionID: "s1"), name: "  Focus  ")))
    #expect(store.state.sidebarSections.count == 1)
    let secID = store.state.sidebarSections[0].id
    #expect(store.state.sidebarSections[0].name == "Focus")
    #expect(store.state.sidebarSections[0].sessionKeys == ["\(server.persistenceID)|s1"])

    // Move within custom section updates sessionKeys directly.
    await store.send(.sidebar(.assignSessionToSection(sessionID: "s2", sectionID: secID)))
    await store.send(.sidebar(.moveManualSession(sessionID: "s2", delta: -1)))
    #expect(store.state.sidebarSections[0].sessionKeys == ["\(server.persistenceID)|s2", "\(server.persistenceID)|s1"])

    // Deleting a section clears its collapsed key too.
    await store.send(.sidebar(.toggleSectionCollapsed(SidebarSectionID.user(secID))))
    #expect(store.state.currentCollapsedSectionIDs.contains(SidebarSectionID.user(secID)))
    await store.send(.sidebar(.deleteSection(secID)))
    #expect(store.state.sidebarSections.isEmpty)
    #expect(!store.state.currentCollapsedSectionIDs.contains(SidebarSectionID.user(secID)))
  }

  @Test func timedHideSchedulesExpirationAndHideAllSkipsActiveSessions() async {
    let idle = makeSession("idle", age: 60)
    let running = makeSession("run", age: 30, busyMs: 1_000)
    var initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [web], sessions: [idle, running], activeSessionIDs: ["run"])
    )
    initial.hasConnected = true
    let clock = TestClock()
    let current = LockIsolated(now)
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = DateGenerator { current.value }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    defer { store.state.sidebarBox.hiddenEntries.withLock { $0 = [:] } }

    // Stale menu IDs include `run`, which must be skipped because it is active.
    await store.send(.sidebar(.hideAll(serverID: server.persistenceID, sectionID: nil, sessionIDs: ["idle", "run"], choice: .oneHour)))
    #expect(store.state.isHidden("idle"))
    #expect(!store.state.isHidden("run"))

    current.setValue(now.addingTimeInterval(3_600))
    await clock.advance(by: .seconds(3_600))
    await store.receive(.sidebar(.pruneHiddenSessions))
    #expect(!store.state.isHidden("idle"))
  }

  @Test func manualMoveInProjectGroupPreservesUnloadedRanksAndStaysInBucket() async {
    let w1 = makeSession("w1", projectID: "prj_web", dir: "/work/acme-web", age: 60)
    let a1 = makeSession("a1", projectID: "prj_api", dir: "/work/api-gateway", age: 90)
    let w2 = makeSession("w2", projectID: "prj_web", dir: "/work/acme-web", age: 120)
    let initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [web, api], sessions: [w1, a1, w2], activeSessionIDs: [])
    )
    initial.sidebarBox.preferences.withLock {
      $0.sort = .manual
      $0.manualGroupBy = .project
    }
    initial.sidebarBox.manualOrder.withLock {
      $0[server.persistenceID] = ["unloaded_old", "w1", "a1", "w2"]
    }
    let store = TestStore(initialState: initial) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    defer {
      store.state.sidebarBox.preferences.withLock { $0 = SidebarPreferences() }
      store.state.sidebarBox.manualOrder.withLock { $0 = [:] }
    }

    await store.send(.sidebar(.moveManualSession(sessionID: "w1", delta: 1)))
    let order = store.state.sidebarManualOrder[server.persistenceID] ?? []
    #expect(order.contains("unloaded_old"))
    #expect((order.firstIndex(of: "w2") ?? 0) < (order.firstIndex(of: "w1") ?? 0))
  }

  @Test func sidebarStateBoxIsSinglePointerAndStaleBusyStartIsIgnored() throws {
    #expect(MemoryLayout<SidebarStateBox>.size == MemoryLayout<UnsafeRawPointer>.size)
    var stale = makeSession("stale", age: 10, busyMs: 1_000)
    stale.idleMilliseconds = 5_000
    let fresh = makeSession("fresh", age: 10, busyMs: 9_000)
    #expect(SidebarProjection.compareStarted(fresh, stale))
    #expect(HomeFeature.State.Indicator.failed.isUnreadLike)
    #expect(HomeFeature.State.Indicator.unread.isUnreadLike)
    #expect(!HomeFeature.State.Indicator.attention.isUnreadLike)
    // Out-of-range busy timestamps must not trap Int64 conversion.
    let payload = try JSONDecoder().decode(OpenCodeClient.SessionPayload.self, from: Data(#"""
    {"id":"s_big","projectID":"prj_web","title":"Big","time":{"updated":1000,"busy":1e20},"location":{"directory":"/work/acme-web"}}
    """#.utf8))
    #expect(OpenCodeClient.session(from: payload).busyMilliseconds == nil)
  }

  @Test func defaultGroupingIsStatusAndSavedGroupingSurvivesDecode() throws {
    #expect(SidebarPreferences().groupBy == .status)
    #expect(SidebarPreferences().effectiveGroupBy == .status)
    var saved = SidebarPreferences()
    saved.groupBy = .none
    let decoded = try JSONDecoder().decode(SidebarPreferences.self, from: JSONEncoder().encode(saved))
    #expect(decoded.groupBy == .none)
  }
}
