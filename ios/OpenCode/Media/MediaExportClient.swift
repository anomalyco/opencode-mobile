import Dependencies
import ImageIO
import LinkPresentation
import Photos
import SwiftUI
import UIKit

/// How saving a video to Photos went.
nonisolated enum SaveVideoOutcome: Equatable, Sendable {
  case saved
  /// Photos can't take this format: open the share sheet instead, which has
  /// Save to Files.
  case incompatibleFormat
}

/// Everything media does outside the app: Photos, the share sheet, the
/// pasteboard, and Settings when Photos is turned off. For reducers and the
/// inline video's controller, never a view.
///
/// The Photos calls throw only `MediaSaveError` (or `CancellationError`), and
/// give Photos the original file or bytes, so size, metadata and format survive.
nonisolated struct MediaExportClient: Sendable {
  /// An image's original bytes, under its own name.
  var savePhotoData: @Sendable (_ data: Data, _ filename: String?) async throws -> Void = { _, _ in }
  /// An image file. The file stays where it is.
  var savePhotoFile: @Sendable (_ url: URL) async throws -> Void = { _ in }
  /// An image that only exists decoded, such as a diagram.
  var savePhotoImage: @Sendable (_ image: UIImage) async throws -> Void = { _ in }
  /// A video file. The file stays where it is.
  var saveVideo: @Sendable (_ url: URL) async throws -> SaveVideoOutcome = { _ in .saved }
  var shareFile: @MainActor @Sendable (_ url: URL) -> Void = { _ in }
  /// `name` titles the sheet.
  var shareImage: @MainActor @Sendable (_ image: UIImage, _ name: String) -> Void = { _, _ in }
  var copyImage: @MainActor @Sendable (_ image: UIImage) -> Void = { _ in }
  var copyText: @MainActor @Sendable (_ text: String) -> Void = { _ in }
  /// OpenCode's page in Settings, after `MediaSaveError.permissionDenied`.
  var openSettings: @MainActor @Sendable () -> Void = {}
}

nonisolated extension MediaExportClient: DependencyKey {
  static let liveValue = Self(
    savePhotoData: { data, filename in
      let type = await PhotosExport.imageType(of: data)
      try await PhotosExport.add {
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = filename
        options.uniformTypeIdentifier = type
        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
      }
    },
    savePhotoFile: { url in
      let type = await PhotosExport.imageType(of: url)
      try await PhotosExport.add {
        let options = PHAssetResourceCreationOptions()
        options.shouldMoveFile = false
        options.uniformTypeIdentifier = type
        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
      }
    },
    savePhotoImage: { image in
      try await PhotosExport.add { PHAssetChangeRequest.creationRequestForAsset(from: image) }
    },
    saveVideo: { url in
      guard try await PhotosExport.acceptsVideo(at: url) else { return .incompatibleFormat }
      try await PhotosExport.add {
        let options = PHAssetResourceCreationOptions()
        options.shouldMoveFile = false
        PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
      }
      return .saved
    },
    shareFile: { MediaShareSheet.present($0) },
    shareImage: { image, name in MediaShareSheet.present(SharedImageItem(image: image, name: name)) },
    copyImage: { image in
      @Dependency(\.pasteboard) var pasteboard
      pasteboard.setImage(image)
    },
    copyText: { text in
      @Dependency(\.pasteboard) var pasteboard
      let setString = pasteboard.setString
      Task { await setString(text) }
    },
    openSettings: {
      guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
      Task { await ActiveScene.open(url) }
    }
  )

  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var mediaExport: MediaExportClient {
    get { self[MediaExportClient.self] }
    set { self[MediaExportClient.self] = newValue }
  }
}

// MARK: - Photos

