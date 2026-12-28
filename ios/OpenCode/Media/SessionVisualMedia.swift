import Dependencies
import UIKit

/// An ordered snapshot of the current session window. Collection never reads a
/// file, fetches a URL, or decodes all the other photos to open the tapped one.
@MainActor
struct SessionVisualMedia {
  let items: [OpenCodeTranscriptItem]
  let server: OpenCodeServer
  let directory: String?
  var serverHome: String? = nil
  var fallbackPaths: [String] = []

  typealias Page = TranscriptImagePreview.Page

  func preview(opening: TranscriptImagePreview) -> TranscriptImagePreview {
    var gallery = Gallery()
    for page in pages(keeping: { $0.id == opening.id }) { gallery.add(page) }
    for page in opening.pages { gallery.add(page, prefer: page.id == opening.id) }
    return gallery.preview(id: opening.id, server: server, directory: directory)
  }

  /// `file.directory` is where the tapped link lives; the transcript continues
  /// to resolve against its own directory, never the linked document’s folder.
  func preview(file: ViewerFile) -> TranscriptImagePreview? {
    guard isVisual(file.reference) else { return nil }
    var tapped = Page(file: file)
    let path = Gallery.path(tapped)
    var gallery = Gallery()
    for page in pages(keeping: { $0.id == tapped.id || path != nil && Gallery.path($0) == path }) { gallery.add(page) }
    if let existing = gallery.index(of: tapped), gallery.pages[existing].isUnavailable {
      return gallery.preview(id: gallery.pages[existing].id, server: server, directory: directory)
    }
    if file.directory != directory {
      // A link has no thumbnail. Use the existing transcript anchor if there
      // is one, not a same-spelled relative path in some other directory.
      if let index = gallery.index(of: tapped) {
        return gallery.preview(id: gallery.pages[index].id, server: server, directory: directory)
      }
      if let absolute = file.target?.absolutePath {
        tapped = Page(file: file, id: "file:" + absolute)
      }
    }
    gallery.add(tapped, prefer: true)
    return gallery.preview(id: tapped.id, server: server, directory: directory)
  }

  private struct Gallery {
    var pages: [Page] = []
    var byID: [String: Int] = [:]
    var byPath: [String: Int] = [:]

    func preview(id: String, server: OpenCodeServer, directory: String?) -> TranscriptImagePreview {
      // A swipe isn't permission to start another server location. Filter after
      // merging so a direct tap keeps its slot and confirmed pixels can stay.
      let allowed = pages.compactMap { page -> Page? in
        if let file = page.file {
          if page.id == id || file.reference.movieBlob != nil { return page }
          guard let target = file.target, AgentImagePlan.isInside(target, directory: directory) else {
            // The row's pixels, with no file behind them to read.
            guard page.isRowSnapshot else { return nil }
            var confirmed = page
            confirmed.file = nil
            confirmed.imageSource = nil
            confirmed.isRowSnapshot = false
            confirmed.expectedEntityTag = nil
            return confirmed
          }
        }
        if case let .markdown(source, base) = page.imageSource,
           let target = OpenCodeMarkdownBlock.imageFile(source)?.target(in: base),
           !AgentImagePlan.isInside(target, directory: directory) {
          guard page.image != nil else { return page.id == id ? page : nil }
          guard page.id != id else { return page }
          // Keep confirmed pixels: eviction must not turn a later swipe into a file read.
          var confirmed = page
          confirmed.imageSource = nil
          return confirmed
        }
        return page
      }
      return .init(id: id, pages: allowed, server: server)
    }

    func index(of page: Page) -> Int? {
      if let path = Self.path(page) { return byPath[path] }
      return byID[page.id]
    }

    static func path(_ page: Page) -> String? {
      page.file?.target?.absolutePath
    }

