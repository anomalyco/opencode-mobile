import ComposableArchitecture
import SwiftUI

/// Owns a session screen's Picture in Picture session, inline-to-fullscreen
/// video handoff, and inline media save-error alert without adding
/// `@Dependency` properties or extra body invalidations to `SessionView`.
@MainActor final class SessionMediaHost {
  let inlineVideoPlayer: InlineVideoPlayerController
  private let mediaAvailability: MediaAvailability
  private let markdownImageLoader: MarkdownImageLoader
  let pictureInPicture = MediaPiPSession()
  private var borrowedHandoff: InlineVideoPlayerController.Handoff?
  private var borrowedPageID: String?
  /// Held while the borrowed player is floating in PiP after the viewer closed.
  private var restoreHandler: ((TranscriptImagePreview) -> Void)?

  nonisolated deinit {}

  init() {
    @Dependency(\.inlineVideoPlayer) var client
    @Dependency(\.mediaAvailability) var availability
    @Dependency(\.markdownImageLoader) var markdownLoader
    self.inlineVideoPlayer = client.controller()
    self.mediaAvailability = availability
    self.markdownImageLoader = markdownLoader
    pictureInPicture.onRestore = { [weak self] preview in
      self?.restoreHandler?(preview)
    }
    pictureInPicture.onEnd = { [weak self] page in
      guard let self, page.isBorrowedPlayback else { return }
      self.returnBorrowed(pageID: page.id, stillSelected: false)
    }
  }

  func setRestoreHandler(_ handler: @escaping (TranscriptImagePreview) -> Void) {
    restoreHandler = handler
  }

  /// Lends the active inline video player for `file` into `preview`'s opening
  /// page when it matches, avoiding a second probe or rebuffer.
  func attachBorrowedPlayback(
    for file: AgentFileReference?,
    server: OpenCodeServer,
    directory: String?,
    into preview: inout TranscriptImagePreview
  ) {
    guard let file, file.kind == .video else {
      inlineVideoPlayer.pause()
      return
    }
    guard let index = preview.pages.firstIndex(where: { $0.id == preview.id }) else {
      inlineVideoPlayer.pause()
      return
    }
    if preview.pages[index].image == nil,
       let cachedPoster = VideoPosterLoader.cached(file, server: server, directory: directory)?.image {
      preview.pages[index].image = cachedPoster
    }
    guard let handoff = inlineVideoPlayer.lendPlayback(for: file, server: server, directory: directory) else { return }
    preview.pages[index].phase = .ready(.player(handoff.playback), localURL: handoff.localURL)
    if let poster = handoff.poster {
      preview.pages[index].image = poster
    }
    preview.pages[index].isBorrowedPlayback = true
    borrowedHandoff = handoff
    borrowedPageID = preview.pages[index].id
  }

  func returnBorrowed(pageID: String, stillSelected: Bool) {
    guard let handoff = borrowedHandoff, borrowedPageID == pageID else { return }
    borrowedHandoff = nil
    borrowedPageID = nil
    inlineVideoPlayer.returnPlayback(handoff, stillSelected: stillSelected)
  }

  /// Re-checks missing/unready media after a run finishes, including fast
  /// start/end bursts that SwiftUI coalesces before updating the transcript.
  func recheckMissing(server: OpenCodeServer, directory: String?) {
    let serverID = server.persistenceID
    mediaAvailability.bumpGeneration(serverID: serverID, directory: directory)
    AgentImagePreviews.shared.recheckMissing(serverID: serverID, directory: directory)
    markdownImageLoader.recheckMissing(serverID: serverID)
  }

  func stop() {
    restoreHandler = nil
    pictureInPicture.stop()
    if let handoff = borrowedHandoff {
      borrowedHandoff = nil
      borrowedPageID = nil
      inlineVideoPlayer.returnPlayback(handoff, stillSelected: false)
    }
  }
}

/// Isolated child modifier so observing `pendingSaveError` never invalidates `SessionView.body`.
struct InlineMediaSaveAlertModifier: ViewModifier {
  let controller: InlineVideoPlayerController

  func body(content: Content) -> some View {
    let alert = controller.pendingSaveError
    content.alert(
      alert?.title ?? "",
      isPresented: Binding(
        get: { controller.pendingSaveError != nil },
        set: { if !$0 { controller.dismissSaveError() } }
      ),
      presenting: alert
    ) { item in
      if item.isPermissionDenied {
        Button("Open Settings") { controller.openSettings() }
        Button("Cancel", role: .cancel) { controller.dismissSaveError() }
      } else {
        Button("OK", role: .cancel) { controller.dismissSaveError() }
      }
    } message: { item in
      if item.isPermissionDenied {
        Text("Allow OpenCode to add photos in Settings.")
      }
    }
  }
}