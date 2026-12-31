import ComposableArchitecture
import UIKit

extension DrawerListController {
  func headerActions(for header: DrawerListHeader, store: StoreOf<HomeFeature>) -> DrawerListHeaderActions {
    let id = header.id
    let role = header.role
    return DrawerListHeaderActions(
      toggleCollapse: { store.send(.sidebar(.toggleSectionCollapsed(id))) },
      openOptions: { store.send(.sidebar(.listOptionsShown(true))) },
      addSession: {
        if case let .project(projectID?) = role {
          store.send(.sidebar(.newSessionInProject(projectID: projectID)))
        }
      },
      contextMenu: { SidebarMenus.headerMenu(header: header, store: store) }
    )
  }

  func captureScrollAnchor(
    dataSource: UICollectionViewDiffableDataSource<DrawerListSection, DrawerListItem>
  ) -> (item: DrawerListItem, viewportY: CGFloat)? {
    let topInset = collectionView.contentInset.top
    guard collectionView.contentOffset.y > -topInset + 0.5 else { return nil }
    for path in collectionView.indexPathsForVisibleItems.sorted() {
      guard let item = dataSource.itemIdentifier(for: path),
            let attrs = collectionView.layoutAttributesForItem(at: path) else { continue }
      return (item, attrs.frame.minY - collectionView.contentOffset.y)
    }
    return nil
  }

  func applyScrollAnchor(
    _ anchor: (item: DrawerListItem, viewportY: CGFloat),
    dataSource: UICollectionViewDiffableDataSource<DrawerListSection, DrawerListItem>
  ) {
    guard !isUpdatingFocus, let path = dataSource.indexPath(for: anchor.item) else { return }
    collectionView.layoutIfNeeded()
    guard let attrs = collectionView.layoutAttributesForItem(at: path) else { return }
    let minOffset = -collectionView.contentInset.top
    let maxOffset = max(minOffset, collectionView.contentSize.height - collectionView.bounds.height + collectionView.contentInset.bottom)
    let target = min(max(attrs.frame.minY - anchor.viewportY, minOffset), maxOffset)
    if abs(target - collectionView.contentOffset.y) > 0.5 {
      collectionView.contentOffset.y = target
    }
  }

  // MARK: Deferred live recents reorders

  var isListScrolling: Bool {
    collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
  }

  func scheduleDeferredReorder(after delay: CFTimeInterval) {
    hasDeferredReorder = true
    guard reorderWork == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.reorderWork = nil
      self.flushDeferredReorder()
    }
    reorderWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, delay), execute: work)
  }

  func cancelDeferredReorder(requeueStore: Bool) {
    reorderWork?.cancel()
    reorderWork = nil
    let wasPending = hasDeferredReorder
    hasDeferredReorder = false
    if requeueStore, wasPending {
      markStoreDirtyForDeferredReorder()
    }
  }

  /// Re-arms while the list is still scrolling; once idle, marks the store
  /// dirty so the normal `flush()` rebuilds from current state behind its
  /// re-entrancy, menu, focus, and visibility guards.
  private func flushDeferredReorder() {
    guard isViewLoaded, hasDeferredReorder else { return }
    if isListScrolling {
      scheduleDeferredReorder(after: DrawerReorderGate.scrollPollInterval)
      return
    }
    hasDeferredReorder = false
    markStoreDirtyForDeferredReorder()
  }
}

/// Holds pure live reorders of the same unpinned sessions (such as rows moving
/// between Unread, Running and Recent under Status grouping) while the user
/// scrolls, and coalesces rapid bursts while idle so overlapping layout springs
/// do not stall the main thread.
nonisolated struct DrawerReorderGate: Sendable {
  enum Decision: Equatable, Sendable {
    case apply(animate: Bool)
    case deferUntilScrollEnds
    case deferFor(CFTimeInterval)
  }

  static let defaultCoalesceInterval: CFTimeInterval = 0.35
  static let scrollPollInterval: CFTimeInterval = 0.12
  let coalesceInterval: CFTimeInterval
  private(set) var lastAppliedAt: CFTimeInterval?

  init(coalesceInterval: CFTimeInterval = Self.defaultCoalesceInterval) {
    self.coalesceInterval = coalesceInterval
  }

  static func isLiveRecentsReorder(
    previous: DrawerListStructure,
    next: DrawerListStructure,
    hasApplied: Bool,
    isDrawerVisible: Bool,
    isRevealing: Bool,
    pinDragActive: Bool
  ) -> Bool {
    guard hasApplied, isDrawerVisible, !isRevealing, !pinDragActive,
          !previous.isHydrating, !next.isHydrating,
          previous.serverID == next.serverID,
          previous.search == next.search, next.search.isEmpty,
          previous.sort == next.sort, next.sort == .recent,
          previous.groupBy == next.groupBy,
          previous.footer == next.footer,
          previous.sections[.top] == next.sections[.top],
          previous.sections[.pinned] == next.sections[.pinned]
    else { return false }
    let oldRecents = previous.sections[.recents] ?? []
    let newRecents = next.sections[.recents] ?? []
    guard oldRecents != newRecents,
          !oldRecents.contains(where: \.isGhost),
          !newRecents.contains(where: \.isGhost),
          oldRecents.filter(isChromeItem) == newRecents.filter(isChromeItem)
    else { return false }
    let oldSessions = oldRecents.filter(\.isSession)
    let newSessions = newRecents.filter(\.isSession)
    return !oldSessions.isEmpty && oldSessions.count == newSessions.count && Set(oldSessions) == Set(newSessions)
  }

  private static func isChromeItem(_ item: DrawerListItem) -> Bool {
    switch item {
    case .session, .header, .groupHeader: false
    default: true
    }
  }

  mutating func decide(isLiveReorder: Bool, isScrolling: Bool, now: CFTimeInterval) -> Decision {
    guard isLiveReorder else { return .apply(animate: true) }
    if isScrolling { return .deferUntilScrollEnds }
    if let last = lastAppliedAt, now - last < coalesceInterval {
      return .deferFor(coalesceInterval - (now - last))
    }
    let isChurning = lastAppliedAt.map { now - $0 < coalesceInterval * 2 } ?? false
    lastAppliedAt = now
    return .apply(animate: !isChurning)
  }
}