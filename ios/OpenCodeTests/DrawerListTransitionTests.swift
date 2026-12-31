import ComposableArchitecture
import Foundation
import Sharing
import Testing
import UIKit
@testable import OpenCode

struct DrawerListTransitionTests {
  private func structure(
    top: [DrawerListItem] = [],
    pinned: [DrawerListItem] = [],
    recents: [DrawerListItem] = [],
    serverID: String = "srv-1",
    search: String = "",
    footer: DrawerListFooter? = nil
  ) -> DrawerListStructure {
    DrawerListStructure(
      sections: [.top: top, .pinned: pinned, .recents: recents],
      serverID: serverID,
      search: search,
      footer: footer
    )
  }

  // MARK: - Recents transitions

  @Test func recentsReorderWhileOpenAnimatesAndCrossDissolvesUnderReduceMotion() {
    let before = structure(recents: [.header(.recents), .session("a"), .session("b"), .session("c")])
    let after = structure(recents: [.header(.recents), .session("c"), .session("a"), .session("b")])

    let normal = DrawerListController.transition(
      previous: before,
      next: after,
      hasApplied: true,
      isDrawerVisible: true
    )
    #expect(normal == .animate)

    let reduced = DrawerListController.transition(
      previous: before,
      next: after,
      hasApplied: true,
      isDrawerVisible: true,
      reducedMotion: true
    )
    #expect(reduced == .reducedCrossDissolve)
  }

  @Test func recentsAndPinnedReordersWhileScrollingSkipAnimation() {
    let beforeRecents = structure(recents: [.header(.recents), .session("a"), .session("b")])
    let afterRecents = structure(recents: [.header(.recents), .session("b"), .session("a")])
    #expect(
      DrawerListController.transition(
        previous: beforeRecents,
        next: afterRecents,
        hasApplied: true,
        isDrawerVisible: true,
        isScrolling: true
      ) == .none
    )

