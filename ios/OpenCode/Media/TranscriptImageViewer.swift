import AVFoundation
import ComposableArchitecture
import SwiftUI
import UIKit

/// Images, video and audio to show full screen, opened on `id`.
struct TranscriptImagePreview: Identifiable {
  struct Page: Identifiable {
    let id: String
    var file: ViewerFile?
    var phase: ViewerFile.Phase = .opening
    private var markdownSource: Bool?
    nonisolated var showsSource: Bool {
      get {
        if case .ready(.text, _) = phase { return true }
        if case .preparingPreview = phase { return true }
        guard case .ready(.markdown, _) = phase else { return false }
        return markdownSource ?? (file?.reference.line != nil)
      }
      set { markdownSource = newValue }
    }
    var image: UIImage?
    let label: String
    /// A line under the title, such as dimensions and size.
    var detail: String? = nil
    var mediaHash: String? = nil
    var name: String? = nil
    var isUnavailable: Bool = false
    /// A poster may be the flight image, never the source for movie markup.
    var isVideo = false
    var movieLease: ComposerMovieLease?
    var videoURL: URL?
    var videoAssetID: String?
    var imageSource: SessionVisualImageSource?
    var playback: FilePlayback? {
      if case let .ready(.player(playback), _) = phase { playback } else { nil }
    }
    var loadFailed: Bool = false
    var didFallbackFromStreaming: Bool = false
    /// The original didn't decode: `image` stays the row's thumbnail, which
    /// Draw on Image doesn't mark up.
    var originalFailed = false
    /// Set while `image` is its row's thumbnail: the bytes its original
    /// decodes from off the main actor (empty for a `media:` hash).
    var original: Data? = nil

    /// `image` is the row's copy of `file`: the pixels that were tapped. An
    /// agent may have written over the file since, so only the version named by
    /// `expectedEntityTag` replaces them.
    var isRowSnapshot = false
    var expectedEntityTag: String?
    /// The person sent it: it stays listed even when the file is gone.
    var isUserSent = false
    /// The transcript's own player, lent for as long as this page shows it.
    var isBorrowedPlayback = false
    /// `image` is the original, at most `ImageDownsampling.viewerMaxPixels`.
    var showsOriginal = false
    /// What the original was decoded from, for Save to Photos. Let go with it.
    var originalData: Data?

    /// Keep immutable inline bytes after a successful decode; a distant page
    /// can then drop its UIImage without losing the original.
    let reloadBytes: Data?

    /// Lets go of pixels that can be had again. A failed original is no
    /// replacement for the thumbnail we can still display, and neither is a
    /// file for a snapshot of it whose version isn't known.
    fileprivate mutating func evictImage(server: OpenCodeServer?) {
      let isCopy = original?.isEmpty == true && MediaReferenceResolver.showsCopy(self, server: server)
      guard image != nil, !isVideo, !isUnavailable, !originalFailed || isCopy, original == nil || isCopy else { return }
      if file != nil {
        guard server != nil, !isRowSnapshot || expectedEntityTag != nil || imageSource != nil else { return }
        // Back here it opens like any file: from its copy on disk, then checked.
        phase = .opening
        isRowSnapshot = false
      } else {
        guard reloadBytes != nil || (mediaHash != nil && server != nil) || imageSource != nil else { return }
        original = reloadBytes
      }
      image = nil
      originalData = nil
      showsOriginal = false
    }

    init(file: AgentFileReference, directory: String?) {
      self.init(id: file.zoomSourceID, image: nil, label: file.name, name: file.name)
      self.file = ViewerFile(reference: file, directory: directory)
      detail = self.file?.locationLabel
      isVideo = file.kind == .video
    }

    var canShareMovie: Bool {
      if case let .ready(_, url) = phase { file != nil || url != nil || playback != nil && videoAssetID != nil } else { false }
    }

    var isReady: Bool { if case .ready = phase { true } else { false } }
    var kind: AgentFileReference.Kind { isVideo ? .video : file?.reference.kind ?? .image }

    /// Opened from its path, rather than from a picture of it in the transcript.
    var isFilePage: Bool { file != nil && !isRowSnapshot }

    /// What Copy Path copies; a video sent as bytes has no path.
    var copyablePath: String? {
      guard let file, file.reference.movieBlob == nil else { return nil }
      return file.target?.absolutePath ?? file.reference.path
    }

    init(
      id: String,
      image: UIImage?,
      label: String,
      detail: String? = nil,
      mediaHash: String? = nil,
      name: String? = nil,
      isUnavailable: Bool = false,
      loadFailed: Bool = false,
      original: Data? = nil,
      reloadBytes: Data? = nil
    ) {
      self.id = id
      self.image = image
      self.label = label
      self.detail = detail
      self.mediaHash = mediaHash
      self.name = name
      self.isUnavailable = isUnavailable
      self.loadFailed = loadFailed
      self.reloadBytes = reloadBytes ?? original.flatMap { $0.isEmpty ? nil : $0 }
      self.original = original
    }
  }

  let id: String
  var pages: [Page]
  var server: OpenCodeServer? = nil
  private let positions = PagePositions()

  /// Where `id`'s page is: one lookup, however many pages there are.
  func index(of id: String) -> Int? { positions.index(of: id, in: pages) }

  func page(_ id: String) -> Page? { index(of: id).map { pages[$0] } }

  init(file: AgentFileReference, server: OpenCodeServer, directory: String?) {
    self.init(id: file.zoomSourceID, pages: [Page(file: file, directory: directory)], server: server)
  }

  init(id: String, image: UIImage, label: String, server: OpenCodeServer? = nil) {
    self.id = id
    pages = [.init(id: id, image: image, label: label)]
    self.server = server
  }

  init(id: String, pages: [Page], server: OpenCodeServer? = nil) {
    self.id = id
    self.pages = pages
    self.server = server
  }

