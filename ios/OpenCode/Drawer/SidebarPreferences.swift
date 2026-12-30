import Foundation
import Sharing

/// Sidebar sort order, matching OpenCode Desktop's `navigation.sidebarSort`.
nonisolated enum SidebarSort: String, Codable, CaseIterable, Equatable, Sendable {
  case recent
  case manual

  var title: String {
    switch self {
    case .recent: "Recent"
    case .manual: "Manual"
    }
  }
}

/// Sidebar grouping, matching OpenCode Desktop's `GroupBy` and `ManualGroupBy`.
nonisolated enum SidebarGroupBy: String, Codable, CaseIterable, Equatable, Sendable {
  case none
  case status
  case project

  var title: String {
    switch self {
    case .none: "Don’t group"
    case .status: "Status"
    case .project: "Project"
    }
  }

  static func choices(for sort: SidebarSort) -> [SidebarGroupBy] {
    switch sort {
    case .recent: [.none, .status, .project]
    case .manual: [.none, .project]
    }
  }
}

/// Duration or trigger for hiding a session locally, matching Desktop's Hide menu.
nonisolated enum SidebarHideChoice: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  case oneHour = "1h"
  case fourHours = "4h"
  case oneDay = "1d"
  case oneWeek = "1w"
  case untilReply = "reply"
  case forever = "forever"

  var id: String { rawValue }

  static let timed: [SidebarHideChoice] = [.oneHour, .fourHours, .oneDay, .oneWeek]
  static let untimed: [SidebarHideChoice] = [.untilReply, .forever]

  var duration: TimeInterval? {
    switch self {
    case .oneHour: 3_600
    case .fourHours: 14_400
    case .oneDay: 86_400
    case .oneWeek: 604_800
    case .untilReply, .forever: nil
    }
  }

  var title: String {
    switch self {
    case .oneHour: "For 1 hour"
    case .fourHours: "For 4 hours"
    case .oneDay: "For 1 day"
    case .oneWeek: "For 1 week"
    case .untilReply: "Until reply"
    case .forever: "Forever"
    }
  }

  var verbTitle: String {
    switch self {
    case .oneHour: "Hide for 1 hour"
    case .fourHours: "Hide for 4 hours"
    case .oneDay: "Hide for 1 day"
    case .oneWeek: "Hide for 1 week"
    case .untilReply: "Hide until reply"
    case .forever: "Hide forever"
    }
  }

  var systemImage: String {
    switch self {
    case .oneHour, .fourHours, .oneDay, .oneWeek: "clock"
    case .untilReply: "arrowshape.turn.up.left"
    case .forever: "eye.slash"
    }
  }
}

/// Behavior of the optional inline Hide quick action on a Recent-mode row.
nonisolated enum SidebarHideAction: Codable, Equatable, Hashable, Sendable {
  case off
  case choice(SidebarHideChoice)
  case ask

  var isEnabled: Bool { self != .off }

  var title: String {
    switch self {
    case .off: "Off"
    case let .choice(choice): choice.title
    case .ask: "Ask each time"
    }
  }
}

/// Optional inline quick actions shown on each drawer row, matching Desktop's
/// `Actions` section in List options.
nonisolated struct SidebarRowActions: Codable, Equatable, Sendable {
  var pin = false
  var markRead = false
  var hide: SidebarHideAction = .off

  var isEmpty: Bool { !pin && !markRead && !hide.isEnabled }
}

/// Client-owned sidebar display preferences. Never sent to the server.
nonisolated struct SidebarPreferences: Codable, Equatable, Sendable {
  var sort: SidebarSort = .recent
  var groupBy: SidebarGroupBy = .status
  var manualGroupBy: SidebarGroupBy = .none
  var showTime = false
  var showProject = false
  var showServer = false
  var showCount = true
  var actions = SidebarRowActions()

  var effectiveGroupBy: SidebarGroupBy {
    switch sort {
    case .recent: groupBy
    case .manual: manualGroupBy == .project ? .project : .none
    }
  }
}

/// A client-owned custom section shared across Recent and Manual sorts,
/// matching Desktop's `sidebar.sections`.
nonisolated struct SidebarSection: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var name: String
  /// Session keys formatted as `"\(server.persistenceID)|\(sessionID)"`.
  var sessionKeys: [String]
}

/// Why a session is locally hidden and when it should return.
nonisolated enum SidebarHiddenEntry: Codable, Equatable, Sendable {
  case until(Date)
  case untilReply(hiddenAtMilliseconds: Int64)
  case forever

  var isUntilReply: Bool {
    if case .untilReply = self { return true }
    return false
  }
}

/// Stable identifiers for collapsible sidebar sections.
nonisolated enum SidebarSectionID {
  static let pinned = "pinned"
  static let main = "main"
  static let projects = "projects"
  static let hidden = "hidden"
  static let statusNeedsYou = "status:needs-you"
  static let statusRunning = "status:running"
  static let statusIdle = "status:idle"
  static let noProject = "project:none"

  static func project(_ id: String) -> String { "project:\(id)" }
  static func user(_ id: String) -> String { "section:\(id)" }

  /// `Hidden` starts collapsed, so membership in `collapsedIDs` is inverted
  /// (matching Desktop's `view_model/sections.rs`).
  static func isCollapsed(_ id: String, in collapsedIDs: Set<String>) -> Bool {
    collapsedIDs.contains(id) != (id == hidden)
  }
}