    mutating func add(_ page: Page, prefer: Bool = false) {
      let path = Self.path(page)
      if let index = path.flatMap({ byPath[$0] }) ?? byID[page.id] {
        if prefer || (pages[index].image == nil && page.image != nil) {
          let old = pages[index]
          var replacement = page
          // A bento tile already supplied its confirmed pixels. The file comes
          // along to be read in full, but only in the version they were read
          // from: `isRowSnapshot` keeps paging, drawing and sharing on them.
          if replacement.file == nil, let file = old.file {
            replacement.file = file
            replacement.isRowSnapshot = replacement.image != nil
            replacement.expectedEntityTag = replacement.expectedEntityTag ?? old.expectedEntityTag
            replacement.detail = replacement.detail ?? old.detail
            replacement.name = replacement.name ?? old.name
          }
          if replacement.image == nil, old.image != nil {
            replacement.image = old.image
            replacement.isRowSnapshot = old.isRowSnapshot
            replacement.expectedEntityTag = old.expectedEntityTag
          }
          replacement.isUserSent = replacement.isUserSent || old.isUserSent
          replacement.imageSource = replacement.imageSource ?? old.imageSource
          pages[index] = replacement
        } else if pages[index].expectedEntityTag == nil {
          // Named again in a reply: that's where its version is known from.
          pages[index].expectedEntityTag = page.expectedEntityTag
        }
        byID[page.id] = index
        if let path { byPath[path] = index }
      } else {
        byID[page.id] = pages.count
        if let path { byPath[path] = pages.count }
        pages.append(page)
      }
    }
  }

  private func isVisual(_ reference: AgentFileReference) -> Bool {
    reference.kind == .image || reference.kind == .video
  }