private nonisolated enum PhotosExport {
  /// Asks to add to Photos if it hasn't been asked before, then runs `change`.
  static func add(_ change: @escaping @Sendable () -> Void) async throws {
    #if DEBUG
    // Lab runs stand in for Photos: `-lab-photo-save allow` or `deny`.
    let arguments = ProcessInfo.processInfo.arguments
    if let flag = arguments.firstIndex(of: "-lab-photo-save"), flag + 1 < arguments.count {
      if arguments[flag + 1] == "deny" { throw MediaSaveError.permissionDenied }
      return
    }
    #endif
    switch await PHPhotoLibrary.requestAuthorization(for: .addOnly) {
    case .authorized, .limited: break
    default: throw MediaSaveError.permissionDenied
    }
    try Task.checkCancellation()
    do {
      try await PHPhotoLibrary.shared().performChanges(change)
    } catch {
      let code = (error as? PHPhotosError)?.code
      AppLog.app.error("Save to Photos failed: code=\((error as NSError).code)")
      throw code == .accessUserDenied || code == .accessRestricted ? MediaSaveError.permissionDenied : .failed
    }
  }

  /// What the bytes are, whatever the name says: agents save a PNG as `.jpg`,
  /// and a cached file may have no extension at all.
  @concurrent
  static func imageType(of data: Data) async -> String? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String?
  }

  @concurrent
  static func imageType(of url: URL) async -> String? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(CGImageSourceGetType) as String?
  }

  /// Reads the file, so never on the main thread. A missing file is a
  /// failure, not a format to share instead.
  @concurrent
  static func acceptsVideo(at url: URL) async throws -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else {
      AppLog.app.error("Save to Photos failed: file missing")
      throw MediaSaveError.failed
    }
    return UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(url.path)
  }
}

// MARK: - Share sheet

/// Presents the share sheet over whatever is frontmost in the window in use.
@MainActor
private enum MediaShareSheet {
  /// Waits out a context menu's dismissal, as `LinkShareSheet` does: a sheet
  /// presented while the menu is leaving never appears.
  static func present(_ item: Any, attempt: Int = 0) {
    guard let window = ActiveScene.window(UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .filter({ $0.activationState == .foregroundActive })
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)),
      let presenter = ActiveScene.presenter(in: window)
    else { return }
    if presenter.isBeingDismissed || presenter.isBeingPresented || presenter.transitionCoordinator != nil {
      guard attempt < 10 else {
        AppLog.app.error("Share sheet skipped: a transition never finished")
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { present(item, attempt: attempt + 1) }
      return
    }
    guard !(presenter is UIActivityViewController) else { return }
    let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
    if let popover = sheet.popoverPresentationController, let view = presenter.view {
      popover.sourceView = view
      if presenter is MediaViewerController {
        // Its actions sit in the bottom trailing corner.
        popover.sourceRect = CGRect(x: view.bounds.maxX - 48, y: view.bounds.maxY - 48, width: 1, height: 1)
      } else {
        // From a card anywhere in the transcript: centred, pointing at nothing.
        popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        popover.permittedArrowDirections = []
      }
    }
    presenter.present(sheet, animated: true)
  }
}

/// An image with its name and picture in the share sheet's header, instead
/// of “1 Image”.
private final class SharedImageItem: NSObject, UIActivityItemSource {
  private let image: UIImage
  private let name: String
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init(image: UIImage, name: String) {
    self.image = image
    self.name = name
  }

  func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { image }

  func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { image }

  func activityViewController(_ controller: UIActivityViewController, subjectForActivityType type: UIActivity.ActivityType?) -> String { name }

  func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
    let metadata = LPLinkMetadata()
    metadata.title = name
    metadata.imageProvider = NSItemProvider(object: image)
    return metadata
  }
}

/// Lightweight callbacks injected into hosted transcript cells so inline image
/// and video context menus never own `@Dependency` or perform side effects directly.
nonisolated struct InlineMediaActions: Sendable {
  var copyImage: @MainActor @Sendable (UIImage) -> Void = { _ in }
  var copyText: @MainActor @Sendable (String) -> Void = { _ in }
  var saveImage: @MainActor @Sendable (_ image: UIImage, _ file: AgentFileReference?, _ source: String?) -> Void = { _, _, _ in }
  var shareImage: @MainActor @Sendable (_ image: UIImage, _ name: String, _ file: AgentFileReference?) -> Void = { _, _, _ in }
}

extension EnvironmentValues {
  @Entry var inlineMediaActions: InlineMediaActions = InlineMediaActions()
}
