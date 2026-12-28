import UIKit

extension UIUpdateLink {
  /// Runs `body` once, as soon as the frame being made now is on its way to the screen: what it does is in the next one.
  /// A display link would run it before this frame's commit when the frame has not begun yet. Disabling the link cancels
  /// it, until that commit.
  static func afterCommit(in view: UIView, _ body: @escaping () -> Void) -> UIUpdateLink {
    let link = UIUpdateLink(view: view)
    link.addAction(to: .afterCATransactionCommit) { link, _ in
      link.isEnabled = false
      // After everyone else who waits on this commit.
      DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
    link.requiresContinuousUpdates = true
    link.isEnabled = true
    return link
  }
}
