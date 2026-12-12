import ComposableArchitecture
import Foundation
import Sharing
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SessionKeyboardShortcutsTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let otherServer = OpenCodeServer(url: "http://localhost:4097", username: "", password: "")

  private func session(
    _ id: String,
    title: String? = nil,
    updated: TimeInterval,
    parentID: String? = nil,
    unread: Bool = false,
    archived: Int64? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: title ?? id,
      projectID: "proj",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 2_000,
      viewedMilliseconds: unread ? 1_000 : 2_000,
      parentID: parentID,
      archivedMilliseconds: archived
    )
  }

  private func makeHome(
    server: OpenCodeServer? = nil,
    sessions: [OpenCodeSession],
    activeIDs: Set<String> = [],
    openSession: OpenCodeSession? = nil,
    draft: Bool = false
  ) -> HomeFeature.State {
    let targetServer = server ?? self.server
    return withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var state = HomeFeature.State(
        server: targetServer,
        snapshot: .init(
          projects: [OpenCodeProject(id: "proj", name: "opencode", directory: "/project")],
          sessions: sessions,
          activeSessionIDs: activeIDs
        )
      )
      state.connectionStatus = .connected
      for session in sessions {
        state.transcriptCache[session.id] = []
      }
      if let openSession {
        state.sessionDetail = state.makeDetail(for: openSession, cachedItems: [])
      } else if draft {
        state.sessionDetail = state.makeDraft()
      }
      return state
    }
  }

  // MARK: - Default sidebar order

  @Test func defaultSidebarOrderPinnedThenRecentsExcludesArchivedHiddenSubagentsAndServerSwitch() {
    let sessions = [
      session("recent_old", updated: 100),
      session("pin_second", updated: 200),
      session("recent_new", updated: 500),
      session("pin_first", updated: 50),
      session("archived_row", updated: 900, archived: 1_700_000_000_000),
      session("archiving_row", updated: 850),
      session("hidden_row", updated: 800),
      session("subagent_row", updated: 950, parentID: "recent_new"),
    ]
    var state = makeHome(sessions: sessions, openSession: sessions[2])
    let prefix = server.persistenceID + "|"
    state.$pinnedSessionKeys.withLock { $0 = [prefix + "pin_first", "other|recent_old", prefix + "pin_second"] }
    state.$hiddenSessionKeys.withLock { $0 = [prefix + "hidden_row"] }
    state.inboxSidebarStatus.archivedIDs = ["archiving_row"]
    defer {
      state.$pinnedSessionKeys.withLock { $0 = [] }
      state.$hiddenSessionKeys.withLock { $0 = [] }
    }

    let snapshot = SessionKeyboardShortcuts.snapshot(
      state: state,
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(snapshot.orderedSessionIDs == ["pin_first", "pin_second", "recent_new", "recent_old"])
    #expect(snapshot.directEntries.map(\.id) == ["pin_first", "pin_second", "recent_new", "recent_old"])
    #expect(snapshot.directEntries.map(\.slot) == [1, 2, 3, 4])

    // While switching servers (ghost state), shortcuts must be empty and blocked.
    state.switchingTo = otherServer
    let switching = SessionKeyboardShortcuts.snapshot(
      state: state,
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(switching.isBlockedByOverlay)
    #expect(switching.orderedSessionIDs.isEmpty)
    #expect(switching.directEntries.isEmpty)
    #expect(switching.directTarget(slot: 1) == nil)
    #expect(switching.relativeTarget(.next) == nil)
    #expect(!switching.canFocusSearch)
    #expect(!switching.canStartNewSession)
  }

  // MARK: - Inbox Sidebar order

  @Test func inboxSidebarOrderMatchesNeedsInputUnreadNewestIgnoringPins() {
    let sessions = [
      session("read_old", updated: 100),
      session("unread_new", updated: 400, unread: true),
      session("waiting", updated: 50),
      session("newest_read", updated: 500),
      session("unread_old", updated: 200, unread: true),
      session("archived", updated: 900, unread: true, archived: 1_700_000_000_000),
      session("subagent", updated: 950, parentID: "newest_read", unread: true),
    ]
    var state = makeHome(sessions: sessions, openSession: sessions[3])
    state.attentionSessionIDs = ["waiting"]
    // Pin read_old — Inbox Sidebar must ignore pins.
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey("read_old")] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }

    let expectedInboxOrder = state.inboxSidebarRows().map(\.id)
    #expect(expectedInboxOrder == ["waiting", "unread_new", "unread_old", "newest_read", "read_old"])

    let snapshot = SessionKeyboardShortcuts.snapshot(
      state: state,
      isSearching: false,
      useInboxSidebar: true
    )
    #expect(snapshot.orderedSessionIDs == expectedInboxOrder)
    #expect(snapshot.directEntries.map(\.id) == expectedInboxOrder)
  }

  // MARK: - Direct ⌘1–⌘9 resolution

  @Test func directSlotsCapAtNineAndOmitEmptySlotsAndCleanTitles() {
    let longTitle = "Refactor   session\nkeyboard   shortcuts   across   multi-window   iPadOS scenes"
    var sessions: [OpenCodeSession] = (1...12).map { index in
      let title: String = switch index {
      case 1: "   \n  "
      case 2: longTitle
      default: "Session \(index)"
      }
      return session("s\(index)", title: title, updated: TimeInterval(100 - index))
    }
    let state = makeHome(sessions: sessions, openSession: sessions[0])
    let snapshot = SessionKeyboardShortcuts.snapshot(state: state, isSearching: false, useInboxSidebar: false)

    #expect(snapshot.orderedSessionIDs.count == 12)
    #expect(snapshot.directEntries.count == 9)
    #expect(snapshot.directEntries.map(\.slot) == Array(1...9))
    #expect(snapshot.directEntries[0].title == "Untitled Session")
    #expect(snapshot.directEntries[1].title.hasSuffix("…"))
    #expect(!snapshot.directEntries[1].title.contains("\n"))
    #expect(snapshot.directEntries[1].title.count <= SessionKeyboardShortcuts.maxTitleLength + 1)

    // Slot 1 is already active on top -> nil (no-op).
    #expect(snapshot.directTarget(slot: 1) == nil)
    #expect(!snapshot.canSelectDirect(slot: 1))
    // Valid slots 2...9 resolve to s2...s9.
    for slot in 2...9 {
      #expect(snapshot.directTarget(slot: slot) == "s\(slot)")
    }
    // Out-of-range slots return nil.
    #expect(snapshot.directTarget(slot: 0) == nil)
    #expect(snapshot.directTarget(slot: -1) == nil)
    #expect(snapshot.directTarget(slot: 10) == nil)

    // Fewer than 9 sessions omit unused slots.
    sessions = Array(sessions.prefix(3))
    let small = makeHome(sessions: sessions, draft: true)
    let smallSnap = SessionKeyboardShortcuts.snapshot(state: small, isSearching: false, useInboxSidebar: false)
    #expect(smallSnap.directEntries.count == 3)
    #expect(smallSnap.directTarget(slot: 3) == "s3")
    #expect(smallSnap.directTarget(slot: 4) == nil)
  }

  @Test func directShortcutOnRootWithPushedSubagentReturnsRootAndPopsBack() async {
    let root = session("root", title: "Root", updated: 200)
    let second = session("second", title: "Second", updated: 100)
    let child = session("child", title: "Explore", updated: 250, parentID: "root")
    var state = makeHome(sessions: [root, second, child], openSession: root)
    state.pushSubagent(child)

    let snapshot = SessionKeyboardShortcuts.snapshot(state: state, isSearching: false, useInboxSidebar: false)
    #expect(snapshot.rootSessionID == "root")
    #expect(snapshot.topSessionID == "child")
    // Slot 1 is "root", which differs from topSessionID ("child") -> resolves to "root".
    #expect(snapshot.directTarget(slot: 1) == "root")
    #expect(snapshot.canSelectDirect(slot: 1))

    // Selecting "root" via .sessionTapped pops the subagent back to root.
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.shareInbox.donateSuggestion = { _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("root"))
    #expect(store.state.subagentStack.isEmpty)
    #expect(store.state.topDetail?.session?.id == "root")

    let afterPop = SessionKeyboardShortcuts.snapshot(state: store.state, isSearching: false, useInboxSidebar: false)
    #expect(afterPop.directTarget(slot: 1) == nil)
    await store.finish()
  }

  // MARK: - Relative ⌥⌘↑ / ⌥⌘↓ resolution

  @Test func relativeNavigationClampsAtEndsAndStepsThroughMiddle() {
    let sessions = [
      session("first", updated: 300),
      session("middle", updated: 200),
      session("last", updated: 100),
    ]

    let atFirst = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: sessions, openSession: sessions[0]),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(atFirst.relativeTarget(.previous) == nil)
    #expect(atFirst.relativeTarget(.next) == "middle")

    let atMiddle = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: sessions, openSession: sessions[1]),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(atMiddle.relativeTarget(.previous) == "first")
    #expect(atMiddle.relativeTarget(.next) == "last")

    let atLast = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: sessions, openSession: sessions[2]),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(atLast.relativeTarget(.previous) == "middle")
    #expect(atLast.relativeTarget(.next) == nil)

    let empty = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: [], draft: true),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(empty.relativeTarget(.previous) == nil)
    #expect(empty.relativeTarget(.next) == nil)
  }

  @Test func relativeNavigationOnDraftAndArchivedSessionFallsBackToFirstOnNext() {
    let active1 = session("a1", updated: 300)
    let active2 = session("a2", updated: 200)
    let archived = session("arch", updated: 400, archived: 1_700_000_000_000)

    let onDraft = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: [active1, active2], draft: true),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(onDraft.rootSessionID == nil)
    #expect(onDraft.relativeTarget(.next) == "a1")
    #expect(onDraft.relativeTarget(.previous) == nil)

    // Viewing an archived session that is excluded from the sidebar list.
    let onArchived = SessionKeyboardShortcuts.snapshot(
      state: makeHome(sessions: [active1, active2, archived], openSession: archived),
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(onArchived.rootSessionID == "arch")
    #expect(onArchived.orderedSessionIDs == ["a1", "a2"])
    #expect(onArchived.relativeTarget(.next) == "a1")
    #expect(onArchived.relativeTarget(.previous) == nil)
  }

  @Test func relativeNavigationWithPushedSubagentAnchorsOnRoot() {
    let first = session("first", updated: 300)
    let middle = session("middle", updated: 200)
    let last = session("last", updated: 100)
    let child = session("child", updated: 350, parentID: "middle")
    var state = makeHome(sessions: [first, middle, last, child], openSession: middle)
    state.pushSubagent(child)

    let snapshot = SessionKeyboardShortcuts.snapshot(state: state, isSearching: false, useInboxSidebar: false)
    #expect(snapshot.rootSessionID == "middle")
    #expect(snapshot.topSessionID == "child")
    #expect(snapshot.relativeTarget(.previous) == "first")
    #expect(snapshot.relativeTarget(.next) == "last")
  }

  // MARK: - Overlay, search, and connection guards

  @Test func guardsBlockOverlaysSearchAndDisconnectedNewSession() {
    let sessions = [
      session("s1", updated: 200),
      session("s2", updated: 100),
    ]
    let base = makeHome(sessions: sessions, openSession: sessions[0])

    func assertAllBlocked(_ mutated: (inout HomeFeature.State) -> Void, appOverlay: Bool = false, label: String) {
      var s = base
      mutated(&s)
      let snap = SessionKeyboardShortcuts.snapshot(
        state: s,
        isSearching: false,
        useInboxSidebar: false,
        isBlockedByAppOverlay: appOverlay
      )
      #expect(snap.isBlockedByOverlay, "\(label): overlay must block")
      #expect(!snap.canNavigateSessions, "\(label): navigation disabled")
      #expect(!snap.canFocusSearch, "\(label): search disabled")
      #expect(!snap.canStartNewSession, "\(label): new session disabled")
      #expect(snap.directEntries.isEmpty, "\(label): no direct entries")
      #expect(snap.directTarget(slot: 2) == nil, "\(label): direct nil")
      #expect(snap.relativeTarget(.next) == nil, "\(label): relative nil")
    }

    assertAllBlocked({ $0.isSettingsShown = true }, label: "Settings")
    assertAllBlocked({ $0.whatsNew.isPresented = true }, label: "What's New")
    assertAllBlocked({ $0.catchUp = HomeFeature.CatchUp(queue: ["s1"], returnSessionID: "s1") }, label: "Catch Up")
    assertAllBlocked({ $0.inboxSidebarStatus.selection = InboxSidebarSelection(ids: ["s1"]) }, label: "Inbox multi-select")
    assertAllBlocked({ $0.inboxSidebarStatus.archived.isShown = true }, label: "Archived page")
    assertAllBlocked({ $0.pendingDeletion = sessions[0] }, label: "Pending deletion")
    assertAllBlocked({ $0.pendingRename = SessionRenamePrompt(id: UUID(0), sessionID: "s1", originalTitle: "s1") }, label: "Pending rename")
    assertAllBlocked({ $0.switchingTo = otherServer }, label: "Server switch")
    assertAllBlocked({ _ in }, appOverlay: true, label: "App-level overlay")

    // Active search disables ⌘1–⌘9 and ⌥⌘↑/↓ while keeping ⌘F and ⇧⌘N available.
    let whileSearching = SessionKeyboardShortcuts.snapshot(
      state: base,
      isSearching: true,
      useInboxSidebar: false
    )
    #expect(!whileSearching.isBlockedByOverlay)
    #expect(whileSearching.isSearchActive)
    #expect(whileSearching.canFocusSearch)
    #expect(whileSearching.canStartNewSession)
    #expect(!whileSearching.canNavigateSessions)
    #expect(whileSearching.directEntries.isEmpty)
    #expect(whileSearching.directTarget(slot: 2) == nil)
    #expect(whileSearching.relativeTarget(.next) == nil)

    // Non-empty query also disables session navigation even if `isSearching` wasn't set.
    var withQuery = base
    withQuery.search = "s2"
    let querySnap = SessionKeyboardShortcuts.snapshot(state: withQuery, isSearching: false, useInboxSidebar: false)
    #expect(querySnap.isSearchActive)
    #expect(!querySnap.canNavigateSessions)
    #expect(querySnap.directTarget(slot: 1) == nil)
    #expect(querySnap.relativeTarget(.next) == nil)

    // Disconnected blocks ⇧⌘N while still allowing session navigation and search.
    var disconnected = base
    disconnected.connectionStatus = .disconnected
    let discSnap = SessionKeyboardShortcuts.snapshot(state: disconnected, isSearching: false, useInboxSidebar: false)
    #expect(!discSnap.canStartNewSession)
    #expect(discSnap.canFocusSearch)
    #expect(discSnap.canNavigateSessions)
    #expect(discSnap.directTarget(slot: 2) == "s2")
    #expect(discSnap.relativeTarget(.next) == "s2")
  }

  // MARK: - Multi-window isolation

  @Test func multiWindowStatesResolveIndependentShortcutSnapshots() {
    let window1Sessions = [
      session("w1_a", title: "Window One Alpha", updated: 300),
      session("w1_b", title: "Window One Beta", updated: 200),
    ]
    let window2Sessions = [
      session("w2_x", title: "Window Two X", updated: 500),
      session("w2_y", title: "Window Two Y", updated: 400),
      session("w2_z", title: "Window Two Z", updated: 100),
    ]

    var window1 = makeHome(server: server, sessions: window1Sessions, openSession: window1Sessions[0])
    var window2 = makeHome(server: otherServer, sessions: window2Sessions, openSession: window2Sessions[1])
    window1.isSettingsShown = true
    window2.isSettingsShown = false

    let snap1 = SessionKeyboardShortcuts.snapshot(state: window1, isSearching: false, useInboxSidebar: false)
    let snap2 = SessionKeyboardShortcuts.snapshot(state: window2, isSearching: false, useInboxSidebar: false)

    // Window 1 is blocked by its own Settings; Window 2 stays fully navigable on its own sessions.
    #expect(snap1.isBlockedByOverlay)
    #expect(snap1.directEntries.isEmpty)
    #expect(snap1.relativeTarget(.next) == nil)

    #expect(!snap2.isBlockedByOverlay)
    #expect(snap2.orderedSessionIDs == ["w2_x", "w2_y", "w2_z"])
    #expect(snap2.directEntries.map(\.title) == ["Window Two X", "Window Two Y", "Window Two Z"])
    #expect(snap2.directTarget(slot: 1) == "w2_x")
    #expect(snap2.directTarget(slot: 2) == nil) // active in Window 2
    #expect(snap2.directTarget(slot: 3) == "w2_z")
    #expect(snap2.relativeTarget(.previous) == "w2_x")
    #expect(snap2.relativeTarget(.next) == "w2_z")
  }

  // MARK: - Session-level overlays, UIKit modals, and active voice calls

  @Test func sessionLevelOverlaysBlockOnRootAndSubagentWhileFloatingCallStaysUnblocked() async throws {
    let root = session("root", title: "Root", updated: 300)
    let second = session("second", title: "Second", updated: 200)
    let child = session("child", title: "Child", updated: 350, parentID: "root")
    let base = makeHome(sessions: [root, second, child], openSession: root)
    let shell = OpenCodeShell(id: "sh_1", command: "bun test", sessionID: root.id, isListed: true)

    func assertBlocked(
      _ mutate: (inout HomeFeature.State) -> Void,
      hasPresentedModal: Bool = false,
      label: String
    ) {
      var state = base
      mutate(&state)
      let snap = SessionKeyboardShortcuts.snapshot(
        state: state,
        isSearching: false,
        useInboxSidebar: false,
        hasPresentedModal: hasPresentedModal
      )
      #expect(snap.isBlockedByOverlay, "\(label): must block shortcuts")
      #expect(!snap.canNavigateSessions, "\(label): navigation must be disabled")
      #expect(!snap.canFocusSearch, "\(label): search must be disabled")
      #expect(!snap.canStartNewSession, "\(label): new session must be disabled")
      #expect(snap.directEntries.isEmpty, "\(label): direct entries must be empty")
      #expect(snap.directTarget(slot: 2) == nil, "\(label): direct target must be nil")
      #expect(snap.relativeTarget(.next) == nil, "\(label): relative target must be nil")
    }

    // Root session pickers / sheets.
    for picker in [
      SessionFeature.State.ActivePicker.model,
      .project,
      .requests,
      .session,
      .media,
    ] {
      assertBlocked({ $0.sessionDetail?.activePicker = picker }, label: "Root activePicker.\(picker.rawValue)")
    }
    assertBlocked(
      { $0.sessionDetail?.folderBrowser = FolderBrowserFeature.State(server: self.server) },
      label: "Root folderBrowser"
    )
    assertBlocked(
      { $0.sessionDetail?.shellOutput = ShellOutputFeature.State(server: self.server, directory: "/project", shell: shell) },
      label: "Root shellOutput"
    )
    assertBlocked(
      { $0.sessionDetail?.browser.pageID = UUID(0) },
      label: "Root browser.isOpen"
    )
    assertBlocked(
      {
        var voice = VoiceFeature.State(server: self.server, session: root)
        voice.pendingAIConsent = .openAI
        $0.sessionDetail?.voice = voice
      },
      label: "Root voice.pendingAIConsent"
    )

    // Pushed subagent overlays must also block.
    assertBlocked(
      {
        $0.pushSubagent(child)
        $0.subagentStack[0].activePicker = .model
      },
      label: "Subagent activePicker"
    )
    assertBlocked(
      {
        $0.pushSubagent(child)
        $0.subagentStack[0].folderBrowser = FolderBrowserFeature.State(server: self.server)
      },
      label: "Subagent folderBrowser"
    )
    assertBlocked(
      {
        $0.pushSubagent(child)
        $0.subagentStack[0].shellOutput = ShellOutputFeature.State(server: self.server, directory: "/project", shell: shell)
      },
      label: "Subagent shellOutput"
    )
    assertBlocked(
      {
        $0.pushSubagent(child)
        $0.subagentStack[0].browser.pageID = UUID(1)
      },
      label: "Subagent browser.isOpen"
    )

    // Presented UIKit modal flag blocks shortcuts (MediaViewerController, Camera, Queued Messages).
    assertBlocked({ _ in }, hasPresentedModal: true, label: "Presented UIKit modal")

    // Active floating voice call (without pending AI consent) stays UNBLOCKED.
    var withCall = base
    var liveVoice = VoiceFeature.State(server: server, session: root)
    liveVoice.phase = .live
    liveVoice.pendingAIConsent = nil
    withCall.sessionDetail?.voice = liveVoice
    let callSnap = SessionKeyboardShortcuts.snapshot(
      state: withCall,
      isSearching: false,
      useInboxSidebar: false
    )
    #expect(!callSnap.isBlockedByOverlay)
    #expect(callSnap.canNavigateSessions)
    #expect(callSnap.canFocusSearch)
    #expect(callSnap.canStartNewSession)
    #expect(callSnap.directTarget(slot: 2) == "second")
    #expect(callSnap.relativeTarget(.next) == "second")

    // Real UIWindow modal detection (UIKit presentedViewController check).
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let rootVC = UIViewController()
    window.rootViewController = rootVC
    window.makeKeyAndVisible()
    defer {
      rootVC.dismiss(animated: false)
      window.rootViewController = nil
      window.isHidden = true
    }

    #expect(!SessionKeyboardShortcuts.hasPresentedModalController(in: nil))
    #expect(!SessionKeyboardShortcuts.hasPresentedModalController(in: window))
    await withCheckedContinuation { continuation in
      rootVC.present(UIViewController(), animated: false) {
        continuation.resume()
      }
    }
    #expect(SessionKeyboardShortcuts.hasPresentedModalController(in: window))
    await withCheckedContinuation { continuation in
      rootVC.dismiss(animated: false) {
        continuation.resume()
      }
    }
    #expect(!SessionKeyboardShortcuts.hasPresentedModalController(in: window))
  }

  // MARK: - Inbox Sidebar lightweight ordering & Equatable scene

  @Test func inboxSidebarShortcutsAvoidObservingTranscriptCacheAndProjects() {
    let sessions = [
      session("read_old", updated: 100),
      session("unread_new", updated: 400, unread: true),
      session("waiting", updated: 50),
      session("newest_read", updated: 500),
    ]
    let storage = ProtectedFileStorage.inMemory()
    let persistence = TranscriptCachePersistence.make(storage: storage)

    withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.transcriptCachePersistence = persistence
    } operation: {
      var initial = HomeFeature.State(
        server: server,
        snapshot: .init(
          projects: [OpenCodeProject(id: "proj", name: "opencode", directory: "/project")],
          sessions: sessions,
          activeSessionIDs: []
        )
      )
      initial.connectionStatus = .connected
      initial.attentionSessionIDs = ["waiting"]
      initial.sessionDetail = initial.makeDetail(for: sessions[3], cachedItems: [])
      let store = Store(initialState: initial) { HomeFeature() }

      // Lightweight order matches full inboxSidebarRows() order.
      let lightweight = store.state.inboxSidebarOrderedSessions().map(\.id)
      let full = store.state.inboxSidebarRows().map(\.id)
      #expect(lightweight == full)
      #expect(lightweight == ["waiting", "unread_new", "newest_read", "read_old"])

      // Computing the shortcut snapshot under Inbox Sidebar must NOT subscribe
      // to @Shared(.cachedTranscriptSnapshots) or state.projects.
      let invalidated = LockIsolated(false)
      let snap = withObservationTracking {
        SessionKeyboardShortcuts.snapshot(
          state: store.state,
          isSearching: false,
          useInboxSidebar: true
        )
      } onChange: {
        invalidated.setValue(true)
      }
      #expect(snap.orderedSessionIDs == lightweight)

      store.state.$cachedTranscriptSnapshots.withLock {
        $0 = CachedTranscriptSnapshots(entries: [
          .init(
            serverID: server.persistenceID,
            sessionID: "newest_read",
            updatedAt: Date(timeIntervalSince1970: 500),
            items: [.userText(id: "u1", text: "Hello")]
          ),
        ])
      }
      defer {
        store.state.$cachedTranscriptSnapshots.withLock { $0 = CachedTranscriptSnapshots() }
      }
      #expect(!invalidated.value, "Background transcript cache writes must not invalidate shortcut snapshots")
    }
  }

  @Test func duplicateSessionIDsAreDeduplicatedInOrderedSessions() {
    let first = session("dup", title: "First Copy", updated: 300)
    let second = session("dup", title: "Second Copy", updated: 200)
    let other = session("other", title: "Other", updated: 100)
    var state = makeHome(sessions: [first, other], openSession: other)
    let key = state.sessionKey("dup")
    state.$pinnedSessionKeys.withLock { $0 = [key, key] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    state.sessions.append(second)

    let defaultSnap = SessionKeyboardShortcuts.snapshot(state: state, isSearching: false, useInboxSidebar: false)
    #expect(defaultSnap.orderedSessionIDs == ["dup", "other"])
    #expect(defaultSnap.directEntries.map(\.id) == ["dup", "other"])

    let inboxSnap = SessionKeyboardShortcuts.snapshot(state: state, isSearching: false, useInboxSidebar: true)
    #expect(inboxSnap.orderedSessionIDs == ["dup", "other"])
    #expect(inboxSnap.directEntries.map(\.id) == ["dup", "other"])
  }

  @Test func shortcutSceneEquatableComparesWindowIdentityAndSnapshot() {
    let sessions = [
      session("s1", updated: 200),
      session("s2", updated: 100),
    ]
    let state1 = makeHome(sessions: sessions, openSession: sessions[0])
    var state2 = state1
    state2.isSettingsShown = true

    let storeA = Store(initialState: state1) { HomeFeature() }
    let storeB = Store(initialState: state1) { HomeFeature() }
    let snap1 = SessionKeyboardShortcuts.snapshot(state: state1, isSearching: false, useInboxSidebar: false)
    let snap2 = SessionKeyboardShortcuts.snapshot(state: state2, isSearching: false, useInboxSidebar: false)

    let sceneA1 = SessionKeyboardShortcutsScene(
      windowID: ObjectIdentifier(storeA),
      snapshot: snap1,
      onSelectDirect: { _ in },
      onSelectRelative: { _ in },
      onFocusSearch: {},
      onStartNewSession: {}
    )
    let sceneA2 = SessionKeyboardShortcutsScene(
      windowID: ObjectIdentifier(storeA),
      snapshot: snap1,
      onSelectDirect: { _ in },
      onSelectRelative: { _ in },
      onFocusSearch: {},
      onStartNewSession: {}
    )
    let sceneAChanged = SessionKeyboardShortcutsScene(
      windowID: ObjectIdentifier(storeA),
      snapshot: snap2,
      onSelectDirect: { _ in },
      onSelectRelative: { _ in },
      onFocusSearch: {},
      onStartNewSession: {}
    )
    let sceneB = SessionKeyboardShortcutsScene(
      windowID: ObjectIdentifier(storeB),
      snapshot: snap1,
      onSelectDirect: { _ in },
      onSelectRelative: { _ in },
      onFocusSearch: {},
      onStartNewSession: {}
    )

    #expect(sceneA1 == sceneA2)
    #expect(sceneA1 != sceneAChanged)
    #expect(sceneA1 != sceneB)
  }

  // MARK: - Search focus request

  @Test func searchFocusRequestIncrementsMonotonicallyWithoutPrematurelyFocusing() {
    let search = DrawerSearchState()
    #expect(search.focusRequest == 0)
    #expect(!search.isFocused)
    search.requestFocus()
    #expect(search.focusRequest == 1)
    #expect(!search.isFocused)
    search.requestFocus()
    #expect(search.focusRequest == 2)
    #expect(!search.isFocused)
  }

  @Test func deferredDrawerSearchPillReflectsRealFocusInsteadOfPrematurelySettingState() async throws {
    let state = makeHome(sessions: [session("s1", updated: 100)], draft: true)
    let store = Store(initialState: state) { HomeFeature() }
    let search = DrawerSearchState()
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: DrawerSearchPill(
        state: search,
        store: store,
        reducedMotion: true,
        onEnd: {}
      )
    )
    window.rootViewController = host
    window.isHidden = true
    defer {
      DrawerKeyboardHold.setDrawerSearching(false)
      window.rootViewController = nil
      window.isHidden = true
    }

    // While the hosting window is hidden and cannot grant first responder,
    // requesting focus must not prematurely set state.isFocused = true.
    search.isSearching = true
    search.requestFocus()
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
    #expect(!search.isFocused)

    // Once the host becomes visible and onArrived retries requestFocus(),
    // real @FocusState promotion sets state.isFocused = true.
    window.makeKeyAndVisible()
    host.view.layoutIfNeeded()
    search.requestFocus()
    try await Task.sleep(for: .milliseconds(100))
    #expect(search.isFocused)
  }
}