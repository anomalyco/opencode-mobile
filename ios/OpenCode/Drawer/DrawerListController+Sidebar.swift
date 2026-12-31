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
}