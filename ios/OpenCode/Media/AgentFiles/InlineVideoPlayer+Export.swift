import SwiftUI
import UIKit

/// Saving and sharing an inline video. Both take a copy of their own, so a
/// clip that's playing never stops for it.
extension InlineVideoPlayerController {
  /// How long the Save button shows its checkmark.
  static let savedDuration: Duration = .milliseconds(1_600)

  func savePhase(for key: String) -> MediaSavePhase { savePhases[key] ?? .idle }

  func saveToPhotos(file: AgentFileReference, server: OpenCodeServer, directory: String?, resolved: ResolvedMedia? = nil) {
    export(file, server: server, directory: directory, resolved: resolved, failure: "Couldn’t save video") { controller, url, key in
      controller.setSavePhase(.saving, for: key)
      switch try await controller.mediaExport.saveVideo(url) {
      case .saved:
        controller.setSavePhase(.saved, for: key)
        controller.haptics.play(.success)
        AccessibilityNotification.Announcement("Saved to Photos").post()
        try await controller.clock.sleep(for: Self.savedDuration)
        controller.setSavePhase(.idle, for: key)
      case .incompatibleFormat:
        // Photos can't take it, and the share sheet has Save to Files.
        controller.setSavePhase(.idle, for: key)
        controller.mediaExport.shareFile(url)
      }
    }
  }

  func share(file: AgentFileReference, server: OpenCodeServer, directory: String?, resolved: ResolvedMedia? = nil) {
    export(file, server: server, directory: directory, resolved: resolved, failure: "Couldn’t share file") { controller, url, key in
      controller.setSavePhase(.idle, for: key)
      controller.mediaExport.shareFile(url)
    }
  }

  func copyPath(_ path: String) {
    mediaExport.copyText(path)
    haptics.play(.tap)
  }

  func copyImage(_ image: UIImage) {
    mediaExport.copyImage(image)
    haptics.play(.tap)
  }

  /// Saves an inline image's original file or bytes when reachable, falling
  /// back to the shown `UIImage` (for inline tool images or formats Photos
  /// refuses as raw bytes).
  func saveImage(
    _ image: UIImage, file: AgentFileReference?, source: String?, server: OpenCodeServer, directory: String?
  ) {
    let fallbacks = file?.isRelativeForFallback == true ? fallbackPathsProvider?() ?? [] : []
    Task { @MainActor [weak self, mediaExport, haptics] in
      do {
        var saved = false
        do {
          if let file {
            let viewerFile = ViewerFile(reference: file, directory: directory, fallbackPaths: fallbacks)
            if let url = try? await viewerFile.download(server: server, maxBytes: Int64(MarkdownImageLoader.maxBytes), progress: { _, _ in }) {
              try await mediaExport.savePhotoFile(url)
              saved = true
            }
          } else if let hash = OpenCodeMediaReference.hash(from: source),
                    let data = await MediaOriginals.bytes(Data(), mediaHash: hash, server: server) {
            try await mediaExport.savePhotoData(data, nil)
            saved = true
          } else if let source, let url = URL(string: source), RemoteImagePolicy.allows(url),
                    case let .file(data, _) = try? await AgentImageDownload.load(
                      URLRequest(url: url), validators: nil, maxBytes: MarkdownImageLoader.maxBytes,
                      requiresImageContentType: true, isExternal: true, onSize: { _ in }
                    ) {
            let name = url.lastPathComponent.isEmpty ? nil : url.lastPathComponent
            try await mediaExport.savePhotoData(data, name)
            saved = true
          }
        } catch MediaSaveError.failed {
          AppLog.app.notice("Inline Save to Photos: retrying with decoded pixels")
        }
        if !saved {
          try Task.checkCancellation()
          let hash = file == nil ? OpenCodeMediaReference.hash(from: source) : nil
          guard let picture = await MediaReferenceResolver.exported(mediaHash: hash, shown: image, server: server) else {
            throw MediaSaveError.failed
          }
          try await mediaExport.savePhotoImage(picture)
        }
        haptics.play(.success)
        AccessibilityNotification.Announcement("Saved to Photos").post()
      } catch is CancellationError {
        return
      } catch {
        haptics.play(.error)
        self?.pendingSaveError = MediaSaveAlert(
          title: "Couldn’t save image",
          isPermissionDenied: error as? MediaSaveError == .permissionDenied
        )
      }
    }
  }

