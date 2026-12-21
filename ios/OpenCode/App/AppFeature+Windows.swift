import ComposableArchitecture
import Foundation

/// Multiple Windows on iPad (OC-512): a window beyond the first runs its
/// own `AppFeature` store, opened on its own session, beside the first
/// window's `OpenCodeApp.store`. Server access, caches, the event stream
/// (`SharedEventStreams`) and the session-list reads (`SharedReads`) are
/// process-wide and shared; navigation, the drawer, the sidebar, the composer
/// and the transcript are the window's own.
extension AppFeature.State {
  /// A further window's state: `target`'s server when known (otherwise the saved
  /// server's Home), restored on `target` (or, without one, the session the first
  /// window would restore). Its last-viewed session and sidebar live in memory,
  /// so switching sessions or hiding the sidebar here never changes the first
  /// window's.
  init(window target: SessionWindowTarget?) {
    @Shared(.lastViewedSessionIDs) var sharedLastViewed
    @Shared(.sessionReadDates) var sharedReadDates
    @Shared(.manuallyUnreadSessionKeys) var sharedManuallyUnread
    let originalLastViewed = sharedLastViewed
    let originalReadDates = sharedReadDates
    let originalManuallyUnread = sharedManuallyUnread
    if let target {
      let targeted = [target.serverID: target.sessionID]
      if sharedLastViewed != targeted {
        $sharedLastViewed.withLock { $0 = targeted }
      }
    }
    defer {
      if target != nil, sharedLastViewed != originalLastViewed {
        $sharedLastViewed.withLock { $0 = originalLastViewed }
      }
    }
    self.init()
    if let target, home?.server.persistenceID != target.serverID,
       let server = knownServers.first(where: { $0.persistenceID == target.serverID }) {
      // Discard any read-state mutation `self.init()` wrote while restoring the
      // default server we are immediately replacing (e.g. Open at Launch).
      if sharedReadDates != originalReadDates {
        $sharedReadDates.withLock { $0 = originalReadDates }
      }
      if sharedManuallyUnread != originalManuallyUnread {
        $sharedManuallyUnread.withLock { $0 = originalManuallyUnread }
      }
      let targeted = [target.serverID: target.sessionID]
      if sharedLastViewed != targeted {
        $sharedLastViewed.withLock { $0 = targeted }
      }
      @Dependency(\.homeSnapshotDate) var snapshotDate
      restoreCachedHome(for: server, status: .reconnecting, now: snapshotDate.now)
    }
    guard var home else { return }
    let serverID = home.server.persistenceID
    let remembered = if let target {
      target.serverID == serverID ? [serverID: target.sessionID] : [:]
    } else {
      home.lastViewedSessionIDs.filter { $0.key == serverID }
    }
    home.$lastViewedSessionIDs = Shared(value: remembered)
    home.$isSidebarShown = Shared(value: home.isSidebarShown)
    if target == nil {
      home.restoreInitialSession()
    }
    self.home = home
  }

  /// A call is live in this window (the root session owns calls).
  var hasLiveCall: Bool {
    home?.sessionDetail?.voice.map { !$0.phase.isTerminal } ?? false
  }
}

extension AppFeature.Action {
  /// Work that belongs to the app rather than a window, which only the
  /// window `WindowRoster` gives it to does: draining the system action inbox (quick actions,
  /// Spotlight, intents, notification taps), consuming shares, and
  /// publishing quick actions, Spotlight and widgets.
  var isAppWide: Bool {
    switch self {
    case .systemActionsTask, .pendingSharesRequested, .home(.systemPublishRequested):
      true
    default:
      false
    }
  }
}

/// The root reducer of every window's store. App-wide work runs only in the
/// window that owns it (`SceneWindows.ownsAppWideWork`), which with one
/// window is always that window, so it is exactly `base`. On iPad, a call
/// starts in only one window at a time: an action that
/// would start a second call while another window has one is undone, with a
/// warning haptic, before any of its effects run.
struct WindowAppFeature<Base: Reducer>: Reducer where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  typealias State = AppFeature.State
  typealias Action = AppFeature.Action
  let base: Base

  @Dependency(\.sceneWindow) var window
  @Dependency(\.haptics) var haptics
  @Dependency(\.screenAwake) var screenAwake

  // Deprecated itself so it may run the base reducer, as a store does:
  // a root wrapper, never called directly.
  @available(*, deprecated, message: "The store runs it; never call it directly")
  func reduce(into state: inout State, action: Action) -> Effect<Action> {
    if action.isAppWide, !SceneWindows.ownsAppWideWork(window) { return .none }
    guard SceneWindows.isSupported else { return base.reduce(into: &state, action: action) }
    let hadCall = state.hasLiveCall
    if !hadCall, SceneWindows.callIsElsewhere(window) {
      return reduceCheckingCallElsewhere(into: &state, action: action)
    }
    let effect = base.reduce(into: &state, action: action)
    let hasCall = state.hasLiveCall
    if hasCall != hadCall { SceneWindows.noteCall(window, active: hasCall) }
    return effect
  }

  @available(*, deprecated, message: "The store runs it; never call it directly")
  @inline(never)
  private func reduceCheckingCallElsewhere(into state: inout State, action: Action) -> Effect<Action> {
    let before = state
    let effect = base.reduce(into: &state, action: action)
    guard state.hasLiveCall else { return effect }
    let restoreAwake = state.keepsScreenAwake != before.keepsScreenAwake
    state = before
    if restoreAwake { screenAwake.set(before.keepsScreenAwake) }
    haptics.play(.warning)
    AppLog.voice.notice("Call refused: another window has one")
    return .none
  }
}

extension WindowAppFeature where Base == AppFeature {
  init() {
    self.init(base: AppFeature())
  }
}