  /// Every photo, video and diagram the transcript shows, in its order. A file
  /// the agent named that isn't there is left out, as it is on screen, unless
  /// it's the page being opened (`keeping`).
  private func pages(keeping isOpening: (Page) -> Bool) -> [Page] {
    @Dependency(\.openCodeClient) var client
    @Dependency(\.imageLinkPreviewClient) var imageLinks
    @Dependency(\.experimentalFeatures) var experimentalFeatures
    @Dependency(\.mediaAvailability) var availability
    let markdownImages = MarkdownImageLoader.current
    let nativeMermaid = experimentalFeatures(.nativeMermaid)
    var pages: [Page] = []
    func attachments(_ images: [OpenCodeImageAttachment], label: String) {
      for (index, image) in images.enumerated() {
        guard image.mediaHash != nil || !image.data.isEmpty || image.isUnavailable else { continue }
        pages.append(Page(id: image.id, image: nil, label: image.name ?? "\(label) \(index + 1) of \(images.count)",
                          mediaHash: image.mediaHash, name: image.name, isUnavailable: image.isUnavailable,
                          original: image.data.isEmpty ? nil : image.data))
      }
    }
    func appendDiagram(_ source: String) {
      let window = MermaidRenderer.activeWindowScene.flatMap { scene in
        scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
      }
      let style = window?.traitCollection.userInterfaceStyle ?? UITraitCollection.current.userInterfaceStyle
      let theme: MermaidTheme = style == .dark ? .dark : .light
      let key = MermaidCacheKey(source: source, theme: theme)
      var page = Page(id: key.mediaID, image: nil, label: "Diagram, \(MermaidSyntax.diagramType(source) ?? "Mermaid")")
      page.imageSource = .diagram(source, theme)
      pages.append(page)
    }
    func append(_ page: Page, file reference: AgentFileReference) {
      if !page.isUserSent, reference.movieBlob == nil,
         availability.isKnownMissing(reference, server: server, directory: directory), !isOpening(page) { return }
      pages.append(page)
    }
    func appendFile(_ reference: AgentFileReference, occurrence: String? = nil, isUserSent: Bool = false) {
      guard isVisual(reference) else { return }
      let destination = ViewerFile(reference: reference, directory: directory, serverHome: serverHome, fallbackPaths: fallbackPaths)
      var id = reference.zoomSourceID
      var entityTag: String?
      if reference.kind == .image, let occurrence, let target = destination.target {
        let key = AgentImagePreviews.Key(server: server.persistenceID, path: target.absolutePath)
        id = AgentImageSighting(key: key, occurrence: occurrence).mediaID
        entityTag = AgentImagePreviews.shared.entityTag(for: key)
      }
      var page = Page(file: destination, id: id)
      page.isUserSent = isUserSent
      page.expectedEntityTag = entityTag
      append(page, file: reference)
    }
    func transcriptFile(_ file: OpenCodeTranscriptFile, isUserSent: Bool) {
      if let path = file.path { appendFile(.init(path: path), isUserSent: isUserSent); return }
      guard file.mime.lowercased().hasPrefix("video/") else { return }
      if MediaReferenceResolver.isUnavailable(file: file, server: server) {
        var page = Page(id: file.movieReference?.zoomSourceID ?? file.id, image: nil, label: file.name, name: file.name, isUnavailable: true)
        page.isVideo = true
        page.isUserSent = isUserSent
        pages.append(page)
      } else if let reference = file.movieReference { appendFile(reference, isUserSent: isUserSent) }
    }
    for item in items {
      switch item {
      case let .userImages(_, images): attachments(images, label: "Attached image")
      case let .userFiles(_, files):
        for file in files { transcriptFile(file, isUserSent: true) }
      case let .tool(_, call):
        if let file = call.fileReference { appendFile(file) }
        attachments(call.imageAttachments, label: "Tool image")
        for file in call.movies ?? [] { transcriptFile(file, isUserSent: false) }
      case let .assistantMarkdown(id, blocks, growing):
        let links = ImageLinkPolicy.plan(blocks, growing: growing == true)
        for block in blocks {
          switch block.kind {
          case let .files(files):
            for file in files { appendFile(file, occurrence: id) }
          case let .image(alt, source):
            // Under the key its row draws it by, short even for a `data:` URI.
            let named = MarkdownImageSource(source, server: server, directory: directory)
            if let reference = markdownImages.resolvedFile(for: named), isVisual(reference) {
              let file = ViewerFile(reference: reference, directory: directory, serverHome: serverHome, fallbackPaths: fallbackPaths)
              var page = Page(file: file, id: named.key)
              if reference.kind == .image { page.imageSource = .markdown(source, directory: directory) }
              append(page, file: reference)
            } else {
              var page = Page(id: named.key, image: client.cachedMarkdownImage(named.key), label: alt.isEmpty ? "Image" : alt)
              page.imageSource = .markdown(source, directory: directory)
              let isShown = named.origin != .unreadable && markdownImages.slot(for: named).shown.phase != .missing
              if isShown || isOpening(page) { pages.append(page) }
            }
          case let .mermaid(source):
            appendDiagram(source)
          case let .streamingMermaid(source) where nativeMermaid && growing != true:
            appendDiagram(source)
          default: break
          }
          for url in links[block.id] ?? [] {
            var page = Page(id: "image-link:\(id)|\(block.id)|\(url.absoluteString)", image: imageLinks.cached(url), label: url.lastPathComponent)
            page.imageSource = .link(url)
            pages.append(page)
          }
        }
      default: break
      }
    }
    return pages
  }
}

// MARK: - Pages

extension TranscriptImagePreview.Page {
  init(file: ViewerFile, id: String? = nil) {
    let reference = file.reference
    self.init(id: id ?? reference.zoomSourceID, image: nil, label: reference.name, name: reference.name)
    self.file = file
    detail = file.locationLabel
    isVideo = reference.kind == .video
  }
}

