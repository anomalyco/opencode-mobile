import ComposableArchitecture
import Foundation
import SwiftUI
import UIKit

/// A session row's press-and-hold menu, defined once for both lists: the
/// drawer's (a `UIMenu` from `DrawerRowInteraction`) and the Inbox
/// Sidebar's (a SwiftUI `contextMenu`), so they can't drift apart.
nonisolated enum SessionRowMenuItem: Equatable, Sendable {
  /// Multiple Windows (iPad): the session in a window of its own.
  case openInNewWindow
  case pin(isPinned: Bool)
  case rename
  case read(isUnread: Bool)
  case moveToSection
  case moveUp
  case moveDown
  case hide
  case unhide
  /// Kept for the experimental Inbox Sidebar; the default drawer uses Hide.
  case archive
  case delete

  var title: String {
    switch self {
    case .openInNewWindow: "Open in new window"
    case let .pin(isPinned): isPinned ? "Unpin" : "Pin"
    case .rename: "Rename"
    case let .read(isUnread): isUnread ? "Mark as read" : "Mark as unread"
    case .moveToSection: "Move to section"
    case .moveUp: "Move up"
    case .moveDown: "Move down"
    case .hide: "Hide"
    case .unhide: "Unhide"
    case .archive: "Archive"
    case .delete: "Delete"
    }
  }

  var systemImage: String {
    switch self {
    case .openInNewWindow: "macwindow.badge.plus"
    case let .pin(isPinned): isPinned ? "pin.slash" : "pin"
    case .rename: "pencil"
    case let .read(isUnread): isUnread ? "envelope.open" : "envelope.badge"
    case .moveToSection: "folder"
    case .moveUp: "arrow.up"
    case .moveDown: "arrow.down"
    case .hide: "eye.slash"
    case .unhide: "eye"
    case .archive: "archivebox"
    case .delete: "trash"
    }
  }

  var isDestructive: Bool { self == .delete }

  /// What Home does for it. Open in New Window is the scene's; Hide and
  /// Move to section expand into submenus in `SessionRowMenu.uiMenu`.
  func action(for session: OpenCodeSession) -> HomeFeature.Action? {
    switch self {
    case .openInNewWindow, .moveToSection: nil
    case .pin: .togglePin(session.id)
    case .rename: .renameSessionTapped(session.id)
    case let .read(isUnread): isUnread ? .markRead(session.id) : .markUnread(session.id)
    case .moveUp: .sidebar(.moveManualSession(sessionID: session.id, delta: -1))
    case .moveDown: .sidebar(.moveManualSession(sessionID: session.id, delta: 1))
    case .hide: .sidebar(.hidePromptShown(sessionID: session.id))
    case .unhide: .unhideSession(session.id)
    case .archive: .inboxSidebar(.archiveTapped(sessionID: session.id, title: session.title))
    case .delete: .deleteSessionTapped(session.id)
    }
  }
}

extension HomeFeature.State {
  /// The menu's sections, in order. `isPinned` is nil where the list has no
  /// pins (the Inbox Sidebar), which leaves Pin out and keeps Archive.
  func sessionRowMenu(_ session: OpenCodeSession, isPinned: Bool?, opensWindows: Bool) -> [[SessionRowMenuItem]] {
    var items: [SessionRowMenuItem] = []
    if let isPinned { items.append(.pin(isPinned: isPinned)) }
    items += [
      .rename,
      .read(isUnread: isUnread(session)),
    ]
    if let isPinned {
      if !isPinned { items.append(.moveToSection) }
      if !isPinned, search.isEmpty, sidebarPreferences.sort == .manual {
        items += [.moveUp, .moveDown]
      }
      if isHidden(session.id) {
        items.append(.unhide)
      } else if sidebarPreferences.sort == .recent {
        items.append(.hide)
      }
    } else {
      if isHidden(session.id) { items.append(.unhide) }
      items.append(.archive)
    }
    items.append(.delete)
    return opensWindows ? [[.openInNewWindow], items] : [items]
  }
}