/// Compact relative age strings matching Desktop's `rune.navigation.age.*`.
nonisolated enum SidebarAge {
  static func text(for date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "now" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h" }
    let days = hours / 24
    if days < 7 { return "\(days)d" }
    if days < 30 { return "\(days / 7)w" }
    if days < 365 { return "\(max(1, days / 30))mo" }
    return "\(days / 365)y"
  }
}

/// Transient UI state owned by `HomeFeature` for sidebar overlays and prompts.
nonisolated struct SidebarUIState: Equatable, Sendable {
  var isHomeShown = false
  var isListOptionsShown = false
  var hidePromptSessionID: String?
  var sectionPrompt: SidebarSectionPrompt?
  /// Root sessions whose pending request is a question/form rather than a
  /// permission approval, used to order questions ahead of approvals in Unread.
  var questionSessionIDs: Set<String> = []
}

nonisolated struct SidebarSectionPrompt: Equatable, Identifiable, Sendable {
  enum Kind: Equatable, Sendable {
    case create(initialSessionID: String?)
    case rename(sectionID: String, originalName: String)
  }

  let id: UUID
  var kind: Kind

  var initialText: String {
    switch kind {
    case .create: ""
    case let .rename(_, name): name
    }
  }
}

/// Copy-on-write 8-byte storage box for sidebar state on `HomeFeature.State`,
/// keeping `HomeFeature.State`'s inline stride small for the 1 MB device
/// main-thread stack budget (`MainThreadStackBudgetTests`).
nonisolated struct SidebarStateBox: Equatable, Sendable {
  final class Storage: @unchecked Sendable, Equatable {
    var ui: SidebarUIState
    var preferences: Shared<SidebarPreferences>
    var sections: Shared<[SidebarSection]>
    var hiddenEntries: Shared<[String: SidebarHiddenEntry]>
    var manualOrder: Shared<[String: [String]]>
    var collapsedIDs: Shared<[String: Set<String>]>
    var needsAttentionOnly: Shared<Bool>

    init(
      ui: SidebarUIState = SidebarUIState(),
      preferences: Shared<SidebarPreferences> = Shared(.sidebarPreferences),
      sections: Shared<[SidebarSection]> = Shared(.sidebarSections),
      hiddenEntries: Shared<[String: SidebarHiddenEntry]> = Shared(.sidebarHiddenEntries),
      manualOrder: Shared<[String: [String]]> = Shared(.sidebarManualOrder),
      collapsedIDs: Shared<[String: Set<String>]> = Shared(.sidebarCollapsedIDs),
      needsAttentionOnly: Shared<Bool> = Shared(.experimental(.sidebarNeedsAttentionOnly))
    ) {
      self.ui = ui
      self.preferences = preferences
      self.sections = sections
      self.hiddenEntries = hiddenEntries
      self.manualOrder = manualOrder
      self.collapsedIDs = collapsedIDs
      self.needsAttentionOnly = needsAttentionOnly
    }

    func copy() -> Storage {
      Storage(
        ui: ui,
        preferences: preferences,
        sections: sections,
        hiddenEntries: hiddenEntries,
        manualOrder: manualOrder,
        collapsedIDs: collapsedIDs,
        needsAttentionOnly: needsAttentionOnly
      )
    }

    static func == (lhs: Storage, rhs: Storage) -> Bool {
      lhs.ui == rhs.ui
        && lhs.preferences == rhs.preferences
        && lhs.sections == rhs.sections
        && lhs.hiddenEntries == rhs.hiddenEntries
        && lhs.manualOrder == rhs.manualOrder
        && lhs.collapsedIDs == rhs.collapsedIDs
        && lhs.needsAttentionOnly == rhs.needsAttentionOnly
    }
  }

  private var storage = Storage()

  var ui: SidebarUIState {
    get { storage.ui }
    set {
      guard storage.ui != newValue else { return }
      if !isKnownUniquelyReferenced(&storage) { storage = storage.copy() }
      storage.ui = newValue
    }
  }

  var preferences: Shared<SidebarPreferences> { storage.preferences }
  var sections: Shared<[SidebarSection]> { storage.sections }
  var hiddenEntries: Shared<[String: SidebarHiddenEntry]> { storage.hiddenEntries }
  var manualOrder: Shared<[String: [String]]> { storage.manualOrder }
  var collapsedIDs: Shared<[String: Set<String>]> { storage.collapsedIDs }
  var needsAttentionOnly: Shared<Bool> { storage.needsAttentionOnly }
}

nonisolated extension SharedKey where Self == BackgroundFileStorageKey<SidebarPreferences>.Default {
  static var sidebarPreferences: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "sidebar-preferences.json")), default: SidebarPreferences()]
  }
}

nonisolated extension SharedKey where Self == BackgroundFileStorageKey<[SidebarSection]>.Default {
  static var sidebarSections: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "sidebar-sections.json")), default: []]
  }
}

nonisolated extension SharedKey where Self == BackgroundFileStorageKey<[String: SidebarHiddenEntry]>.Default {
  static var sidebarHiddenEntries: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "sidebar-hidden-entries.json")), default: [:]]
  }
}

nonisolated extension SharedKey where Self == BackgroundFileStorageKey<[String: [String]]>.Default {
  static var sidebarManualOrder: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "sidebar-manual-order.json")), default: [:]]
  }
}

nonisolated extension SharedKey where Self == BackgroundFileStorageKey<[String: Set<String>]>.Default {
  static var sidebarCollapsedIDs: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "sidebar-collapsed.json")), default: [:]]
  }
}