  init?(
    attachments: [OpenCodeImageAttachment],
    selectedID: String,
    label: String,
    server: OpenCodeServer? = nil
  ) {
    let items = attachments.compactMap { attachment -> (attachment: OpenCodeImageAttachment, image: UIImage?, original: Data?)? in
      let needsSnapshot = attachment.data.isEmpty && (server == nil || MediaReferenceResolver.isUnavailable(attachment, server: server))
      if let page = MediaReferenceResolver.viewerPage(id: attachment.id, data: attachment.data, mediaHash: attachment.mediaHash,
                                                     needsPixels: attachment.id == selectedID || needsSnapshot) {
        return (attachment, page.image, page.original)
      }
      if attachment.mediaHash != nil || attachment.isUnavailable {
        return (attachment, nil, nil)
      }
      return nil
    }
    guard items.contains(where: { $0.attachment.id == selectedID }) else { return nil }
    id = selectedID
    self.server = server
    pages = items.enumerated().map { index, item in
      let pageLabel = item.attachment.name ?? "\(label) \(index + 1) of \(items.count)"
      return .init(
        id: item.attachment.id,
        image: item.image,
        label: pageLabel,
        mediaHash: item.attachment.mediaHash,
        name: item.attachment.name,
        isUnavailable: item.attachment.isUnavailable || MediaReferenceResolver.isUnavailable(item.attachment, server: server),
        original: item.original, reloadBytes: item.attachment.data.isEmpty ? nil : item.attachment.data
      )
    }
  }
}

@Reducer
struct FullscreenViewerFeature {
  /// Told when the page showing the transcript's own player lets it go, before
  /// the page does: `stillSelected` when the viewer is closing on it, so the
  /// card it came from can carry on.
  typealias ReturnPlayback = @MainActor (_ pageID: String, _ stillSelected: Bool) -> Void

  nonisolated private enum CancelID: Hashable, Sendable {
    case pageLoad(String)
    case original(String)
    case file(String), export, frame
    case save, saveFeedback, autoHide, scrub, missing
  }

  /// Controls leave this long after they were last used, while a video plays.
  static let autoHideDelay: Duration = .seconds(3)
  /// How long Save shows its checkmark.
  static let savedFeedback: Duration = .milliseconds(1_600)
  /// A page the filmstrip passes over quicker than this loads nothing.
  static let scrubLoadDelay: Duration = .milliseconds(120)

  enum OriginalLoad {
    case loading
    /// Someone looked closer, so it doesn't wait for a faster link.
    case wanted
    /// The link is slow: it waits until someone looks closer.
    case held
  }

  struct SaveFailure: Equatable {
    var isVideo: Bool
    var error: MediaSaveError
    var title: String { isVideo ? "Couldn’t save video" : "Couldn’t save photo" }
  }

  @ObservableState
  struct State: Equatable {
    var preview: TranscriptImagePreview
    var selectedID: String
    // Documents stay on the Back stack; only the active preview can be paged.
    var documents: [TranscriptImagePreview.Page] = []
    @Shared(.fileViewerWrapsLines) var wrapsLines = false
    var sharedMovie: SharedMovie?
    var shareURL: URL?
    var frameCaptureFailed = false
    var shareError: AgentFileError?
    var shareProgress: String?
    var savePhase: MediaSavePhase = .idle
    /// The page `savePhase` is about: a save goes on after its page is left.
    var savingPageID: String?
    var saveFailure: SaveFailure?
    var isShowingControls = false
    /// A video is playing and nothing is holding the controls up.
    var allowsAutoHide = false
    var isScrubbingFilmstrip = false
    /// The filmstrip stopped on a page that hasn't begun to load.
    var awaitsScrubLoad = false
    var isDismissed = false
    /// Pages can be taken out (a composer's pending photos).
    var allowsRemove = false
    /// The last page was removed: the viewer goes without flying home.
    var isDiscarded = false
    /// Draw on Image hands a marked-up copy to the opener's prompt
    /// (`addDrawing`).
    var allowsDrawing = false
    @Presents var drawing: ImageDrawingFeature.State?
    /// Compact Image Previews: where the selected page's original is.
    var originalLoad: OriginalLoad?
    /// Add to Prompt landed: the viewer goes once the editor has.
    var closesAfterDrawing = false

    init(preview: TranscriptImagePreview, isShowingControls: Bool = false, allowsRemove: Bool = false, allowsDrawing: Bool = false) {
      self.preview = preview
      self.selectedID = preview.id
      let opening = preview.page(preview.id)
      self.isShowingControls = isShowingControls || opening?.isVideo == true || (opening?.file != nil && opening?.image == nil)
      self.allowsRemove = allowsRemove
      self.allowsDrawing = allowsDrawing
      evictDistantImages()
    }

    /// Keeps the pixels of the selected page and the `distance` either side.
    fileprivate mutating func evictDistantImages(beyond distance: Int = 1) {
      guard let selected = preview.index(of: selectedID) else { return }
      let server = preview.server
      for index in preview.pages.indices where abs(index - selected) > distance && preview.pages[index].image != nil {
        preview.pages[index].evictImage(server: server)
      }
    }

    fileprivate func activeImageIndex(_ id: String) -> Int? {
      guard id == selectedID, !isDiscarded, !isDismissed else { return nil }
      return preview.index(of: id)
    }

    func filePage(at depth: Int) -> TranscriptImagePreview.Page? {
      if documents.indices.contains(depth) { return documents[depth] }
      return depth == documents.count ? selectedPage : nil
    }

    var selectedIndex: Int? { preview.index(of: selectedID) }

    var selectedPage: TranscriptImagePreview.Page? {
      get { preview.page(selectedID) ?? preview.pages.first }
      set {
        guard let newValue, let index = selectedIndex else { return }
        preview.pages[index] = newValue
      }
    }

