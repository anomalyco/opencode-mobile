import ComposableArchitecture
import Sharing
import SwiftUI
import UIKit

/// Hardware keyboard shortcuts for session navigation on iPad and external
/// keyboards: ⌘1–⌘9 direct jump, ⌥⌘↑/⌥⌘↓ relative step, ⌘F sidebar search,
/// and ⇧⌘N new session.
///
/// Each window publishes its own `SessionKeyboardShortcutsScene` through
/// `.focusedSceneValue`, read by `SessionNavigationCommands` via `@FocusedValue`
/// so the `WindowGroup`'s commands always reflect and act on the focused window alone.
enum SessionKeyboardShortcuts {
  nonisolated static let maxDirectSlots = 9
  nonisolated static let maxTitleLength = 40

  nonisolated enum Direction: Equatable, Sendable {
    case previous
    case next
  }

  nonisolated struct Entry: Equatable, Identifiable, Sendable {
    var id: String
    /// 1-based shortcut slot (`1...9`), corresponding to `⌘1`–`⌘9`.
    var slot: Int
    /// Cleaned, truncated title shown in the hold-⌘ command HUD.
    var title: String

    var keyEquivalent: KeyEquivalent {
      KeyEquivalent(Character("\(slot)"))
    }
  }

  nonisolated struct Snapshot: Equatable, Sendable {
    /// Full visible sidebar session order when navigation is enabled; empty
    /// while blocked by an overlay, searching, or switching servers.
    var orderedSessionIDs: [String]
    /// Up to 9 entries for `⌘1`–`⌘9` in the hold-⌘ HUD.
    var directEntries: [Entry]
    /// Root session currently shown (highlighted row in the sidebar); `nil` on a draft.
    var rootSessionID: String?
    /// Topmost screen's session ID (differs from `rootSessionID` when a subagent is pushed).
    var topSessionID: String?
    var isBlockedByOverlay: Bool
    var isSearchActive: Bool
    var canStartNewSession: Bool

    var canFocusSearch: Bool { !isBlockedByOverlay }
    var canNavigateSessions: Bool { !isBlockedByOverlay && !isSearchActive }

    /// Resolves `⌘1`–`⌘9` (1-based `slot`). Returns `nil` when disabled, out of
    /// range, or already viewing that session on the top screen. When a subagent
    /// is pushed over that root, returns the root ID so selecting it pops back.
    func directTarget(slot: Int) -> String? {
      guard canNavigateSessions,
            (1...SessionKeyboardShortcuts.maxDirectSlots).contains(slot),
            orderedSessionIDs.indices.contains(slot - 1)
      else { return nil }
      let targetID = orderedSessionIDs[slot - 1]
      return topSessionID == targetID ? nil : targetID
    }

    func canSelectDirect(slot: Int) -> Bool {
      directTarget(slot: slot) != nil
    }

    /// Resolves `⌥⌘↑` (`.previous`) or `⌥⌘↓` (`.next`). Anchors on the root
    /// session (`rootSessionID`), clamps at ends without wrapping, and falls back
    /// to the first session on `.next` when on a draft or unlisted (e.g. archived)
    /// session.
    func relativeTarget(_ direction: Direction) -> String? {
      guard canNavigateSessions, !orderedSessionIDs.isEmpty else { return nil }
      guard let anchorID = rootSessionID,
            let currentIndex = orderedSessionIDs.firstIndex(of: anchorID)
      else {
        return direction == .next ? orderedSessionIDs.first : nil
      }
      switch direction {
      case .previous:
        return currentIndex > 0 ? orderedSessionIDs[currentIndex - 1] : nil
      case .next:
        return currentIndex + 1 < orderedSessionIDs.count ? orderedSessionIDs[currentIndex + 1] : nil
      }
    }
  }

  /// Cleans and truncates a session title for the hold-⌘ HUD, falling back to
  /// "Untitled Session" when empty.
  nonisolated static func menuTitle(for rawTitle: String) -> String {
    let cleaned = rawTitle
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    guard !cleaned.isEmpty else { return "Untitled Session" }
    guard cleaned.count > maxTitleLength else { return cleaned }
    let prefix = String(cleaned.prefix(maxTitleLength)).trimmingCharacters(in: .whitespaces)
    return prefix + "…"
  }