  /// Shares an inline image's original file when it belongs to a server file,
  /// otherwise the decoded image on screen.
  func shareImage(
    _ image: UIImage, name: String, file: AgentFileReference?, server: OpenCodeServer, directory: String?
  ) {
    guard let file else {
      mediaExport.shareImage(image, name)
      return
    }
    let fallbacks = file.isRelativeForFallback ? fallbackPathsProvider?() ?? [] : []
    let viewerFile = ViewerFile(reference: file, directory: directory, fallbackPaths: fallbacks)
    if let copy = viewerFile.downloadedCopy(server: server) {
      mediaExport.shareFile(copy)
      return
    }
    Task { @MainActor [mediaExport] in
      if let url = try? await viewerFile.download(server: server, maxBytes: Int64(MarkdownImageLoader.maxBytes), progress: { _, _ in }) {
        mediaExport.shareFile(url)
      } else {
        mediaExport.shareImage(image, name)
      }
    }
  }

  func makeInlineMediaActions(
    server: @escaping @MainActor @Sendable () -> OpenCodeServer?,
    directory: @escaping @MainActor @Sendable () -> String?
  ) -> InlineMediaActions {
    InlineMediaActions(
      copyImage: { [weak self] image in self?.copyImage(image) },
      copyText: { [weak self] text in self?.copyPath(text) },
      saveImage: { [weak self] image, file, source in
        guard let self, let server = server() else { return }
        self.saveImage(image, file: file, source: source, server: server, directory: directory())
      },
      shareImage: { [weak self] image, name, file in
        guard let self, let server = server() else { return }
        self.shareImage(image, name: name, file: file, server: server, directory: directory())
      }
    )
  }

  func dismissSaveError() {
    if pendingSaveError != nil { pendingSaveError = nil }
  }

  func openSettings() {
    dismissSaveError()
    mediaExport.openSettings()
  }

  /// Fetches the whole file, then hands it to `finish`. One at a time for each
  /// file: another tap while it's busy has nothing to start.
  private func export(
    _ file: AgentFileReference, server: OpenCodeServer, directory: String?, resolved: ResolvedMedia?, failure title: String,
    finish: @escaping @MainActor (InlineVideoPlayerController, URL, String) async throws -> Void
  ) {
    let key = Self.key(for: file, server: server, directory: directory)
    guard !savePhase(for: key).isBusy else { return }
    setSavePhase(.downloading(nil), for: key)
    let reference = resolved?.reference ?? file
    let fallbacks = reference.isRelativeForFallback ? fallbackPathsProvider?() ?? [] : []
    let request = InlineVideoBackend.Request(
      file: ViewerFile(reference: reference, directory: directory, fallbackPaths: fallbacks), server: server, isSizeConfirmed: true
    )
    // Playing from its own copy: that's the one to send.
    let copy = isActive(key) ? localURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } : nil
    exportJobs[key] = InlineVideoJob(Task { [weak self, backend] in
      do {
        let url: URL
        if let copy {
          url = copy
        } else {
          url = try await backend.fetch(request) { [weak self] received, expected in
            Task { @MainActor [weak self] in self?.exported(received, of: expected, for: key) }
          }
        }
        try Task.checkCancellation()
        guard let self else { return }
        try await finish(self, url, key)
      } catch {
        // Replaced by another save of the same file, which has the phase now.
        guard let self, !Task.isCancelled else { return }
        setSavePhase(.idle, for: key)
        guard !(error is CancellationError) else { return }
        if !(error is MediaSaveError) {
          AppLog.app.error("Inline video export failed: \(OpenCodeClient.logDescription(error))")
        }
        haptics.play(.error)
        pendingSaveError = MediaSaveAlert(title: title, isPermissionDenied: error as? MediaSaveError == .permissionDenied)
      }
    })
  }

  private func exported(_ received: Int64, of expected: Int64?, for key: String) {
    guard case let .downloading(before) = savePhase(for: key), let expected, expected > 0 else { return }
    let progress = min(1, Double(received) / Double(expected))
    guard progress > before ?? 0 else { return }
    setSavePhase(.downloading(progress), for: key)
  }

  fileprivate func setSavePhase(_ phase: MediaSavePhase, for key: String) {
    guard savePhase(for: key) != phase else { return }
    let wasBusy = savePhase(for: key).isBusy
    savePhases[key] = phase == .idle ? nil : phase
    if phase == .idle { exportJobs[key] = nil }
    // The controls stay while it's busy, and leave a moment after.
    if wasBusy != phase.isBusy, isActive(key) { noteActivity() }
  }
}
