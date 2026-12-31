import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import OpenCode

private nonisolated enum DeinitTaskLocalProbe {
  @TaskLocal static var active = false
}

private nonisolated final class RecordingNotificationCenter: NotificationCenter, @unchecked Sendable {
  private struct RetainedToken: @unchecked Sendable {
    let value: any NSObjectProtocol
  }

  private struct Removed: Hashable {
    let id: ObjectIdentifier
    let name: Notification.Name?
    let hasObject: Bool
  }

  private struct State {
    var added: [(name: Notification.Name?, id: ObjectIdentifier)] = []
    var retainedTokens: [RetainedToken] = []
    var removed: Set<Removed> = []
  }

  private let state = Mutex(State())

  override func addObserver(
    forName name: NSNotification.Name?,
    object obj: Any?,
    queue: OperationQueue?,
    using block: @escaping @Sendable (Notification) -> Void
  ) -> any NSObjectProtocol {
    let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
    let id = ObjectIdentifier(token)
    let retained = RetainedToken(value: token)
    state.withLock {
      $0.added.append((name, id))
      $0.retainedTokens.append(retained)
    }
    return token
  }

  override func removeObserver(_ observer: Any) {
    let id = ObjectIdentifier(observer as AnyObject)
    state.withLock { _ = $0.removed.insert(Removed(id: id, name: nil, hasObject: false)) }
    super.removeObserver(observer)
  }

  override func removeObserver(_ observer: Any, name aName: NSNotification.Name?, object anObject: Any?) {
    let id = ObjectIdentifier(observer as AnyObject)
    state.withLock { _ = $0.removed.insert(Removed(id: id, name: aName, hasObject: anObject != nil)) }
    super.removeObserver(observer, name: aName, object: anObject)
  }

  func addedTokens(for name: Notification.Name) -> [ObjectIdentifier] {
    state.withLock { $0.added.filter { $0.name == name }.map(\.id) }
  }

  func didRemove(_ id: ObjectIdentifier, for name: Notification.Name) -> Bool {
    state.withLock { state in
      state.removed.contains { $0.id == id && ($0.name == nil || $0.name == name) && !$0.hasObject }
    }
  }
}

/// Verifies `nonisolated deinit` cleanup runs safely inside a `@TaskLocal`
/// binding (avoiding `swift_task_deinitOnExecutor`, `swiftlang/swift#88036`)
/// and, when released off the main thread, hops UI/MainActor teardown back to
/// the main actor without leaving state behind.
@MainActor
@Suite(.serialized)
struct NonisolatedDeinitSafetyTests {
  private final class Events {
    nonisolated deinit {}
    var log: [String] = []
  }

  @Test func micPressDeinitInsideTaskLocalReportsDragResetAndInterruption() {
    let events = Events()
    var press: MicPress? = MicPress(callbacks: MicPressCallbacks(
      onBegan: { events.log.append("began") },
      onDrag: { _ in events.log.append("drag") },
      onArmed: { _ in },
      onReleased: { events.log.append("released") },
      onLocked: { events.log.append("locked") },
      onInterrupted: {
        #expect(Thread.isMainThread)
        events.log.append("interrupted")
      }
    ))
    press?.began(at: ProcessInfo.processInfo.systemUptime)
    press?.holdElapsed()
    DeinitTaskLocalProbe.$active.withValue(true) {
      press = nil
    }
    #expect(events.log == ["began", "drag", "interrupted"])
  }

