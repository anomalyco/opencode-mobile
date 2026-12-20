import ComposableArchitecture
import Foundation
import UIKit

/// Keeps the screen from dimming and locking while a voice call or dictation is
/// live and the app is in the foreground (`AppFeature.State.keepsScreenAwake`).
nonisolated struct ScreenAwakeClient: Sendable {
  /// True disables the idle timer for this window; false releases its hold,
  /// re-enabling the timer once no window holds it and only if this client
  /// disabled it, so other code that keeps the screen awake is never overruled.
  /// Synchronous on the main actor, so quick flips land in order.
  var set: @MainActor @Sendable (Bool) -> Void

  /// A client scoped to one window so multiple iPad windows never clear each
  /// other's hold.
  static func forWindow(_ id: UUID) -> Self {
    Self(set: { awake in IdleTimerHold.shared.set(awake, holder: id) })
  }

  /// Drops a discarded window's hold so closing a secondary iPad window mid-call
  /// or mid-dictation cannot leave the idle timer disabled.
  @MainActor static func releaseWindow(_ id: UUID) {
    IdleTimerHold.shared.set(false, holder: id)
  }
}

nonisolated extension ScreenAwakeClient: DependencyKey {
  static let liveValue = Self.forWindow(SceneWindow.liveValue.id)
  static let testValue = Self(set: { _ in })
}

nonisolated extension DependencyValues {
  var screenAwake: ScreenAwakeClient {
    get { self[ScreenAwakeClient.self] }
    set { self[ScreenAwakeClient.self] = newValue }
  }
}

/// Process-wide owner of `UIApplication.isIdleTimerDisabled`.
///
/// With `UIApplicationSupportsMultipleScenes` enabled and a programmatic scene
/// delegate, disabling the idle timer before a scene is active (for example on
/// returning from the background, when `scenePhase` first moves to `.inactive`,
/// or during a shortcut/widget launch) can leave `isIdleTimerDisabled == true`
/// without preventing Auto-Lock on the active scene. While any window holds a
/// wake request, re-assert on scene/app activation so UIKit forwards it to the
/// active scene.
@MainActor
final class IdleTimerHold {
  fileprivate static let shared = IdleTimerHold(
    isDisabled: { UIApplication.shared.isIdleTimerDisabled },
    setDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 }
  )

  private let isDisabled: () -> Bool
  private let setDisabled: (Bool) -> Void
  private let notifications: NotificationCenter
  private var holders: Set<UUID> = []
  private var didDisable = false
  private var observers: [any NSObjectProtocol] = []

  init(
    isDisabled: @escaping () -> Bool,
    setDisabled: @escaping (Bool) -> Void,
    notifications: NotificationCenter = .default
  ) {
    self.isDisabled = isDisabled
    self.setDisabled = setDisabled
    self.notifications = notifications
  }

  isolated deinit {
    removeObservers()
  }

  func set(_ awake: Bool, holder: UUID) {
    if awake {
      let wasEmpty = holders.isEmpty
      holders.insert(holder)
      installObserversIfNeeded()
      if !isDisabled() {
        setDisabled(true)
        didDisable = true
      }
      if wasEmpty {
        AppLog.voice.info("Screen awake on (owned=\(self.didDisable))")
      }
      return
    }
    guard holders.remove(holder) != nil, holders.isEmpty else { return }
    removeObservers()
    let released = didDisable
    if didDisable {
      setDisabled(false)
      didDisable = false
    }
    AppLog.voice.info("Screen awake off (released=\(released))")
  }

  private func reapply() {
    guard !holders.isEmpty else { return }
    if didDisable {
      // Bounce false -> true when UIKit still reports disabled so the setter
      // forwards to the newly active scene instead of short-circuiting.
      if isDisabled() { setDisabled(false) }
      setDisabled(true)
    } else if !isDisabled() {
      setDisabled(true)
      didDisable = true
    }
  }

  private func installObserversIfNeeded() {
    guard observers.isEmpty else { return }
    let names = [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification]
    observers = names.map { name in
      notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.reapply() }
      }
    }
  }

  private func removeObservers() {
    for observer in observers {
      notifications.removeObserver(observer)
    }
    observers.removeAll()
  }
}