    func savePhase(for id: String) -> MediaSavePhase { savingPageID == id ? savePhase : .idle }

    fileprivate var canAutoHide: Bool {
      allowsAutoHide && isShowingControls && !isScrubbingFilmstrip && !savePhase.isBusy && saveFailure == nil
        && shareProgress == nil && shareURL == nil && shareError == nil && drawing == nil && !frameCaptureFailed
        && selectedPage?.kind == .video
    }
  }

  enum Action: Equatable {
    case task
    case pageSelected(String)
    case filmstripScrubBegan
    case filmstripScrubbed(String)
    /// The filmstrip has rested on a page for `scrubLoadDelay`.
    case filmstripRested
    case filmstripScrubEnded
    case filmstripTapped(String)
    case filmstripTileUnavailable(String)
    case pageConfirmedMissing(String)
    case openFile(AgentFileReference)
    case popToDepth(Int)
    case loadFile(confirmed: Bool)
    case fileUpdated(String, ViewerFile.Phase, export: Bool)
    case streamFailed(String, AgentFileError)
    case movieExported(String, SharedMovie?)
    case frameCaptured(String, UIImage?)
    case frameCaptureErrorDismissed
    case toggleSource, toggleWrap, shareDismissed, disappeared
    case retryPageTapped(String)
    case mediaLoaded(pageID: String, MediaReferenceLoadResult)
    case mediaDecoded(pageID: String, UIImage?)
    case originalDecoded(pageID: String, UIImage?)
    /// The largest of the smaller copies, before the original.
    case previewDecoded(pageID: String, UIImage)
    case originalHeld(pageID: String)
    case zoomed(pageID: String)
    /// Whether the original that Share or Copy waited for is here.
    case originalFetched(pageID: String, Bool)
    /// The full image behind a page's thumbnail; nil keeps the thumbnail.
    case originalLoaded(pageID: String, MediaPageOriginal?)
    case imageTapped
    /// The selected video's controls were used or its playback changed.
    case playbackActivity(allowsAutoHide: Bool)
    case autoHideElapsed
    case closeTapped
    /// The selected video goes on in picture in picture after the viewer.
    case continuedInPictureInPicture
    case saveTapped
    case saveProgressed(MediaSavePhase)
    /// Photos has it, or nil when it can't take the format.
    case saveFinished(MediaSaveError?)
    case saveNeedsSharing(URL, SharedMovie?)
    case saveFeedbackEnded
    case saveFailureDismissed
    case openSettingsTapped
    case shareTapped
    case copyImageTapped, copyPathTapped
    case removeTapped
    case drawTapped
    case memoryWarning
    case drawing(PresentationAction<ImageDrawingFeature.Action>)
    case delegate(Delegate)

    enum Delegate: Equatable {
      /// The page's media is no longer wanted.
      case removed(String)
    }
  }

  @Dependency(\.photoLibrary) private var photos
  @Dependency(\.mediaExport) private var mediaExport
  @Dependency(\.mediaAvailability) private var availability
  @Dependency(\.mediaReferenceClient) private var mediaReferences
  @Dependency(\.mediaPreviews) private var mediaPreviews
  @Dependency(\.transcriptImageCache) private var imageCache
  @Dependency(\.continuousClock) private var clock
  @Dependency(\.haptics) private var haptics

  private let sessionMedia: SessionVisualMedia?
  private let addDrawing: ImageDrawingFeature.Add
  private let onReturnBorrowedPlayback: ReturnPlayback?