  /// True when a modal, overlay, alert, multi-select mode, archived page,
  /// session-level sheet/browser, presented UIKit modal, or server switch
  /// covers Home and should block session keyboard shortcuts.
  static func isBlockedByOverlay(
    state: HomeFeature.State,
    isBlockedByAppOverlay: Bool = false,
    hasPresentedModal: Bool = false
  ) -> Bool {
    if isBlockedByAppOverlay || hasPresentedModal { return true }
    if state.isSettingsShown
      || state.whatsNew.isPresented
      || state.catchUp != nil
      || state.presentsOnboardingPlayground
      || state.pendingDeletion != nil
      || state.pendingRename != nil
      || state.inboxSidebarStatus.selection != nil
      || state.inboxSidebarStatus.archived.isShown
      || state.sidebarUI.isHomeShown
      || state.sidebarUI.isListOptionsShown
      || state.sidebarUI.hidePromptSessionID != nil
      || state.sidebarUI.sectionPrompt != nil
      || state.switchingTo != nil
      || state.feedback.form != nil
    {
      return true
    }
    if hasBlockingSessionOverlay(in: state) {
      return true
    }
    #if !APP_STORE
    if state.traces.report != nil || state.traces.teamSheet != nil {
      return true
    }
    #endif
    return false
  }

  /// Session-level sheets, pickers, in-app browser, and App Store AI consent
  /// on either the root session or any pushed subagent. Keeps an active
  /// floating voice call unblocked so sessions can still be switched mid-call.
  private static func hasBlockingSessionOverlay(in state: HomeFeature.State) -> Bool {
    let screens = [state.sessionDetail].compactMap(\.self) + Array(state.subagentStack)
    return screens.contains { screen in
      screen.activePicker != nil
        || screen.folderBrowser != nil
        || screen.shellOutput != nil
        || screen.browser.isOpen
        || screen.voice?.pendingAIConsent != nil
    }
  }

  /// True when a UIKit modal controller (such as `MediaViewerController`,
  /// Camera, Queued Messages, or a system sheet/alert) is presented over
  /// this window.
  static func hasPresentedModalController(in window: UIWindow?) -> Bool {
    window?.rootViewController?.presentedViewController != nil
  }

  /// Sessions in the sidebar's exact visible order:
  /// - Default sidebar: Pinned (pin order) followed by Recents (newest first),
  ///   matching `drawerSessions` (excluding archived, hidden, and subagent rows).
  /// - Inbox Sidebar (experimental): `inboxSidebarOrderedSessions()` order
  ///   (Needs Input → Unread → Newest), ignoring pins and without touching
  ///   cached transcripts or project resolution.
  /// Returns empty while switching servers (ghost state) or when searching.
  static func orderedSessions(
    in state: HomeFeature.State,
    useInboxSidebar: Bool
  ) -> [(id: String, title: String)] {
    guard state.switchingTo == nil, state.search.isEmpty else { return [] }
    let sessions: [OpenCodeSession]
    if useInboxSidebar {
      sessions = state.inboxSidebarOrderedSessions()
    } else {
      let projection = state.sidebarProjection(
        selectedSessionID: state.sessionDetail?.session?.id,
        serverCount: 1,
        hasLeadingShortcuts: false,
        now: .distantPast
      )
      sessions = projection.rows.filter { !$0.isHidden }.map(\.session)
    }
    var seen: Set<String> = []
    return sessions.compactMap { session in
      seen.insert(session.id).inserted ? (session.id, session.title) : nil
    }
  }