/// Page IDs by position. Every answer is checked against the pages, and the
/// positions are worked out again only when one is wrong: the pages' content
/// changes all the time, their order hardly ever.
final class PagePositions {
  private var positions: [String: Int] = [:]
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  func index(of id: String, in pages: [TranscriptImagePreview.Page]) -> Int? {
    if let known = positions[id], pages.indices.contains(known), pages[known].id == id { return known }
    positions = Dictionary(pages.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    return positions[id]
  }
}

nonisolated extension TranscriptImagePreview.Page: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.label == rhs.label
      && lhs.file == rhs.file && lhs.phase == rhs.phase && lhs.showsSource == rhs.showsSource
      && lhs.detail == rhs.detail
      && lhs.mediaHash == rhs.mediaHash
      && lhs.name == rhs.name
      && lhs.isUnavailable == rhs.isUnavailable
      && lhs.videoURL == rhs.videoURL && lhs.videoAssetID == rhs.videoAssetID && lhs.imageSource == rhs.imageSource
      && lhs.isVideo == rhs.isVideo
      && lhs.isRowSnapshot == rhs.isRowSnapshot && lhs.expectedEntityTag == rhs.expectedEntityTag
      && lhs.isUserSent == rhs.isUserSent && lhs.isBorrowedPlayback == rhs.isBorrowedPlayback
      && lhs.originalFailed == rhs.originalFailed
      && lhs.loadFailed == rhs.loadFailed
      && lhs.didFallbackFromStreaming == rhs.didFallbackFromStreaming
      && (lhs.original == nil) == (rhs.original == nil)
      // Identity, never pixels: encoding two images to compare them would
      // block the main actor. A new image is new pixels for the page to show.
      && (lhs.image === rhs.image || (lhs.image?.cgImage).map { $0 === rhs.image?.cgImage } == true)
  }

  /// A real file or attachment name to show at the top centre when controls
  /// are visible, or `nil` when `label` is a generic accessibility placeholder.
  var displayTitle: String? {
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      return name
    }
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    let placeholders: Set<String> = [
      "image",
      "photo",
      "attachment",
      "attached image",
      "tool image",
      "agent image preview",
      "diagram",
    ]
    if placeholders.contains(lower)
      || lower.hasPrefix("tool image ")
      || lower.hasPrefix("attached image ")
      || lower.hasPrefix("image ")
      || lower.hasPrefix("photo ")
      || lower.hasPrefix("attachment ")
      || lower.hasPrefix("diagram, ")
    {
      return nil
    }
    return trimmed
  }
}

nonisolated extension TranscriptImagePreview: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.pages == rhs.pages && lhs.server == rhs.server
  }
}

// MARK: - Originals

/// Cold image pages keep a description, not a task. The viewer resolves just
/// the selected page through the same clients as its row.
nonisolated enum SessionVisualImageSource: Equatable, Sendable {
  case markdown(String, directory: String?)
  case link(URL)
  case diagram(String, MermaidTheme)

  /// What the row shows can be read again larger. A diagram is drawn at full
  /// size to begin with.
  var hasOriginal: Bool { if case .diagram = self { false } else { true } }

  /// What the row shows.
  @MainActor
  func load(server: OpenCodeServer?) async -> UIImage? {
    switch self {
    case let .markdown(source, directory):
      guard let server else { return nil }
      @Dependency(\.openCodeClient) var client
      return await client.markdownImage(server, directory, source, OpenCodeMarkdownBlock.imageFile(source)?.target(in: directory))
    case let .link(url):
      @Dependency(\.imageLinkPreviewClient) var client
      return await client.load(url) { _ in }
    case let .diagram(source, theme):
      let scene = MermaidRenderer.activeWindowScene
      let scale = scene?.traitCollection.displayScale ?? 2
      let screen = scene?.screen.bounds.size ?? CGSize(width: 440, height: 956)
      @Dependency(\.experimentalFeatures) var experimentalFeatures
      if experimentalFeatures(.nativeMermaid),
         let nativeImage = await NativeMermaidCache.viewerImage(source: source, theme: theme, scale: scale, screen: screen) {
        return nativeImage
      }
      return try? await MermaidRenderer.shared.viewerImage(source: source, theme: theme, scale: scale, screen: screen)
    }
  }

  /// The full image, with its bytes for Save to Photos.
  @MainActor
  func loadOriginal(server: OpenCodeServer?) async -> MediaPageOriginal? {
    let loaded: (image: UIImage, data: Data?)?
    switch self {
    case let .markdown(source, directory):
      guard let server else { return nil }
      loaded = await OpenCodeClient.requestMarkdownImageOriginal(
        server, directory: directory, source: source, fallback: OpenCodeMarkdownBlock.imageFile(source)?.target(in: directory)
      )
    case let .link(url):
      @Dependency(\.imageLinkPreviewClient) var client
      loaded = await client.loadOriginal(url)
    case .diagram:
      loaded = nil
    }
    return loaded.map { MediaPageOriginal(image: $0.image, data: $0.data) }
  }
}