/// Builds the menu for one session and runs its items.
@MainActor
struct SessionRowMenu {
  let store: StoreOf<HomeFeature>
  let session: OpenCodeSession
  let isPinned: Bool?

  private var windows: WindowsClient {
    @Dependency(\.windows) var windows
    return windows
  }

  var sections: [[SessionRowMenuItem]] {
    store.state.sessionRowMenu(session, isPinned: isPinned, opensWindows: windows.isAvailable())
  }

  func perform(_ item: SessionRowMenuItem) {
    if item == .openInNewWindow {
      windows.open(SessionWindowTarget(serverID: store.server.persistenceID, sessionID: session.id))
    } else if let action = item.action(for: session) {
      store.send(action)
    }
  }

  /// The drawer's: every section but the last inline, the last flat.
  var uiMenu: UIMenu {
    let sections = sections
    let store = store
    let sessionID = session.id
    func element(_ item: SessionRowMenuItem) -> UIMenuElement {
      switch item {
      case .hide:
        return SidebarMenus.hideMenu { choice in
          store.send(.sidebar(.hideSession(sessionID: sessionID, choice: choice)))
        }
      case .moveToSection:
        return SidebarMenus.sectionMenu(
          sections: store.sidebarSections,
          currentSectionID: store.state.sidebarSectionID(for: sessionID),
          onAssign: { store.send(.sidebar(.assignSessionToSection(sessionID: sessionID, sectionID: $0))) },
          onNewSection: { store.send(.sidebar(.promptNewSection(initialSessionID: sessionID))) }
        )
      default:
        return UIAction(
          title: item.title,
          image: UIImage(systemName: item.systemImage),
          attributes: item.isDestructive ? .destructive : []
        ) { _ in perform(item) }
      }
    }
    let leading: [UIMenuElement] = sections.dropLast().map { UIMenu(options: .displayInline, children: $0.map(element)) }
    return UIMenu(children: leading + (sections.last ?? []).map(element))
  }
}

/// The Inbox Sidebar's: the same items as SwiftUI buttons, built only when
/// the menu is.
struct SessionRowMenuItems: View {
  let menu: SessionRowMenu

  var body: some View {
    let sections = menu.sections
    ForEach(sections.indices, id: \.self) { index in
      Section {
        ForEach(sections[index], id: \.title) { item in
          Button(item.title, systemImage: item.systemImage, role: item.isDestructive ? .destructive : nil) {
            menu.perform(item)
          }
        }
      }
    }
  }
}

/// An in-flight rename prompt for a session row (`SessionRowMenu`).
/// Keyed by `id` so the alert's `@State` draft stays outside the value that
/// dismissal clears (`RenameSessionAlertModifier`), matching
/// `RenameServerAlertModifier`.
nonisolated struct SessionRenamePrompt: Equatable, Sendable {
  let id: UUID
  var sessionID: String
  var originalTitle: String
}

private struct RenameSessionAlertModifier: ViewModifier {
  let prompt: SessionRenamePrompt?
  let onCancel: () -> Void
  let onRename: (String, String) -> Void
  @State private var edited: (id: UUID, text: String)?

  private func currentDraft(for current: SessionRenamePrompt) -> String {
    edited?.id == current.id ? (edited?.text ?? current.originalTitle) : current.originalTitle
  }

  func body(content: Content) -> some View {
    content
      .alert(
        "Rename Session",
        isPresented: Binding(
          get: { prompt != nil },
          set: { if !$0, prompt != nil { onCancel() } }
        ),
        presenting: prompt
      ) { current in
        TextField(
          "Title",
          text: Binding(
            get: { currentDraft(for: current) },
            set: { edited = (current.id, $0) }
          )
        )
        .submitLabel(.done)
        Button("Cancel", role: .cancel) {}
        Button("Rename") { onRename(current.sessionID, currentDraft(for: current)) }
      }
  }
}

extension View {
  func renameSessionAlert(
    _ prompt: SessionRenamePrompt?,
    onCancel: @escaping () -> Void,
    onRename: @escaping (String, String) -> Void
  ) -> some View {
    modifier(RenameSessionAlertModifier(prompt: prompt, onCancel: onCancel, onRename: onRename))
  }
}