  /// Builds the per-window shortcut snapshot from Home's state.
  static func snapshot(
    state: HomeFeature.State,
    isSearching: Bool,
    useInboxSidebar: Bool,
    isBlockedByAppOverlay: Bool = false,
    hasPresentedModal: Bool = false
  ) -> Snapshot {
    let blocked = isBlockedByOverlay(
      state: state,
      isBlockedByAppOverlay: isBlockedByAppOverlay,
      hasPresentedModal: hasPresentedModal
    )
    // Short-circuit on `isSearching` before reading `state.search` so typing
    // in drawer search does not re-evaluate on every keystroke.
    let searchActive = isSearching || !state.search.isEmpty
    let canNavigate = !blocked && !searchActive
    let ordered = canNavigate ? orderedSessions(in: state, useInboxSidebar: useInboxSidebar) : []
    let entries = ordered.prefix(maxDirectSlots).enumerated().map { index, item in
      Entry(
        id: item.id,
        slot: index + 1,
        title: menuTitle(for: item.title)
      )
    }
    return Snapshot(
      orderedSessionIDs: ordered.map(\.id),
      directEntries: entries,
      rootSessionID: state.sessionDetail?.session?.id,
      topSessionID: state.topDetail?.session?.id,
      isBlockedByOverlay: blocked,
      isSearchActive: searchActive,
      canStartNewSession: !blocked && state.connectionStatus != .disconnected
    )
  }
}

/// Per-window keyboard shortcut state and actions published via `@FocusedSceneValue`.
/// Conforms to `Equatable` on window identity and `snapshot` so SwiftUI skips
/// `SessionNavigationCommands` / `UIMenuSystem` rebuilds whenever the snapshot
/// did not change.
struct SessionKeyboardShortcutsScene: Equatable {
  var windowID: ObjectIdentifier
  var snapshot: SessionKeyboardShortcuts.Snapshot
  var onSelectDirect: (Int) -> Void
  var onSelectRelative: (SessionKeyboardShortcuts.Direction) -> Void
  var onFocusSearch: () -> Void
  var onStartNewSession: () -> Void

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.windowID == rhs.windowID && lhs.snapshot == rhs.snapshot
  }

  func selectDirect(slot: Int) {
    onSelectDirect(slot)
  }

  func selectRelative(_ direction: SessionKeyboardShortcuts.Direction) {
    onSelectRelative(direction)
  }

  func focusSearch() {
    onFocusSearch()
  }

  func startNewSession() {
    onStartNewSession()
  }
}

extension FocusedValues {
  @Entry var sessionKeyboardShortcuts: SessionKeyboardShortcutsScene?
}

/// Publishes the enclosing window's `SessionKeyboardShortcutsScene` in its own
/// observation scope so `HomeView.body` and the drawer chrome are not invalidated
/// by session list or search updates.
struct SessionKeyboardShortcutsModifier: ViewModifier {
  /// Stable per-window bridge so published closures always read live state,
  /// the latest callbacks, and the window's presented modal controller even
  /// when `Equatable` skips a `SessionNavigationCommands` rebuild.
  @MainActor
  private final class LiveBridge {
    weak var window: UIWindow?
    var isBlockedByAppOverlay = false
    var onSelectSession: (String) -> Void = { _ in }
    var onFocusSearch: () -> Void = {}
    var onStartNewSession: () -> Void = {}

    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  }

  let store: StoreOf<HomeFeature>
  let search: DrawerSearchState
  let isBlockedByAppOverlay: Bool
  let onSelectSession: (String) -> Void
  let onFocusSearch: () -> Void
  let onStartNewSession: () -> Void
  @Shared(.experimental(.inboxSidebar)) private var inboxSidebarSwitch
  @State private var bridge = LiveBridge()