  @Test func micPressDeinitOffMainDeliversInterruptionOnMainThread() async {
    let events = Events()
    let ready = AsyncStream.makeStream(of: Void.self)
    let done = AsyncStream.makeStream(of: [String].self)
    var press: MicPress? = MicPress(callbacks: MicPressCallbacks(
      onBegan: { events.log.append("began") },
      onDrag: { _ in
        #expect(Thread.isMainThread)
        events.log.append("drag")
      },
      onArmed: { _ in },
      onReleased: {},
      onLocked: {},
      onInterrupted: {
        #expect(Thread.isMainThread)
        events.log.append("interrupted")
        done.continuation.yield(events.log)
        done.continuation.finish()
      }
    ))
    press?.began(at: ProcessInfo.processInfo.systemUptime)
    press?.holdElapsed()
    // Capture directly in the detached task instead of an outer `let`, whose
    // Debug lifetime extends past the `await` and deadlocks.
    let releaser = Task.detached { [captured = press] in
      for await _ in ready.stream { break }
      withExtendedLifetime(captured) {}
    }
    press = nil
    ready.continuation.finish()
    let recorded = await withTaskGroup(of: [String]?.self) { group in
      group.addTask {
        for await value in done.stream { return value }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(5))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    if let recorded {
      await releaser.value
      #expect(recorded == ["began", "drag", "interrupted"])
    } else {
      releaser.cancel()
      Issue.record("Timed out waiting for off-main MicPress deinit interruption")
    }
  }

  @Test func catchUpMotionStartDeinitFinishesPausedAnimatorAndRemovesFade() {
    let view = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    let animator = UIViewPropertyAnimator(duration: 0.25, curve: .linear) {
      view.alpha = 0.5
    }
    var motionStart: CatchUpMotionStart? = CatchUpMotionStart()
    motionStart?.hold(animator)
    motionStart?.holdFadeIn(view, key: "test-fade")
    #expect(animator.state == .active)
    #expect(!animator.isRunning)
    #expect(view.layer.animation(forKey: "test-fade") != nil)

    DeinitTaskLocalProbe.$active.withValue(true) {
      motionStart = nil
    }
    #expect(animator.state == .inactive)
    #expect(view.layer.animation(forKey: "test-fade") == nil)
  }

  @Test func catchUpNextFrameDeinitCancelsScheduledWorkInsideTaskLocal() {
    let events = Events()
    var nextFrame: CatchUpNextFrame? = CatchUpNextFrame()
    nextFrame?.schedule { events.log.append("fired") }
    #expect(nextFrame?.isPending == true)
    DeinitTaskLocalProbe.$active.withValue(true) {
      nextFrame = nil
    }
    #expect(events.log.isEmpty)
  }

  @Test func plusMenuCoordinatorDeinitRemovesKeyboardObserverInsideTaskLocal() throws {
    let center = RecordingNotificationCenter()
    var coordinator: PlusMenuWindowBridge.Coordinator? = PlusMenuWindowBridge.Coordinator(center: center)
    let keyboardTokens = center.addedTokens(for: UIResponder.keyboardWillHideNotification)
    #expect(keyboardTokens.count == 1)
    let keyboardToken = try #require(keyboardTokens.first)
    #expect(!center.didRemove(keyboardToken, for: UIResponder.keyboardWillHideNotification))
    weak var weakCoordinator = coordinator
    DeinitTaskLocalProbe.$active.withValue(true) {
      coordinator = nil
    }
    #expect(weakCoordinator == nil)
    #expect(center.didRemove(keyboardToken, for: UIResponder.keyboardWillHideNotification))
    center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
  }

  @Test func drawerRowCoordinatorDeinitMidHoldRemovesLiftAndResetsRow() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    defer {
      DrawerRowInteraction.Coordinator.cancelAllHeld()
      window.isHidden = true
      window.rootViewController = nil
    }

    var rowHeld = false
    let rowView = DrawerRowInteraction.DrawerRowView(frame: CGRect(x: 16, y: 120, width: 268, height: 52))
    rowView.onHeld = { rowHeld = $0 }
    root.view.addSubview(rowView)

    let interaction = DrawerRowInteraction(
      sessionID: "ses_deinit",
      select: {},
      pressed: {},
      menu: { UIMenu(children: []) },
      lifted: { _ in },
      reducedMotion: true
    )
    var coordinator: DrawerRowInteraction.Coordinator? = DrawerRowInteraction.Coordinator(row: interaction)
    #expect(coordinator?.hold(rowView) == true)
    #expect(rowHeld)
    #expect(window.subviews.contains { $0 is DrawerLiftView })

    DeinitTaskLocalProbe.$active.withValue(true) {
      coordinator = nil
    }
    #expect(!rowHeld)
    #expect(!window.subviews.contains { $0 is DrawerLiftView })
  }

  @Test func userBubbleSelectionTextViewDeinitCleansUpRecognizerInsideTaskLocal() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    let countOutsideTaps = {
      (window.gestureRecognizers ?? []).filter { String(describing: type(of: $0)).contains("OutsideSelectionTap") }.count
    }
    let baselineRecognizers = countOutsideTaps()
    var view: UserBubbleSelectionTextView? = UserBubbleSelectionTextView()
    view?.frame = CGRect(x: 16, y: 100, width: 240, height: 44)
    view?.configure(text: "Hello", dynamicTypeSize: .large, isPending: false)
    if let view { root.view.addSubview(view) }
    view?.layoutIfNeeded()
    #expect(countOutsideTaps() == baselineRecognizers + 1)

    DeinitTaskLocalProbe.$active.withValue(true) {
      view?.removeFromSuperview()
      view = nil
    }
    #expect(countOutsideTaps() == baselineRecognizers)
  }

  @Test func drawerListAccessibilityElementCursorSearchPreservesBreadthFirstOrder() {
    let root = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
    let firstBranch = UIView(frame: root.bounds)
    let secondBranch = UIView(frame: root.bounds)
    root.addSubview(firstBranch)
    root.addSubview(secondBranch)

    let deepMatch = UIView(frame: firstBranch.bounds)
    deepMatch.isAccessibilityElement = true
    deepMatch.accessibilityIdentifier = "dup"
    let intermediate = UIView(frame: firstBranch.bounds)
    firstBranch.addSubview(intermediate)
    intermediate.addSubview(deepMatch)

    let shallowMatch = UIView(frame: secondBranch.bounds)
    shallowMatch.isAccessibilityElement = true
    shallowMatch.accessibilityIdentifier = "dup"
    secondBranch.addSubview(shallowMatch)

    #expect(DrawerListController.accessibilityElement(identified: "dup", in: root) === shallowMatch)
    #expect(DrawerListController.accessibilityElement(identified: "absent", in: root) == nil)
  }
}