import UIKit

extension DrawerListController {
  /// The title band draws its own edge (`DrawerHeaderBackdrop`); the
  /// transparent band under New Session and Settings tells the scroll view
  /// where its bottom soft edge runs.
  func configureEdgeEffects(collectionView: UICollectionView, edgeContainer: UIView) {
    guard #available(iOS 26, *) else { return }
    collectionView.topEdgeEffect.isHidden = true
    let edge = UIScrollEdgeElementContainerInteraction()
    edge.scrollView = collectionView
    edge.edge = .bottom
    edgeContainer.addInteraction(edge)
  }

  func applyEdgeStyle(collectionView: UICollectionView, customBottom: Bool, hardBottomEdge: Bool) {
    guard #available(iOS 26, *) else { return }
    let bottom = collectionView.bottomEdgeEffect
    bottom.isHidden = customBottom
    bottom.style = hardBottomEdge ? .hard : .soft
  }
}