  func body(content: Content) -> some View {
    bridge.isBlockedByAppOverlay = isBlockedByAppOverlay
    bridge.onSelectSession = onSelectSession
    bridge.onFocusSearch = onFocusSearch
    bridge.onStartNewSession = onStartNewSession

    let snapshot = SessionKeyboardShortcuts.snapshot(
      state: store.state,
      isSearching: search.isSearching,
      useInboxSidebar: ExperimentalFeature.inboxSidebar.isActive(inboxSidebarSwitch),
      isBlockedByAppOverlay: isBlockedByAppOverlay,
      hasPresentedModal: SessionKeyboardShortcuts.hasPresentedModalController(in: bridge.window)
    )

    let store = self.store
    let search = self.search
    let inboxSidebarSwitch = self.$inboxSidebarSwitch
    let bridge = self.bridge
    let liveSnapshot: () -> SessionKeyboardShortcuts.Snapshot = {
      SessionKeyboardShortcuts.snapshot(
        state: store.state,
        isSearching: search.isSearching,
        useInboxSidebar: ExperimentalFeature.inboxSidebar.isActive(inboxSidebarSwitch.wrappedValue),
        isBlockedByAppOverlay: bridge.isBlockedByAppOverlay,
        hasPresentedModal: SessionKeyboardShortcuts.hasPresentedModalController(in: bridge.window)
      )
    }

    let scene = SessionKeyboardShortcutsScene(
      windowID: ObjectIdentifier(store),
      snapshot: snapshot,
      onSelectDirect: { slot in
        guard let targetID = liveSnapshot().directTarget(slot: slot) else { return }
        bridge.onSelectSession(targetID)
      },
      onSelectRelative: { direction in
        guard let targetID = liveSnapshot().relativeTarget(direction) else { return }
        bridge.onSelectSession(targetID)
      },
      onFocusSearch: {
        guard liveSnapshot().canFocusSearch else { return }
        bridge.onFocusSearch()
      },
      onStartNewSession: {
        guard liveSnapshot().canStartNewSession else { return }
        bridge.onStartNewSession()
      }
    )

    return content
      .background {
        ShortcutWindowProbe { window in
          bridge.window = window
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .focusedSceneValue(\.sessionKeyboardShortcuts, scene)
  }
}

/// Captures the enclosing `UIWindow` so shortcut execution can guard against
/// UIKit/view-local modal presentations (`MediaViewerController`, Camera,
/// Queued Messages) scoped to this window alone.
struct ShortcutWindowProbe: UIViewRepresentable {
  let onWindow: (UIWindow?) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.isUserInteractionEnabled = false
    view.isHidden = true
    view.onWindow = onWindow
    return view
  }

  func updateUIView(_ uiView: ProbeView, context: Context) {
    uiView.onWindow = onWindow
    if uiView.window != nil {
      onWindow(uiView.window)
    }
  }

  final class ProbeView: UIView {
    var onWindow: ((UIWindow?) -> Void)?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      onWindow?(window)
    }
  }
}

/// App-level `Sessions` command menu driven exclusively by the focused window's
/// `.focusedSceneValue` (read via `@FocusedValue`). Does not re-declare `⌃⌘S`
/// or `⌘[` which live on header controls.
struct SessionNavigationCommands: Commands {
  @FocusedValue(\.sessionKeyboardShortcuts) private var scene

  var body: some Commands {
    CommandMenu("Sessions") {
      Button("New Session") {
        scene?.startNewSession()
      }
      .keyboardShortcut("n", modifiers: [.command, .shift])
      .disabled(scene?.snapshot.canStartNewSession != true)

      Button("Search Sessions") {
        scene?.focusSearch()
      }
      .keyboardShortcut("f", modifiers: .command)
      .disabled(scene?.snapshot.canFocusSearch != true)

      Divider()

      Button("Previous Session") {
        scene?.selectRelative(.previous)
      }
      .keyboardShortcut(.upArrow, modifiers: [.command, .option])
      .disabled(scene?.snapshot.relativeTarget(.previous) == nil)

      Button("Next Session") {
        scene?.selectRelative(.next)
      }
      .keyboardShortcut(.downArrow, modifiers: [.command, .option])
      .disabled(scene?.snapshot.relativeTarget(.next) == nil)

      if let scene, !scene.snapshot.directEntries.isEmpty {
        Divider()
        ForEach(scene.snapshot.directEntries) { entry in
          Button(entry.title) {
            scene.selectDirect(slot: entry.slot)
          }
          .keyboardShortcut(entry.keyEquivalent, modifiers: .command)
          .disabled(!scene.snapshot.canSelectDirect(slot: entry.slot))
        }
      }
    }
  }
}