    let beforePins = structure(pinned: [.header(.pinned), .session("p1"), .session("p2")])
    let afterPins = structure(pinned: [.header(.pinned), .session("p2"), .session("p1")])
    #expect(
      DrawerListController.transition(
        previous: beforePins,
        next: afterPins,
        hasApplied: true,
        isDrawerVisible: true,
        isScrolling: true
      ) == .none
    )
  }

  @Test func recentsInsertAtTopWhileOpenAnimatesEvenWithLoadingFooter() {
    let before = structure(
      recents: [.header(.recents), .session("a"), .session("b"), .footer],
      footer: .loading
    )
    let after = structure(
      recents: [.header(.recents), .session("new"), .session("a"), .session("b"), .footer],
      footer: .loading
    )

    let result = DrawerListController.transition(
      previous: before,
      next: after,
      hasApplied: true,
      isDrawerVisible: true
    )
    #expect(result == .animate)
  }

  @Test func recentsDeleteWhileOpenAnimates() {
    let before = structure(recents: [.header(.recents), .session("a"), .session("b"), .session("c")])
    let after = structure(recents: [.header(.recents), .session("a"), .session("c")])

    #expect(
      DrawerListController.transition(
        previous: before,
        next: after,
        hasApplied: true,
        isDrawerVisible: true
      ) == .animate
    )

    let singleBefore = structure(recents: [.header(.recents), .session("a")])
    let singleAfter = structure(recents: [.empty])
    #expect(
      DrawerListController.transition(
        previous: singleBefore,
        next: singleAfter,
        hasApplied: true,
        isDrawerVisible: true
      ) == .animate
    )
  }

  @Test func recentsReorderWhileClosedOrRevealingSnaps() {
    let before = structure(recents: [.header(.recents), .session("a"), .session("b")])
    let after = structure(recents: [.header(.recents), .session("b"), .session("a")])

    #expect(
      DrawerListController.transition(
        previous: before,
        next: after,
        hasApplied: true,
        isDrawerVisible: false
      ) == .none
    )

    #expect(
      DrawerListController.transition(
        previous: before,
        next: after,
        hasApplied: true,
        isDrawerVisible: true,
        isRevealing: true
      ) == .none
    )

    // Pin changes accumulated while the drawer was shut also snap on the opening reveal pass.
    let pinsBefore = structure(pinned: [.header(.pinned), .session("p1")])
    let pinsAfter = structure(pinned: [.header(.pinned), .session("p1"), .session("p2")])
    #expect(
      DrawerListController.transition(
        previous: pinsBefore,
        next: pinsAfter,
        hasApplied: true,
        isDrawerVisible: true,
        isRevealing: true
      ) == .none
    )
  }

  @Test func paginationTailAppendSnaps() {
    let before = structure(
      recents: [.header(.recents), .session("a"), .session("b"), .footer],
      footer: .loading
    )
    let afterMore = structure(
      recents: [.header(.recents), .session("a"), .session("b"), .session("c"), .session("d"), .footer],
      footer: .loading
    )
    let afterEnd = structure(
      recents: [.header(.recents), .session("a"), .session("b"), .session("c"), .session("d")],
      footer: nil
    )

    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterMore,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterEnd,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )
  }

  @Test func initialUnloadedToPopulatedSnapsWhileLoadedEmptyAnimates() {
    let loadedEmpty = structure(recents: [.empty])
    let bare = structure(recents: [])
    let footerOnly = structure(recents: [.footer], footer: .loading)
    let populated = structure(recents: [.header(.recents), .session("a"), .session("b")])

    // Creating a first session from a settled empty state animates in cleanly.
    #expect(
      DrawerListController.transition(
        previous: loadedEmpty,
        next: populated,
        hasApplied: true,
        isDrawerVisible: true
      ) == .animate
    )
    // Unloaded empty or loading-footer placeholders snap when the first page lands.
    #expect(
      DrawerListController.transition(
        previous: bare,
        next: populated,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: footerOnly,
        next: populated,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: populated,
        next: populated,
        hasApplied: false,
        isDrawerVisible: true
      ) == .none
    )
  }

  @Test func searchQueryChangeAndPinDragSnap() {
    let before = structure(recents: [.header(.recents), .session("a"), .session("b")], search: "")
    let afterSearch = structure(recents: [.header(.recents), .session("b")], search: "b")

    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterSearch,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )

    // Async search results arriving for the same active query also snap.
    let searchResultsArrived = structure(recents: [.header(.recents), .session("b"), .session("c")], search: "b")
    #expect(
      DrawerListController.transition(
        previous: afterSearch,
        next: searchResultsArrived,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )

    let reordered = structure(recents: [.header(.recents), .session("b"), .session("a")], search: "")
    #expect(
      DrawerListController.transition(
        previous: before,
        next: reordered,
        hasApplied: true,
        isDrawerVisible: true,
        pinDragActive: true
      ) == .none
    )
  }

  @Test func ghostAndServerSwapsKeepDedicatedTransitions() {
    let live = structure(recents: [.header(.recents), .session("a"), .session("b")], serverID: "srv-1")
    let ghosts = structure(recents: [.header(.recents), .ghost(0), .ghost(1)], serverID: "srv-2")
    let liveServer2 = structure(recents: [.header(.recents), .session("x"), .session("y")], serverID: "srv-2")

    #expect(
      DrawerListController.transition(
        previous: live,
        next: ghosts,
        hasApplied: true,
        isDrawerVisible: true,
        hasServerSwap: true
      ) == .serverSwap
    )
    #expect(
      DrawerListController.transition(
        previous: ghosts,
        next: liveServer2,
        hasApplied: true,
        isDrawerVisible: true,
        hasServerSwap: true
      ) == .swapCrossDissolve
    )
    #expect(
      DrawerListController.transition(
        previous: live,
        next: liveServer2,
        hasApplied: true,
        isDrawerVisible: true,
        hasServerSwap: false
      ) == .swapCrossDissolve
    )
    // Ghost placeholders on the same server never trigger layout move animations.
    let sameServerGhosts = structure(recents: [.header(.recents), .ghost(0), .ghost(1)], serverID: "srv-1")
    #expect(
      DrawerListController.transition(
        previous: live,
        next: sameServerGhosts,
        hasApplied: true,
        isDrawerVisible: true,
        hasServerSwap: false
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: sameServerGhosts,
        next: live,
        hasApplied: true,
        isDrawerVisible: true,
        hasServerSwap: false
      ) == .none
    )
  }

  @Test func nonSessionChangesDoNotAnimate() {
    let base = structure(
      top: [],
      pinned: [.header(.pinned), .session("p1")],
      recents: [.header(.recents), .session("a"), .session("b")]
    )
    let withShortcutAndHeader = structure(
      top: [.catchUp],
      pinned: [.header(.pinned), .session("p1")],
      recents: [.session("a"), .session("b"), .archived]
    )

    #expect(
      DrawerListController.transition(
        previous: base,
        next: withShortcutAndHeader,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )
  }

  @Test func pinnedChangesAndEnvironmentGuardsPreserveBehavior() {
    let before = structure(
      pinned: [.header(.pinned), .session("p1")],
      recents: [.header(.recents), .session("a"), .session("b")]
    )
    let afterPin = structure(
      pinned: [.header(.pinned), .session("p1"), .session("a")],
      recents: [.header(.recents), .session("b")]
    )

    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterPin,
        hasApplied: true,
        isDrawerVisible: true
      ) == .animate
    )
    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterPin,
        hasApplied: true,
        isDrawerVisible: true,
        windowAttached: false
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: before,
        next: afterPin,
        hasApplied: true,
        isDrawerVisible: true,
        animationsEnabled: false
      ) == .none
    )
  }

  // MARK: - Host smoke test

  @MainActor
  @Test func hostControllerAppliesAnimatedRecentsReorderInsertAndDeleteCleanly() throws {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    func session(_ id: String, title: String = "", updated: TimeInterval) -> OpenCodeSession {
      OpenCodeSession(
        id: id,
        title: title.isEmpty ? id : title,
        projectID: "p",
        directory: "/project",
        updatedAt: Date(timeIntervalSince1970: updated)
      )
    }

    let initialState = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: .init(
          projects: [],
          sessions: [
            session("s1", updated: 300),
            session("s2", updated: 200),
            session("s3", updated: 100),
          ],
          activeSessionIDs: []
        )
      )
    }

    let store = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    } operation: {
      Store(initialState: initialState) { HomeFeature() }
    }

    let inputs = DrawerListInputs(
      selectedSessionID: nil,
      reducedMotion: false,
      increasedContrast: false,
      isDrawerVisible: true,
      customBottom: false,
      hardBottomEdge: false,
      topGap: 0,
      bottomGap: 0,
      style: DrawerListStyle()
    )
    let controller = DrawerListController(
      store: store,
      pinDrag: DrawerPinDrag(),
      timeReveal: DrawerTimeReveal(),
      headerScroll: DrawerHeaderScrollState(),
      shortcutMotion: DrawerShortcutMotion(),
      serverSwap: ServerSwapMotion(),
      inputs: inputs,
      actions: DrawerListActions(select: { _ in }, menu: { _, _ in UIMenu(children: []) }, openCatchUp: {}, openWhatsNew: {})
    )

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
    window.rootViewController = controller
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    controller.loadViewIfNeeded()
    controller.view.frame = window.bounds
    controller.view.layoutIfNeeded()
    #expect(controller.items.filter(\.isSession) == [.session("s1"), .session("s2"), .session("s3")])

    // Reorder s3 to the top while also changing its title (combined move + reconfigureItems).
    var reordered = store.state
    reordered.sessions = [
      session("s3", title: "s3 updated", updated: 400),
      session("s1", updated: 300),
      session("s2", updated: 200),
    ]
    store.send(.playgroundReplaceState(reordered))
    controller.view.layoutIfNeeded()
    #expect(controller.items.filter(\.isSession) == [.session("s3"), .session("s1"), .session("s2")])

    // Insert a new session at the top and remove s2.
    var insertedAndDeleted = store.state
    insertedAndDeleted.sessions = [
      session("s4", updated: 500),
      session("s3", title: "s3 updated", updated: 400),
      session("s1", updated: 300),
    ]
    store.send(.playgroundReplaceState(insertedAndDeleted))
    controller.view.layoutIfNeeded()
    #expect(controller.items.filter(\.isSession) == [.session("s4"), .session("s3"), .session("s1")])
  }
  // MARK: - Launch & hydration stability

  @Test func hydrationAndHiddenDrawerChangesSnap() {
    var before = structure(
      pinned: [.header(.pinned), .session("p1")],
      recents: [.header(.recents), .session("a"), .session("b")]
    )
    before.isHydrating = true
    let after = structure(
      pinned: [.header(.pinned), .session("p1")],
      recents: [.header(.recents), .session("b"), .session("a")]
    )
    #expect(
      DrawerListController.transition(
        previous: before,
        next: after,
        hasApplied: true,
        isDrawerVisible: true
      ) == .none
    )

    // Pin changes while the drawer is closed snap instead of animating off screen.
    let pinsBefore = structure(pinned: [.header(.pinned), .session("p1")])
    let pinsAfter = structure(pinned: [.header(.pinned), .session("p1"), .session("p2")])
    #expect(
      DrawerListController.transition(
        previous: pinsBefore,
        next: pinsAfter,
        hasApplied: true,
        isDrawerVisible: false
      ) == .none
    )

    // Server swaps while closed or revealing snap instead of running swap animations.
    let srv1 = structure(recents: [.header(.recents), .session("a")], serverID: "srv-1")
    let srv2 = structure(recents: [.header(.recents), .ghost(0)], serverID: "srv-2")
    #expect(
      DrawerListController.transition(
        previous: srv1,
        next: srv2,
        hasApplied: true,
        isDrawerVisible: false,
        hasServerSwap: true
      ) == .none
    )
    #expect(
      DrawerListController.transition(
        previous: srv1,
        next: srv2,
        hasApplied: true,
        isDrawerVisible: true,
        isRevealing: true,
        hasServerSwap: true
      ) == .none
    )
  }

  @Test func applyShortcutMountedUpdatesTopAndHeadersInPlace() {
    var model = DrawerListModel()
    model.style.sectionBreak = .hairline
    model.sections = [
      .top: [],
      .pinned: [.session("p1")],
      .recents: [.header(.recents), .session("a")],
    ]
    model.applyShortcutMounted(catchUp: true, whatsNew: false)
    #expect(model.sections[.top] == [.catchUp])
    #expect(model.sections[.pinned] == [.header(.pinned), .session("p1")])
    #expect(model.headerFollows[.pinned] == true)
    #expect(model.headerFollows[.recents] == true)

    model.applyShortcutMounted(catchUp: false, whatsNew: false)
    #expect(model.sections[.top] == [])
    #expect(model.sections[.pinned] == [.session("p1")])
    #expect(model.headerFollows[.pinned] == false)
  }

  @Test @MainActor func staleCachedRelaunchKeepsUnreadAndAttentionWithoutFlashingRunning() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let saved = OpenCodeServer(url: "https://stability.example", username: "dev", password: "secret")
    let unread = OpenCodeSession(
      id: "ses_unread", title: "Unread", projectID: "p", directory: "/p",
      updatedAt: now.addingTimeInterval(-600), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let waiting = OpenCodeSession(
      id: "ses_wait", title: "Waiting", projectID: "p", directory: "/p",
      updatedAt: now.addingTimeInterval(-600), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let staleRun = OpenCodeSession(
      id: "ses_run", title: "Running", projectID: "p", directory: "/p",
      updatedAt: now.addingTimeInterval(-600)
    )
    let cache = CachedHomeSnapshot(
      serverID: saved.persistenceID,
      snapshot: .init(projects: [], sessions: [waiting, unread, staleRun], activeSessionIDs: [staleRun.id, waiting.id]),
      capturedAt: now.addingTimeInterval(-600),
      attentionSessionIDs: [waiting.id]
    )
    let app = withDependencies { $0.homeSnapshotDate = .constant(now) } operation: { () -> AppFeature.State in
      let persisted = AppFeature.State()
      persisted.$savedServer.withLock { $0 = saved }
      persisted.$cachedHomeSnapshots.withLock { $0[saved.persistenceID] = cache }
      return AppFeature.State()
    }
    let home = try #require(app.home)
    #expect(home.connectionStatus == .reconnecting)
    #expect(home.indicator(for: waiting) == .attention)
    #expect(home.indicator(for: unread) == .unread)
    #expect(home.indicator(for: staleRun) == .none)
    #expect(home.drawerBadge(excluding: nil) == .attention)
    // Equal timestamps tie-break deterministically by ascending session ID.
    #expect(home.recentSessions.map(\.id) == ["ses_run", "ses_unread", "ses_wait"])
  }

  @Test @MainActor func unloadedDraftWaitsForSnapshotBeforeColdLaunchReady() {
    let saved = OpenCodeServer(url: "https://empty-cache.example", username: "dev", password: "secret")
    var app = AppFeature.State()
    app.restoreCachedHome(for: saved, status: .reconnecting, now: Date(timeIntervalSince1970: 1_000))
    #expect(app.home?.sessionDetail?.session == nil)
    #expect(app.home?.snapshotLoaded == false)
    #expect(app.isColdLaunchContentReady == false)
    app.home?.snapshotLoaded = true
    #expect(app.isColdLaunchContentReady == true)
  }

  @Test @MainActor func sessionCellHeightMatchesAcrossSelection() {
    let server = OpenCodeServer(url: "https://height.example", username: "dev", password: "")
    let session = OpenCodeSession(id: "s", title: "Row", projectID: "p", directory: "/p", updatedAt: .now)
    let style = DrawerListStyle()
    let base = DrawerListRow(
      session: session, isPinnedSection: false, selected: false, indicator: .none,
      muted: false, unread: false, isLifted: false, time: "now", project: nil,
      server: server, reducedMotion: false, increasedContrast: false, style: style
    )
    var selected = base
    selected.selected = true
    let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraLarge)
    #expect(DrawerListSessionCell.height(for: base, traits: traits) == DrawerListSessionCell.height(for: selected, traits: traits))
  }

  // MARK: - Live recents reorder gate

  @Test func reorderGateMatchesOnlyPureLiveRecentsReorders() {
    let before = structure(recents: [.groupHeader("status:running"), .session("a"), .groupHeader("status:idle"), .session("b")])
    let after = structure(recents: [.groupHeader("status:idle"), .session("b"), .session("a")])
    #expect(DrawerReorderGate.isLiveRecentsReorder(
      previous: before, next: after, hasApplied: true, isDrawerVisible: true, isRevealing: false, pinDragActive: false
    ))
    // Inserts, collapses, pin changes, search, server switches, and sort/groupBy changes apply immediately.
    let collapsed = structure(recents: [.groupHeader("status:running"), .groupHeader("status:idle"), .session("b")])
    #expect(!DrawerReorderGate.isLiveRecentsReorder(
      previous: before, next: collapsed, hasApplied: true, isDrawerVisible: true, isRevealing: false, pinDragActive: false
    ))
    let pinnedChanged = structure(pinned: [.session("p")], recents: after.sections[.recents] ?? [])
    #expect(!DrawerReorderGate.isLiveRecentsReorder(
      previous: before, next: pinnedChanged, hasApplied: true, isDrawerVisible: true, isRevealing: false, pinDragActive: false
    ))
    var regrouped = after
    regrouped.groupBy = .none
    #expect(!DrawerReorderGate.isLiveRecentsReorder(
      previous: before, next: regrouped, hasApplied: true, isDrawerVisible: true, isRevealing: false, pinDragActive: false
    ))
    var manualBefore = before; manualBefore.sort = .manual
    var manualAfter = after; manualAfter.sort = .manual
    #expect(!DrawerReorderGate.isLiveRecentsReorder(
      previous: manualBefore, next: manualAfter, hasApplied: true, isDrawerVisible: true, isRevealing: false, pinDragActive: false
    ))
    #expect(!DrawerReorderGate.isLiveRecentsReorder(
      previous: before, next: after, hasApplied: true, isDrawerVisible: true, isRevealing: true, pinDragActive: false
    ))
  }

  @Test func reorderGateDefersWhileScrollingAndCoalescesChurn() {
    var gate = DrawerReorderGate(coalesceInterval: 0.35)
    // While scrolling, live reorders wait until the scroll settles.
    #expect(gate.decide(isLiveReorder: true, isScrolling: true, now: 10.0) == .deferUntilScrollEnds)
    // Non-reorder changes always apply immediately, even while scrolling.
    #expect(gate.decide(isLiveReorder: false, isScrolling: true, now: 10.0) == .apply(animate: true))
    // First idle reorder applies immediately with animation.
    #expect(gate.decide(isLiveReorder: true, isScrolling: false, now: 10.5) == .apply(animate: true))
    // Rapid follow-ups inside the window are deferred.
    if case let .deferFor(delay) = gate.decide(isLiveReorder: true, isScrolling: false, now: 10.6) {
      #expect(abs(delay - 0.25) < 0.001)
    } else {
      Issue.record("Expected deferFor inside coalesce window")
    }
    // Next tick right after the window applies without stacking another spring.
    #expect(gate.decide(isLiveReorder: true, isScrolling: false, now: 10.9) == .apply(animate: false))
    // After a quiet gap, animation resumes.
    #expect(gate.decide(isLiveReorder: true, isScrolling: false, now: 12.0) == .apply(animate: true))
  }
}
