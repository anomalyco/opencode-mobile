import ComposableArchitecture
import Foundation
import Sharing
import SwiftUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import OpenCode

/// Regression tests for the P2-drawer audit fixes.
/// Serialized because the UIKit drawer tests share the app's single scene and
/// `DrawerKeyboardHold` / `DrawerProjectIconRequests` static state.
@MainActor
@Suite(.serialized)
struct P2drawerTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(
    _ id: String,
    title: String? = nil,
    updated: TimeInterval = 10,
    idle: Int64 = 2_000,
    viewed: Int64 = 1_000,
    parentID: String? = nil,
    archived: Int64? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: title ?? id,
      projectID: "p",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: idle,
      viewedMilliseconds: viewed,
      parentID: parentID,
      archivedMilliseconds: archived
    )
  }

  private final class FieldBox {
    var field: UITextField?
  }

  private struct FieldProbe: UIViewRepresentable {
    let box: FieldBox
    func makeUIView(context: Context) -> UITextField {
      let field = UITextField()
      box.field = field
      return field
    }
    func updateUIView(_ field: UITextField, context: Context) {}
  }

  private final class ScriptedPan: DirectionalPanGestureRecognizer {
    var scripted: UIGestureRecognizer.State = .possible
    var dx: CGFloat = 0
    override var state: UIGestureRecognizer.State {
      get { scripted }
      set { scripted = newValue }
    }
    override var isRevealingTimes: Bool { false }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: dx, y: 0) }
  }

  private func postKeyboardFrame(_ frame: CGRect) {
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: frame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
        UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
      ]
    )
  }

  // MARK: - C091

  @Test func dismantleUIViewControllerReleasesKeyboardHoldAndStopsSpring() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let keys = UIWindow(windowScene: scene)
    let findKeys = DrawerKeyboardHold.keyboardWindow
    DrawerKeyboardHold.keyboardWindow = { _ in keys }
    let box = FieldBox()
    let controller = SessionDrawerViewController(
      content: FieldProbe(box: box),
      drawer: Color.black,
      chrome: Color.gray,
      preview: { _ in Color.white },
      width: 330,
      reducedMotion: false,
      isPresented: false
    )
    let window = UIWindow(windowScene: scene)
    let screenBounds = window.screen.bounds
    keys.frame = screenBounds
    window.frame = screenBounds
    defer {
      DrawerKeyboardHold.setDrawerSearching(false)
      controller.keyboardHold.release()
      controller.stopSpring()
      box.field?.resignFirstResponder()
      controller.viewDidDisappear(false)
      window.rootViewController = nil
      window.isHidden = true
      keys.isHidden = true
      DrawerKeyboardHold.keyboardWindow = findKeys
      postKeyboardFrame(.zero)
    }

    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    let field = try #require(box.field)
    postKeyboardFrame(CGRect(x: 0, y: screenBounds.maxY - 320, width: screenBounds.width, height: 320))
    #expect(field.becomeFirstResponder())

    controller.beginDrag()
    controller.drag(translation: 120)
    controller.setPresented(true, animated: true)
    DrawerKeyboardHold.setDrawerSearching(true)

    #expect(DrawerKeyboardHold.isHeld(field))
    #expect(DrawerKeyboardHold.excludesKeyboard)
    #expect(DrawerKeyboardMonitor.shared.isHoldingKeyboard)
    #expect(controller.spring != nil)
    if !PrivateAPI.isDisabled {
      #expect(keys.transform.tx == 120)
      #expect(keys.layer.mask != nil)
    }

    // Dismantle without calling `viewDidDisappear`.
    SessionDrawerContainer<FieldProbe, Color, Color, Color>.dismantleUIViewController(controller, coordinator: ())

    #expect(!DrawerKeyboardHold.isHeld(field))
    #expect(!DrawerKeyboardHold.excludesKeyboard)
    #expect(!DrawerKeyboardMonitor.shared.isHoldingKeyboard)
    #expect(keys.transform == .identity)
    #expect(keys.layer.mask == nil)
    #expect(controller.spring == nil)
  }

  // MARK: - C093

  @Test func programmaticSetPresentedCancelsActivePan() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let drawer = SessionDrawerViewController(
      content: Color.clear,
      drawer: Color.clear,
      chrome: Color.clear,
      preview: { _ in Color.clear },
      width: 300,
      reducedMotion: true,
      isPresented: false
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    window.rootViewController = drawer
    window.isHidden = false
    drawer.view.layoutIfNeeded()
    defer {
      drawer.stopSpring()
      drawer.finishModeTransition()
      drawer.pageStack.finishTransition()
      drawer.setPresented(false, animated: false)
      window.isHidden = true
      window.rootViewController = nil
    }

    let pan = ScriptedPan(target: nil, action: nil)
    pan.state = .began
    pan.dx = 10
    drawer.handlePan(pan)
    pan.state = .changed
    pan.dx = 60
    drawer.handlePan(pan)
    #expect(drawer.isPanInFlight)
    #expect(drawer.cardView.transform.tx == 60)

    drawer.setPresented(true, animated: false)
    #expect(drawer.isPresented)
    #expect(drawer.cardView.transform.tx == 300)
    #expect(!drawer.isPanInFlight)
    #expect(drawer.ignoresPanUntilItEnds)

    // Remaining events from the canceled pan are ignored and cannot override the settle.
    pan.state = .changed
    pan.dx = 15
    drawer.handlePan(pan)
    #expect(drawer.cardView.transform.tx == 300)

    pan.state = .cancelled
    drawer.handlePan(pan)
    #expect(drawer.isPresented)
    #expect(drawer.cardView.transform.tx == 300)
    #expect(!drawer.ignoresPanUntilItEnds)

    // A subsequent pan works normally again.
    let next = ScriptedPan(target: nil, action: nil)
    next.state = .began
    next.dx = -20
    drawer.handlePan(next)
    #expect(drawer.isPanInFlight)
    #expect(drawer.cardView.transform.tx == 280)
  }

  // MARK: - C077

  @Test func catchUpMarkAllReadSkipsArchivedArchivingAndSubagentSessions() async {
    let live = session("live", updated: 40)
    let archived = session("archived", updated: 30, archived: 1_500)
    let archiving = session("archiving", updated: 20)
    let subagent = session("subagent", updated: 10, parentID: "live")
    let sessions = [live, archived, archiving, subagent]

    let state = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var home = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: [])
      )
      home.inboxSidebarStatus.archivedIDs = ["archiving"]
      return home
    }

    let receipts = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.haptics.play = { _ in }
      $0.openCodeClient.viewSession = { _, id, _ in receipts.withValue { $0.append(id) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    await store.skipReceivedActions()

    #expect(receipts.value == ["live"])
    let byID = Dictionary(uniqueKeysWithValues: store.state.sessions.map { ($0.id, $0) })
    #expect(store.state.indicator(for: byID["live"]!) == .none)
    #expect(store.state.indicator(for: byID["archived"]!) == .unread)
    #expect(store.state.indicator(for: byID["archiving"]!) == .unread)
    #expect(store.state.indicator(for: byID["subagent"]!) == .unread)
  }

  // MARK: - C084

  @Test func inAppNoticesSkipArchivedRootSessionsAndClearWhenArchived() async throws {
    let live = session("live", title: "Live", idle: 1_000, viewed: 1_000)
    let archived = session("archived", title: "Archived", idle: 1_000, viewed: 1_000, archived: 1_500)
    let state = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var home = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: [live, archived], activeSessionIDs: [])
      )
      home.hasConnected = true
      home.noticeReadiness = .settled
      home.sessionDetail = home.makeDraft()
      home.sessionDetail?.isVisible = true
      return home
    }

    let haptics = LockIsolated<[String]>([])
    let announcements = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = TestClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.inAppNoticeSettings = .constant(.needsInput)
      $0.haptics = .recording(haptics)
      $0.accessibilityAnnouncer = .init { text, urgent in
        announcements.withValue { $0.append(urgent ? "urgent: \(text)" : text) }
      }
      $0.deliveredNotifications = .init(removeAll: { _ in }, removeNeedsInput: { _ in })
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "offline")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.attentionRefreshed(["archived"]))
    #expect(store.state.inAppNotice == nil)
    #expect(haptics.value.isEmpty)
    #expect(announcements.value.isEmpty)

    await store.send(.attentionRefreshed(["live"]))
    #expect(store.state.inAppNotice?.target == .session("live"))

    var updated = store.state.sessions
    let liveIndex = try #require(updated.firstIndex { $0.id == "live" })
    updated[liveIndex].archivedMilliseconds = 3_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: updated, activeSessionIDs: [])))
    #expect(store.state.inAppNotice == nil)
    await store.skipInFlightEffects()
  }

  // MARK: - C087

  @Test func drawerSelectionChangesScreenForSubagentOrOpenBrowser() async {
    let root = session("root", updated: 30, idle: 1_000, viewed: 1_000)
    let other = session("other", updated: 20, idle: 1_000, viewed: 1_000)
    let child = session("child", updated: 10, idle: 1_000, viewed: 1_000, parentID: "root")
    let all = [root, other, child]

    var state = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var home = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: all, activeSessionIDs: [])
      )
      home.transcriptCache["root"] = []
      home.transcriptCache["child"] = []
      home.sessionDetail = home.makeDetail(for: root, cachedItems: [])
      return home
    }

    #expect(!HomeView.selectionChangesScreen("root", in: state))
    #expect(HomeView.selectionChangesScreen("other", in: state))

    state.sessionDetail?.browser.pageID = UUID(0)
    #expect(HomeView.selectionChangesScreen("root", in: state))

    state.sessionDetail?.browser.pageID = nil
    state.pushSubagent(child)
    #expect(HomeView.selectionChangesScreen("root", in: state))

    state.sessionDetail?.browser.pageID = UUID(0)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.haptics.play = { _ in }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, id in all.first { $0.id == id } ?? root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, s in .init(sessions: [s], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped("root"))
    await store.finish()
    #expect(store.state.subagentStack.isEmpty)
    #expect(store.state.sessionDetail?.browser.isOpen == false)
  }

  // MARK: - C089

  @Test func drawerArchivedTriggerChangesOnConnectAndServerSwitchAndRetriesAfterFailure() async {
    let offline = DrawerArchivedTrigger(visible: true, connected: false, serverID: "s1")
    let online = DrawerArchivedTrigger(visible: true, connected: true, serverID: "s1")
    let switched = DrawerArchivedTrigger(visible: true, connected: true, serverID: "s2")
    #expect(offline != online)
    #expect(online != switched)
    #expect(online == DrawerArchivedTrigger(visible: true, connected: true, serverID: "s1"))

    let alpha = session("alpha", updated: 300, idle: 2_000, viewed: 2_000, archived: 300_000)
    let state = HomeFeature.State(
      server: server,
      snapshot: .init(
        projects: [OpenCodeProject(id: "p", name: "opencode", directory: "/project")],
        sessions: [session("live", updated: 500, idle: 2_000, viewed: 2_000)],
        activeSessionIDs: []
      )
    )
    let fails = LockIsolated(true)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.haptics.play = { _ in }
      $0.openCodeClient.archivedSessionPage = { _, _, _ throws(OpenCodeClientError) in
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [alpha], next: nil)
      }
    }

    await store.send(.inboxSidebar(.archived(.listRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(failed: true)
    }

    fails.withValue { $0 = false }
    await store.send(.inboxSidebar(.archived(.listRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(next: nil)
      $0.inboxSidebarStatus.archived.sessions = [alpha]
    }
  }

  // MARK: - C090

  @Test func oversizedProjectIconDataURLsReturnNilWithoutCaching() {
    DrawerProjectIconRequests.purge()
    defer { DrawerProjectIconRequests.purge() }

    #if DEBUG
    let madeBefore = DrawerProjectIconRequests.made
    #endif

    let oversizedBase64Body = "data:image/png;base64," + String(repeating: "A", count: ProjectIcon.maxBase64BodyUTF8Bytes + 4)
    #expect(ProjectIcon.decodeDataURL(oversizedBase64Body) == nil)

    let oversizedDecodedBase64 = "data:image/png;base64," + String(repeating: "AAAA", count: (ProjectIcon.maxInputBytes / 3) + 2)
    #expect(ProjectIcon.decodeDataURL(oversizedDecodedBase64) == nil)

    let oversizedPercent = "data:image/svg+xml," + String(repeating: "%41", count: ProjectIcon.maxInputBytes + 1)
    #expect(ProjectIcon.decodeDataURL(oversizedPercent) == nil)

    let oversizedRaw = "data:image/svg+xml," + String(repeating: "a", count: ProjectIcon.maxDataURLUTF8Bytes)
    #expect(ProjectIcon.decodeDataURL(oversizedRaw) == nil)

    let project = OpenCodeProject(
      id: "p_oversized",
      name: "Oversized",
      directory: "/oversized",
      icon: OpenCodeProjectIcon(url: oversizedRaw)
    )
    #expect(project.iconRequest(on: server) == nil)
    #expect(DrawerProjectIconRequests.request(for: project, on: server) == nil)

    #if DEBUG
    #expect(DrawerProjectIconRequests.made == madeBefore)
    #endif

    #expect(ProjectIcon.decodeDataURL("DATA:IMAGE/PNG;base64,AAAA") == Data([0, 0, 0]))
    let uppercaseRequest = ProjectIconRequest(server: server, projectID: "p_ok", source: "DATA:image/png;base64,AAAA")
    #expect(uppercaseRequest.isVersioned)
  }

  // MARK: - C074

  #if DEBUG || PERF
  @Test func drawerListPerfProbeReleasesOnRemovalFromWindow() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.isHidden = true
    defer {
      window.rootViewController = nil
      window.isHidden = true
    }

    weak var weakProbe: DrawerListPerfProbe.ProbeView?
    autoreleasepool {
      let probe = DrawerListPerfProbe.ProbeView()
      weakProbe = probe
      window.addSubview(probe)
      #expect(weakProbe != nil)
      probe.removeFromSuperview()
    }
    #expect(weakProbe == nil)
  }

  @MainActor
  @Test func drawerListPerfProbeDefersWhileHiddenAndStartsWhenShown() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.isHidden = false
    let container = UIView(frame: window.bounds)
    container.isHidden = true
    let unrelated = UIView(frame: window.bounds)
    window.addSubview(container)
    window.addSubview(unrelated)
    defer {
      container.removeFromSuperview()
      unrelated.removeFromSuperview()
      window.isHidden = true
    }

    weak var weakProbe: DrawerListPerfProbe.ProbeView?
    autoreleasepool {
      let probe = DrawerListPerfProbe.ProbeView()
      weakProbe = probe
      container.addSubview(probe)
      #expect(probe.isWaitingToShow)
      #expect(!probe.isMeasuring)

      NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: unrelated)
      #expect(probe.isWaitingToShow)
      #expect(!probe.isMeasuring)

      container.isHidden = false
      NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: container)
      #expect(!probe.isWaitingToShow)
      #expect(probe.isMeasuring)

      probe.removeFromSuperview()
      #expect(!probe.isMeasuring)
    }
    #expect(weakProbe == nil)

    // Initially visible sidebar in a hidden window waits until the window becomes visible.
    let hiddenWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    hiddenWindow.isHidden = true
    defer { hiddenWindow.isHidden = true }
    weak var weakSidebarProbe: DrawerListPerfProbe.ProbeView?
    autoreleasepool {
      let probe = DrawerListPerfProbe.ProbeView()
      weakSidebarProbe = probe
      hiddenWindow.addSubview(probe)
      #expect(probe.isWaitingToShow)
      #expect(!probe.isMeasuring)

      hiddenWindow.isHidden = false
      NotificationCenter.default.post(name: UIWindow.didBecomeVisibleNotification, object: hiddenWindow)
      #expect(!probe.isWaitingToShow)
      #expect(probe.isMeasuring)

      probe.removeFromSuperview()
    }
    #expect(weakSidebarProbe == nil)
  }
  #endif
}