/// A page's full image, at most `ImageDownsampling.viewerMaxPixels` on
/// screen, and the bytes it was decoded from.
nonisolated struct MediaPageOriginal: Equatable, Sendable {
  let image: UIImage
  var data: Data?

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.image === rhs.image && lhs.data?.count == rhs.data?.count }
}

/// Reads and decodes full images for the viewer, never on the main actor, and
/// finds what Save to Photos should be given.
nonisolated enum MediaOriginals {
  /// More than this and a decoded original would push out everything else in
  /// the cache the transcript shares.
  private static let maxCachedBytes = 16 * 1024 * 1024

  // MARK: Attachments

  /// An attachment's own bytes, or its `media:` blob's when it has none.
  @concurrent
  static func bytes(_ data: Data, mediaHash: String?, server: OpenCodeServer?) async -> Data? {
    if !data.isEmpty { return data }
    guard let mediaHash else { return nil }
    @Dependency(\.mediaReferenceClient) var client
    if let cached = client.cachedData(mediaHash) { return cached }
    guard let server, case let .loaded(loaded) = await client.load(server, hash: mediaHash) else { return nil }
    return loaded
  }

  @concurrent
  static func image(_ data: Data, mediaHash: String?, server: OpenCodeServer?) async -> UIImage? {
    guard let bytes = await bytes(data, mediaHash: mediaHash, server: server), !Task.isCancelled else { return nil }
    return ImageDownsampling.viewerImage(data: bytes)
  }

  @concurrent
  static func cachedBlob(
    id: String, mediaHash: String, references: MediaReferenceClient, cache: DecodedImageCache
  ) async -> (found: Bool, image: UIImage?) {
    guard !Task.isCancelled, let data = references.cachedData(mediaHash) else { return (false, nil) }
    return (true, await blob(id: id, data: data, mediaHash: mediaHash, cache: cache))
  }

  @concurrent
  static func blob(id: String, data: Data, mediaHash: String?, cache: DecodedImageCache) async -> UIImage? {
    let key = CachedImage.cacheKey(id: id, mediaHash: mediaHash)
    if let hit = cache.image(forKey: key) { return hit }
    guard !Task.isCancelled, let image = ImageDownsampling.viewerImage(data: data) else { return nil }
    if DecodedImageCache.pixelBytes(image) <= maxCachedBytes { cache.insert(image, forKey: key) }
    return image
  }

  // MARK: Files

  /// `file` in full, only in the version `entityTag` names: an agent writes
  /// over its renders in place, and what was tapped is what stays up.
  @concurrent
  static func file(_ file: ViewerFile, entityTag: String, server: OpenCodeServer) async -> MediaPageOriginal? {
    guard let url = await fileURL(file, entityTag: entityTag, server: server), !Task.isCancelled else { return nil }
    return ImageDownsampling.viewerImage(contentsOf: url).map { MediaPageOriginal(image: $0) }
  }

  /// That version on disk, downloaded unless it's there already.
  @concurrent
  static func fileURL(_ file: ViewerFile, entityTag: String, server: OpenCodeServer) async -> URL? {
    if let copy = file.downloadedCopy(server: server), isVersion(copy, entityTag) { return copy }
    guard let target = file.target, let request = server.fileReadRequest(target) else { return nil }
    do {
      // Two bytes say whether it's worth the rest.
      let found = try await AgentFileLoader.probe(request, server: server).entityTag
      guard found.map(strong) == strong(entityTag) else { return nil }
      let url = try await file.download(server: server) { _, _ in }
      return isVersion(url, entityTag) ? url : nil
    } catch {
      return nil // Logged where it failed; the preview stays.
    }
  }

  /// Whether the copy at `url` was downloaded under `entityTag`.
  private static func isVersion(_ url: URL, _ entityTag: String) -> Bool {
    guard let data = try? Data(contentsOf: url.appendingPathExtension("validators")),
          let tag = try? JSONDecoder().decode(AgentFileLoader.Validators.self, from: data).entityTag
    else { return false }
    return strong(tag) == strong(entityTag)
  }

  /// A proxy that compresses marks a tag weak; it still names one version.
  private static func strong(_ tag: String) -> String {
    tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag
  }

  // MARK: Save to Photos

  /// Gives Photos the original file or bytes, whatever is on screen. A format
  /// it won't take, and an image with no original, go as the picture shown.
  @MainActor
  static func savePhoto(
    _ page: TranscriptImagePreview.Page, shown: UIImage, server: OpenCodeServer?, to export: MediaExportClient
  ) async throws {
    do {
      if case let .ready(.image, url?) = page.phase, page.isFilePage { return try await export.savePhotoFile(url) }
      if let data = await photoData(page, server: server) { return try await export.savePhotoData(data, page.name) }
      if page.isRowSnapshot, let file = page.file, let tag = page.expectedEntityTag, let server,
         let url = await fileURL(file, entityTag: tag, server: server) {
        return try await export.savePhotoFile(url)
      }
    } catch MediaSaveError.failed {
      AppLog.app.notice("Save to Photos: retrying with decoded pixels")
    }
    try Task.checkCancellation()
    try await export.savePhotoImage(shown)
  }

  @MainActor
  private static func photoData(_ page: TranscriptImagePreview.Page, server: OpenCodeServer?) async -> Data? {
    if let data = page.originalData { return data }
    if let source = page.imageSource, source.hasOriginal, !page.showsOriginal { return await source.loadOriginal(server: server)?.data }
    let inline = page.original.flatMap { $0.isEmpty ? nil : $0 } ?? page.reloadBytes ?? Data()
    return await bytes(inline, mediaHash: page.mediaHash, server: server)
  }

  /// A video as a file on this device.
  struct Movie: Equatable, Sendable {
    let url: URL
    /// Made for this save, and deleted once nothing holds it.
    var exported: SharedMovie?
  }

  enum MovieStep: Sendable {
    case downloading(Double?)
    case ready(Movie)
  }

  @MainActor
  static func localMovie(_ page: TranscriptImagePreview.Page) -> URL? {
    if case let .ready(_, url?) = page.phase { return url }
    return page.videoURL
  }

  /// The file to save, downloaded or exported if it isn't one yet. Playback
  /// carries on from its own reads.
  @MainActor
  static func movie(_ page: TranscriptImagePreview.Page, server: OpenCodeServer?) -> AsyncThrowingStream<MovieStep, any Error> {
    let (stream, continuation) = AsyncThrowingStream.makeStream(of: MovieStep.self)
    let local = localMovie(page), file = page.file, item = page.playback?.player.currentItem
    let work = Task { @MainActor in
      do {
        if let local {
          continuation.yield(.ready(Movie(url: local)))
        } else if let file, let server {
          let size = file.reference.movieBlob?.byteCount
          let url = try await file.download(server: server, maxBytes: nil) { received, expected in
            let total = expected ?? size
            continuation.yield(.downloading(total.map { Double(received) / Double(max($0, 1)) }))
          }
          continuation.yield(.ready(Movie(url: url)))
        } else if let item {
          let movie = try await SharedMovie.export(item)
          continuation.yield(.ready(Movie(url: movie.url, exported: movie)))
        } else {
          throw MediaSaveError.failed
        }
        continuation.finish()
      } catch {
        continuation.finish(throwing: error)
      }
    }
    continuation.onTermination = { _ in work.cancel() }
    return stream
  }
}