  /// `addDrawing` is the opener's prompt, for a viewer that `allowsDrawing`.
  init(
    addDrawing: ImageDrawingFeature.Add? = nil, sessionMedia: SessionVisualMedia? = nil,
    onReturnBorrowedPlayback: ReturnPlayback? = nil
  ) {
    self.sessionMedia = sessionMedia
    self.addDrawing = addDrawing ?? { _ in false }
    self.onReturnBorrowedPlayback = onReturnBorrowedPlayback
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .openFile(let reference):
        guard let document = state.selectedPage, let file = document.file, document.kind == .text else { return .none }
        let target = ViewerFile(reference: reference, directory: file.fileDirectory, serverHome: file.serverHome, fallbackPaths: file.fallbackPaths)
        let page = TranscriptImagePreview.Page(file: target)
        let next = sessionMedia?.preview(file: target) ?? .init(id: page.id, pages: [page], server: state.preview.server)
        let leaving = leavePage(in: &state)
        state.documents.append(document)
        state.preview = next
        state.selectedID = next.id
        state.isShowingControls = true
        return .merge(leaving, loadSelected(in: &state))

      case .popToDepth(let depth):
        guard state.documents.indices.contains(depth) else { return .none }
        let leaving = leavePage(in: &state)
        let document = state.documents[depth]
        state.documents.removeLast(state.documents.count - depth)
        state.preview = .init(id: document.id, pages: [document], server: state.preview.server)
        state.selectedID = document.id
        state.isShowingControls = true
        return leaving

      case .loadFile(let confirmed):
        if !confirmed { state.selectedPage?.didFallbackFromStreaming = false }
        return loadFile(state: &state, confirmed: confirmed)

      case let .fileUpdated(id, phase, export):
        guard let page = state.selectedPage, page.id == id, !state.isDiscarded else { return .none }
        if case let .resolved(target) = phase {
          state.selectedPage?.file?.resolvedTarget = target
          let label = state.selectedPage?.file?.locationLabel
          state.selectedPage?.detail = label
          return .none
        }
        if export {
          switch phase {
          case let .downloading(received, expected): state.shareProgress = ViewerFile.progressText(received: received, expected: expected)
          case let .ready(_, url):
            if case let .ready(content, _) = page.phase { state.selectedPage?.phase = .ready(content, localURL: url) }
            state.shareURL = url
            state.shareProgress = nil
          case .failed(let error):
            state.shareError = error
            state.shareProgress = nil
          default: break
          }
          return .none
        }
        // Keep a cached Preview visible if the reader switched to it before revalidation.
        if case .preparingPreview = phase, case .ready(.markdown, _) = page.phase, !page.showsSource { return .none }
        if page.file?.reference.movieBlob != nil, phase == .failed(.notFound) { state.selectedPage?.isUnavailable = true }
        if case .failed = phase { state.isShowingControls = true }
        state.selectedPage?.phase = phase
        if case let .ready(.image(image), _) = phase {
          state.selectedPage?.image = image
          state.selectedPage?.showsOriginal = true
        }
        return phase == .failed(.notFound) ? confirmMissing(page, server: state.preview.server) : .none

      case let .streamFailed(id, error):
        guard let page = state.selectedPage, page.id == id, !state.isDiscarded else { return .none }
        returnBorrowedPlayback(in: &state, stillSelected: false)
        if error != .notFound, error != .unauthorized, !page.didFallbackFromStreaming, page.file != nil {
          state.selectedPage?.didFallbackFromStreaming = true
          return loadFile(state: &state, allowStreaming: false)
        }
        state.selectedPage?.phase = .failed(error)
        state.isShowingControls = true
        return error == .notFound ? confirmMissing(page, server: state.preview.server) : .none

      case .toggleSource:
        guard case .ready(.markdown, _) = state.selectedPage?.phase else { return .none }
        state.selectedPage?.showsSource.toggle()
        haptics.play(.selection)
        return .none
      case .toggleWrap:
        state.$wrapsLines.withLock { $0.toggle() }
        return .none
      case .shareDismissed:
        state.sharedMovie = nil
        state.shareURL = nil
        state.shareError = nil
        return autoHide(state)
      case .disappeared:
        // A cover can also make the viewer disappear. It must keep the
        // original alive until the editor returns.
        guard state.drawing == nil, let id = state.selectedPage?.id else { return .none }
        imageCache.setViewerActive(false)
        returnBorrowedPlayback(in: &state, stillSelected: true)
        if case .ready(.player, _) = state.selectedPage?.phase { state.selectedPage?.phase = .opening }
        if case .preparingPreview = state.selectedPage?.phase { state.selectedPage?.phase = .opening }
        state.allowsAutoHide = false
        state.shareProgress = nil
        state.originalLoad = nil
        state.savePhase = .idle
        state.savingPageID = nil
        return .merge(
          cancelPage(id),
          .cancel(id: CancelID.save),
          .cancel(id: CancelID.saveFeedback),
          .cancel(id: CancelID.missing)
        )

      case .task:
        imageCache.setViewerActive(true)
        return loadSelected(in: &state)

      case let .pageSelected(id):
        return selectPage(id, playsSelectionHaptic: false, in: &state)

      case .filmstripScrubBegan:
        haptics.prepare(.selection)
        state.isScrubbingFilmstrip = true
        return .cancel(id: CancelID.autoHide)

      case let .filmstripScrubbed(id):
        return selectPage(id, playsSelectionHaptic: true, waits: state.isScrubbingFilmstrip, in: &state)

      case let .filmstripTapped(id):
        return selectPage(id, playsSelectionHaptic: true, in: &state)

      case let .filmstripTileUnavailable(id):
        guard !availability.isPassthrough, !state.isScrubbingFilmstrip, !state.isDiscarded,
              id != state.selectedID, let page = state.preview.page(id), !page.isUserSent,
              let server = state.preview.server, let file = page.file, file.reference.movieBlob == nil
        else { return .none }
        return .run { [availability] send in
          let resolved = await availability.resolve(
            file.reference, server: server, directory: file.directory, fallbackPaths: file.fallbackPaths
          )
          guard !Task.isCancelled, resolved.isMissing else { return }
          await send(.pageConfirmedMissing(id))
        }
        .cancellable(id: CancelID.missing)

      case let .pageConfirmedMissing(id):
        guard !state.isScrubbingFilmstrip, !state.isDiscarded, id != state.selectedID,
              state.preview.pages.count > 1,
              let index = state.preview.pages.firstIndex(where: { $0.id == id }),
              !state.preview.pages[index].isUserSent
        else { return .none }
        var pages = state.preview.pages
        pages.remove(at: index)
        state.preview = TranscriptImagePreview(id: state.preview.id, pages: pages, server: state.preview.server)
        return .none

      case .filmstripRested:
        // A video would start playing under a finger still looking for its page.
        guard state.awaitsScrubLoad, state.selectedPage?.kind.isTimeBased != true else { return .none }
        return loadSelected(in: &state)

      case .filmstripScrubEnded:
        state.isScrubbingFilmstrip = false
        guard state.awaitsScrubLoad else { return autoHide(state) }
        return .merge(.cancel(id: CancelID.scrub), loadSelected(in: &state))

      case let .retryPageTapped(id):
        guard state.selectedID == id else { return .none }
        state.selectedPage?.loadFailed = false
        return loadSelected(in: &state)

      case let .mediaLoaded(pageID, result):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        switch result {
        case let .loaded(data):
          let hash = state.preview.pages[index].mediaHash
          if let image = imageCache.image(forKey: CachedImage.cacheKey(id: pageID, mediaHash: hash)) {
            state.preview.pages[index].image = image
            state.preview.pages[index].isUnavailable = false
            state.preview.pages[index].loadFailed = false
            return .none
          }
          return .run { [imageCache] send in
            let image = await MediaOriginals.blob(id: pageID, data: data, mediaHash: hash, cache: imageCache)
            try Task.checkCancellation()
            await send(.mediaDecoded(pageID: pageID, image))
          }
          .cancellable(id: CancelID.pageLoad(pageID), cancelInFlight: true)
        case .unavailable:
          state.preview.pages[index].isUnavailable = true
          state.preview.pages[index].loadFailed = false
        case .failed:
          state.preview.pages[index].loadFailed = true
        }
        return .none

      case let .mediaDecoded(pageID, image):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        if let image {
          state.preview.pages[index].image = image
          state.preview.pages[index].isUnavailable = false
          state.preview.pages[index].loadFailed = false
        } else {
          state.preview.pages[index].loadFailed = true
        }
        return .none

      case let .previewDecoded(pageID, image):
        guard let index = state.activeImageIndex(pageID), state.preview.pages[index].original != nil else { return .none }
        state.preview.pages[index].image = image
        return .none

      case let .zoomed(pageID):
        // On a slow link the original waits until someone looks closer.
        guard let page = state.selectedPage, page.id == pageID,
              MediaReferenceResolver.showsCopy(page, server: state.preview.server) else { return .none }
        switch state.originalLoad {
        case .loading: state.originalLoad = .wanted
        case .wanted: break
        case .held, nil: return decodeOriginal(id: pageID, isWanted: true, in: &state)
        }
        return .none

      case let .originalHeld(pageID):
        guard state.activeImageIndex(pageID) != nil else { return .none }
        if state.originalLoad == .wanted { return decodeOriginal(id: pageID, isWanted: true, in: &state) }
        state.originalLoad = .held
        return .none

      case let .originalFetched(pageID, isLoaded):
        guard state.selectedID == pageID, !state.isDiscarded, !state.isDismissed else { return .none }
        state.shareProgress = nil
        if !isLoaded { state.shareError = .unreadable }
        return .none

      case let .originalDecoded(pageID, image):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        state.originalLoad = nil
        if image == nil, MediaReferenceResolver.showsCopy(state.preview.pages[index], server: state.preview.server) {
          // `original` stays, so Save, Share and the next visit ask for it again: a smaller copy never passes for it.
          state.preview.pages[index].originalFailed = true
          state.preview.pages[index].loadFailed = state.preview.pages[index].image == nil
          if state.preview.pages[index].loadFailed, let hash = state.preview.pages[index].mediaHash, mediaReferences.isUnavailable(state.preview.server, hash: hash) {
            state.preview.pages[index].isUnavailable = true
            state.preview.pages[index].loadFailed = false
          }
          return .none
        }
        // The thumbnail's shape, so nothing moves.
        if let image {
          state.preview.pages[index].image = image
          state.preview.pages[index].originalFailed = false
        } else {
          state.preview.pages[index].originalFailed = true
        }
        if image == nil && state.preview.pages[index].image == nil { state.preview.pages[index].loadFailed = true }
        if image != nil || state.preview.pages[index].image != nil { state.preview.pages[index].original = nil }
        return .none

      case let .originalLoaded(pageID, original):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        if let original {
          state.preview.pages[index].image = original.image
          state.preview.pages[index].originalData = original.data
          state.preview.pages[index].showsOriginal = true
          state.preview.pages[index].loadFailed = false
        } else if state.preview.pages[index].image == nil {
          state.preview.pages[index].loadFailed = true
        }
        return .none

      case .imageTapped:
        state.isShowingControls.toggle()
        return autoHide(state)

      case let .playbackActivity(allowsAutoHide):
        if state.allowsAutoHide != allowsAutoHide { state.allowsAutoHide = allowsAutoHide }
        return autoHide(state)

      case .autoHideElapsed:
        guard state.canAutoHide else { return .none }
        state.isShowingControls = false
        return .none

      case .closeTapped:
        state.isDismissed = true
        return .none

      case .continuedInPictureInPicture:
        // Whoever keeps it floating gives a borrowed player back when it ends:
        // the card it came from would pause it now.
        state.selectedPage?.isBorrowedPlayback = false
        return .none

      case .saveTapped, .saveProgressed, .saveFinished, .saveNeedsSharing, .saveFeedbackEnded, .saveFailureDismissed,
           .openSettingsTapped, .copyImageTapped, .copyPathTapped:
        return export(&state, action)

      case .shareTapped:
        guard let page = state.selectedPage else { return .none }
        if page.isFilePage || page.isVideo {
          guard state.shareProgress == nil else { return .none }
          if case let .ready(_, url?) = page.phase {
            state.shareURL = url
            return .none
          }
          if page.file == nil, page.videoAssetID != nil, let playback = page.playback {
            state.shareProgress = "Preparing movie…"
            return .run { @MainActor [id = page.id] send in
              guard let item = playback.player.currentItem else { await send(.movieExported(id, nil)); return }
              let movie = try? await SharedMovie.export(item)
              try Task.checkCancellation()
              await send(.movieExported(id, movie))
            }.cancellable(id: CancelID.export, cancelInFlight: true)
          }
          guard page.file != nil, page.isReady || page.image != nil else { return .none }
          return loadFile(state: &state, export: true)
        }
        guard let shown = page.image else { return .none }
        if MediaReferenceResolver.showsCopy(page, server: state.preview.server) {
          return fetchOriginal(of: page, shown: shown, in: &state) { [mediaExport] in mediaExport.shareImage($0, page.label) }
        }
        return .run { [mediaExport, server = state.preview.server] _ in
          let image = if let data = page.original {
            await MediaOriginals.image(data, mediaHash: page.mediaHash, server: server) ?? shown
          } else { shown }
          await mediaExport.shareImage(image, page.label)
        }

      case let .movieExported(id, movie):
        guard state.selectedID == id, !state.isDiscarded else { return .none }
        state.shareProgress = nil
        state.sharedMovie = movie
        state.shareURL = movie?.url
        if movie == nil { state.shareError = .unreadable }
        return .none

      case .removeTapped:
        guard state.allowsRemove, !state.isDiscarded, let index = state.selectedIndex else { return .none }
        let leaving = leavePage(in: &state)
        var pages = state.preview.pages
        let removed = pages.remove(at: index)
        if pages.isEmpty {
          state.isDiscarded = true
        } else {
          state.preview = TranscriptImagePreview(id: state.preview.id, pages: pages, server: state.preview.server)
          state.selectedID = pages[min(index, pages.count - 1)].id
          state.evictDistantImages()
        }
        let load = state.isDiscarded ? Effect<Action>.none : loadSelected(in: &state)
        return .merge(leaving, .concatenate(.send(.delegate(.removed(removed.id))), load))

      case .drawTapped:
        if let page = state.selectedPage, page.isVideo {
          guard state.allowsDrawing, let playback = page.playback,
                playback.player.currentItem?.status == .readyToPlay else { return .none }
          return .run { [id = page.id] send in
            let image: UIImage?
            do { image = try await VideoFrameCapture.capture(from: playback.player) }
            catch is CancellationError { return }
            catch { image = nil }
            try Task.checkCancellation()
            await send(.frameCaptured(id, image))
          }.cancellable(id: CancelID.frame, cancelInFlight: true)
        }
        // On the decoded original, never the row's thumbnail.
        guard state.allowsDrawing, let page = state.selectedPage, page.kind == .image, page.original == nil,
              !page.originalFailed, let image = page.image
        else { return .none }
        state.drawing = ImageDrawingFeature.State(image: image)
        return .none

      case let .frameCaptured(id, image):
        guard state.selectedPage?.id == id, state.selectedPage?.playback != nil, !state.isDismissed else { return .none }
        if let image {
          state.drawing = .init(image: image)
        } else {
          state.frameCaptureFailed = true
          haptics.play(.error)
        }
        return .none

      case .frameCaptureErrorDismissed:
        state.frameCaptureFailed = false
        return .none

      case .memoryWarning:
        state.evictDistantImages(beyond: 0)
        return .none

      case .drawing(.presented(.delegate(.added))):
        state.closesAfterDrawing = true
        return .none

      case .drawing, .delegate:
        return .none
      }
    }
    .ifLet(\.$drawing, action: \.drawing) {
      ImageDrawingFeature(add: addDrawing)
    }
  }

  // MARK: Pages

  /// `waits` while the filmstrip is still moving: the page shows its
  /// thumbnail, and loads once the strip rests or is let go.
  private func selectPage(_ id: String, playsSelectionHaptic: Bool, waits: Bool = false, in state: inout State) -> Effect<Action> {
    guard id != state.selectedID, state.preview.index(of: id) != nil else { return .none }
    if playsSelectionHaptic { haptics.play(.selection) }
    let leaving = leavePage(in: &state)
    state.selectedID = id
    state.evictDistantImages()
    if state.selectedPage?.kind.isTimeBased == true { state.isShowingControls = true }
    guard waits, let page = state.selectedPage, needsLoading(page) else { return .merge(leaving, loadSelected(in: &state)) }
    state.awaitsScrubLoad = true
    return .merge(leaving, .run { [clock] send in
      try await clock.sleep(for: Self.scrubLoadDelay)
      await send(.filmstripRested)
    }
    .cancellable(id: CancelID.scrub, cancelInFlight: true))
  }

  private func leavePage(in state: inout State) -> Effect<Action> {
    let id = state.selectedID
    returnBorrowedPlayback(in: &state, stillSelected: false)
    if state.selectedPage?.playback != nil || state.selectedPage?.isReady == false {
      state.selectedPage?.phase = .opening
    }
    state.shareProgress = nil
    state.originalLoad = nil
    state.allowsAutoHide = false
    state.awaitsScrubLoad = false
    return cancelPage(id)
  }

  /// Before the page's phase changes: that's what holds the player.
  private func returnBorrowedPlayback(in state: inout State, stillSelected: Bool) {
    guard let page = state.selectedPage, page.isBorrowedPlayback else { return }
    onReturnBorrowedPlayback?(page.id, stillSelected)
    state.selectedPage?.isBorrowedPlayback = false
  }

  private func cancelPage(_ id: String) -> Effect<Action> {
    .merge(
      .cancel(id: CancelID.file(id)),
      .cancel(id: CancelID.export),
      .cancel(id: CancelID.frame),
      .cancel(id: CancelID.original(id)),
      .cancel(id: CancelID.pageLoad(id)),
      .cancel(id: CancelID.autoHide),
      .cancel(id: CancelID.scrub)
    )
  }

  /// Whether `loadSelected` has anything to do for `page`.
  private func needsLoading(_ page: TranscriptImagePreview.Page) -> Bool {
    if page.isUnavailable || page.loadFailed { return false }
    if page.kind.isTimeBased { return page.playback == nil }
    return page.image == nil || page.original != nil || canUpgrade(page)
  }

  /// `image` is a thumbnail or preview whose original can be read.
  private func canUpgrade(_ page: TranscriptImagePreview.Page) -> Bool {
    guard !page.showsOriginal else { return false }
    return page.imageSource?.hasOriginal == true || page.isRowSnapshot && page.expectedEntityTag != nil
  }

  private func loadSelected(in state: inout State) -> Effect<Action> {
    state.awaitsScrubLoad = false
    guard let page = state.selectedPage, !page.isUnavailable else { return .none }
    // A page that arrives with its player keeps it: nothing is asked again.
    if page.file != nil, page.image == nil || page.isVideo {
      return page.phase == .opening ? loadFile(state: &state) : .none
    }
    if page.isVideo {
      guard page.playback == nil, !page.loadFailed else { return .none }
      return .run { @MainActor [photos] send in
        let item: AVPlayerItem?
        if let url = page.videoURL { item = AVPlayerItem(url: url) }
        else if let asset = page.videoAssetID { item = await photos.playerItem(asset) }
        else { item = nil }
        try Task.checkCancellation()
        guard let item else { await send(.fileUpdated(page.id, .failed(.unreadable), export: false)); return }
        let source = (item.asset as? AVURLAsset)?.url
        let url = page.videoURL ?? (source?.isFileURL == true && item.videoComposition == nil ? source : nil)
        await send(.fileUpdated(page.id, .ready(.player(FilePlayback(player: AVPlayer(playerItem: item))), localURL: url), export: false))
      }.cancellable(id: CancelID.file(page.id), cancelInFlight: true)
    }
    if let file = page.file, page.imageSource == nil {
      guard canUpgrade(page), let tag = page.expectedEntityTag, let server = state.preview.server else { return .none }
      return .run { send in
        guard let original = await MediaOriginals.file(file, entityTag: tag, server: server) else { return }
        try Task.checkCancellation()
        await send(.originalLoaded(pageID: page.id, original))
      }.cancellable(id: CancelID.original(page.id), cancelInFlight: true)
    }
    if let source = page.imageSource, !page.loadFailed, page.image == nil || canUpgrade(page) {
      return .run { [server = state.preview.server] send in
        var original = await source.loadOriginal(server: server)
        try Task.checkCancellation()
        if original == nil, page.image == nil {
          original = await source.load(server: server).map { MediaPageOriginal(image: $0) }
          try Task.checkCancellation()
        }
        await send(.originalLoaded(pageID: page.id, original))
      }.cancellable(id: CancelID.original(page.id), cancelInFlight: true)
    }
    if page.original != nil { return page.loadFailed ? .none : decodeOriginal(id: page.id, in: &state) }
    return loadPageIfNeeded(id: page.id, in: &state)
  }

  private func loadFile(state: inout State, confirmed: Bool = false, export: Bool = false, allowStreaming: Bool = true) -> Effect<Action> {
    guard let page = state.selectedPage, let file = page.file, let server = state.preview.server else { return .none }
    let confirmedSize: Int64?
    if confirmed {
      guard case let .confirmLarge(size) = page.phase else { return .none }
      confirmedSize = size ?? 0
    } else { confirmedSize = nil }
    if export { state.shareProgress = "Downloading…" } else { state.selectedPage?.phase = .opening }
    return .run { send in
      for await phase in file.phases(server: server, confirmedSize: confirmedSize, export: export, allowStreaming: allowStreaming) {
        await send(.fileUpdated(page.id, phase, export: export))
      }
    }
    .cancellable(id: export ? CancelID.export : CancelID.file(page.id), cancelInFlight: true)
  }

  /// The viewer's own reads take any 404 at its word; hiding a file in the
  /// transcript takes the server's. Asks it, and says so only then.
  private func confirmMissing(_ page: TranscriptImagePreview.Page, server: OpenCodeServer?) -> Effect<Action> {
    guard !page.isUserSent, !availability.isPassthrough, let server,
          let file = page.file, file.reference.movieBlob == nil, let target = file.target
    else { return .none }
    return .run { [availability] _ in
      let answer = await MediaChecker.liveRead(.init(reference: file.reference, target: target, server: server, existenceOnly: true))
      try Task.checkCancellation()
      guard answer == .missing else { return }
      await availability.markMissing(serverID: server.persistenceID, absolutePath: target.absolutePath)
    }
    .cancellable(id: CancelID.missing, cancelInFlight: true)
  }

  /// A page opened on its row's thumbnail takes its original once decoded.
  private func decodeOriginal(id: String, isWanted: Bool = false, in state: inout State) -> Effect<Action> {
    guard let page = state.preview.page(id), let data = page.original else { return .none }
    let server = state.preview.server
    let previewed = MediaReferenceResolver.usesPreviews(page.mediaHash, server: server) ? page.mediaHash : nil
    if previewed != nil { state.originalLoad = isWanted ? .wanted : .loading }
    return .run { [mediaPreviews, mediaReferences] send in
      var bytes = data
      if let previewed, let server, !isWanted, bytes.isEmpty {
        if let stored = await mediaReferences.stored(previewed) {
          bytes = stored
        } else {
          let preview = await MediaReferenceResolver.viewerPreview(server: server, hash: previewed, id: id)
          try Task.checkCancellation()
          if let preview { await send(.previewDecoded(pageID: id, preview)) }
          if let stored = await mediaReferences.stored(previewed) {
            bytes = stored
          } else if preview != nil || page.image != nil, await mediaPreviews.holdsImages(for: server) {
            return await send(.originalHeld(pageID: id))
          }
        }
      }
      let image = await MediaOriginals.image(bytes, mediaHash: page.mediaHash, server: server)
      try Task.checkCancellation()
      await send(.originalDecoded(pageID: id, image))
    }
    .cancellable(id: CancelID.original(id), cancelInFlight: true)
  }

  private func loadPageIfNeeded(id: String, in state: inout State) -> Effect<Action> {
    guard let page = state.preview.page(id), let index = state.preview.index(of: id),
          page.image == nil, !page.isUnavailable, !page.loadFailed, let hash = page.mediaHash
    else { return .none }
    if MediaReferenceResolver.usesPreviews(hash, server: state.preview.server) {
      state.preview.pages[index].original = Data()
      return decodeOriginal(id: id, in: &state)
    }
    guard let server = state.preview.server else {
      if let image = imageCache.image(forKey: CachedImage.cacheKey(id: id, mediaHash: hash)) {
        state.preview.pages[index].image = image
        return .none
      }
      return .run { [mediaReferences, imageCache] send in
        let (found, image) = await MediaOriginals.cachedBlob(id: id, mediaHash: hash, references: mediaReferences, cache: imageCache)
        try Task.checkCancellation()
        await send(found ? .mediaDecoded(pageID: id, image) : .mediaLoaded(pageID: id, .unavailable))
      }
      .cancellable(id: CancelID.pageLoad(id), cancelInFlight: true)
    }
    return .run { [mediaReferences] send in
      let result = await mediaReferences.load(server, hash: hash)
      try Task.checkCancellation()
      await send(.mediaLoaded(pageID: id, result))
    }
    .cancellable(id: CancelID.pageLoad(id), cancelInFlight: true)
  }

  // MARK: Controls

  /// Starts the wait again, or stops it while something holds the controls up.
  private func autoHide(_ state: State) -> Effect<Action> {
    guard state.canAutoHide else { return .cancel(id: CancelID.autoHide) }
    return .run { [clock] send in
      try await clock.sleep(for: Self.autoHideDelay)
      await send(.autoHideElapsed)
    }
    .cancellable(id: CancelID.autoHide, cancelInFlight: true)
  }

  // MARK: Saving and copying

  /// Hands `page`'s original on once it's here, or says that it couldn't be had.
  private func fetchOriginal(
    of page: TranscriptImagePreview.Page, shown: UIImage, in state: inout State, handOn: @escaping @MainActor @Sendable (UIImage) -> Void
  ) -> Effect<Action> {
    guard state.shareProgress == nil else { return .none }
    state.shareProgress = "Downloading…"
    return .run { [server = state.preview.server] send in
      let image = await MediaReferenceResolver.exported(page.original ?? Data(), mediaHash: page.mediaHash, shown: shown, server: server)
      try Task.checkCancellation()
      await send(.originalFetched(pageID: page.id, image != nil))
      try Task.checkCancellation()
      if let image { await handOn(image) }
    }
    .cancellable(id: CancelID.export, cancelInFlight: true)
  }

  private func export(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .saveTapped:
      guard !state.savePhase.isBusy, !state.isDiscarded, let page = state.selectedPage, !page.isUnavailable else { return .none }
      let server = state.preview.server
      if page.isVideo {
        guard page.canShareMovie else { return .none }
        state.savePhase = MediaOriginals.localMovie(page) == nil ? .downloading(nil) : .saving
        state.savingPageID = page.id
        return .merge(.cancel(id: CancelID.autoHide), .cancel(id: CancelID.saveFeedback), saveVideo(page, server: server))
      }
      guard page.kind == .image, let shown = page.image else { return .none }
      state.savePhase = .saving
      state.savingPageID = page.id
      return .merge(.cancel(id: CancelID.saveFeedback), .run { [mediaExport] send in
        do {
          try await MediaOriginals.savePhoto(page, shown: shown, server: server, to: mediaExport)
          await send(.saveFinished(nil))
        } catch { await send(.saveFinished((error as? MediaSaveError) ?? .failed)) }
      }
      .cancellable(id: CancelID.save, cancelInFlight: true))

    case let .saveProgressed(phase):
      guard state.savePhase.isBusy else { return .none }
      state.savePhase = phase
      return .none

    case .saveFinished(nil):
      state.savePhase = .saved
      haptics.play(.success)
      return .merge(autoHide(state), .run { [clock] send in
        try await clock.sleep(for: Self.savedFeedback)
        await send(.saveFeedbackEnded)
      }
      .cancellable(id: CancelID.saveFeedback, cancelInFlight: true))

    case let .saveFinished(error?):
      let isVideo = state.savingPageID.flatMap(state.preview.page)?.isVideo == true
      state.savePhase = .idle
      state.savingPageID = nil
      state.saveFailure = SaveFailure(isVideo: isVideo, error: error)
      haptics.play(.error)
      return .none

    case let .saveNeedsSharing(url, movie):
      state.savePhase = .idle
      state.savingPageID = nil
      state.sharedMovie = movie
      state.shareURL = url
      return .none

    case .saveFeedbackEnded:
      guard state.savePhase == .saved else { return .none }
      state.savePhase = .idle
      state.savingPageID = nil
      return .none

    case .saveFailureDismissed:
      state.saveFailure = nil
      return autoHide(state)

    case .openSettingsTapped:
      state.saveFailure = nil
      mediaExport.openSettings()
      return .none

    case .copyImageTapped:
      guard let page = state.selectedPage, let image = page.image, !page.isVideo else { return .none }
      if MediaReferenceResolver.showsCopy(page, server: state.preview.server) {
        return fetchOriginal(of: page, shown: image, in: &state) { [mediaExport, haptics] in
          mediaExport.copyImage($0)
          haptics.play(.tap)
        }
      }
      mediaExport.copyImage(image)
      haptics.play(.tap)
      return .none

    case .copyPathTapped:
      guard let path = state.selectedPage?.copyablePath else { return .none }
      mediaExport.copyText(path)
      haptics.play(.tap)
      return .none

    default:
      return .none
    }
  }

  /// Playback goes on: a streamed video is saved from a copy of its own.
  private func saveVideo(_ page: TranscriptImagePreview.Page, server: OpenCodeServer?) -> Effect<Action> {
    .run { [mediaExport] send in
      do {
        var movie: MediaOriginals.Movie?
        for try await step in await MediaOriginals.movie(page, server: server) {
          switch step {
          case let .downloading(progress): await send(.saveProgressed(.downloading(progress)))
          case let .ready(ready): movie = ready
          }
        }
        try Task.checkCancellation()
        guard let movie else { throw MediaSaveError.failed }
        await send(.saveProgressed(.saving))
        switch try await mediaExport.saveVideo(movie.url) {
        case .saved: await send(.saveFinished(nil))
        case .incompatibleFormat: await send(.saveNeedsSharing(movie.url, movie.exported))
        }
      } catch { await send(.saveFinished((error as? MediaSaveError) ?? .failed)) }
    }
    .cancellable(id: CancelID.save, cancelInFlight: true)
  }
}
