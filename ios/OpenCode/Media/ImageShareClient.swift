import Dependencies
import UIKit

nonisolated struct ImageShareClient: Sendable {
  var share: @MainActor @Sendable (UIImage, String) -> Void = { _, _ in }
}

nonisolated extension ImageShareClient: DependencyKey {
  static let liveValue = Self(
    share: { image, _ in
      guard let window = ActiveScene.window(UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .filter({ $0.activationState == .foregroundActive })
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)),
        var presenter = window.rootViewController
      else { return }
      while let presented = presenter.presentedViewController {
        presenter = presented
      }
      guard !(presenter is UIActivityViewController) else { return }
      let activity = UIActivityViewController(activityItems: [image], applicationActivities: nil)
      activity.popoverPresentationController?.sourceView = presenter.view
      activity.popoverPresentationController?.sourceRect = CGRect(
        x: presenter.view.bounds.maxX - 48,
        y: presenter.view.bounds.maxY - 48,
        width: 1,
        height: 1
      )
      presenter.present(activity, animated: true)
    }
  )

  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var imageShare: ImageShareClient {
    get { self[ImageShareClient.self] }
    set { self[ImageShareClient.self] = newValue }
  }
}
