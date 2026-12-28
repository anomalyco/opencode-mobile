import Dependencies
import SwiftUI
import UIKit

nonisolated enum MediaAttachmentFailure: Error, Equatable, Sendable {
  case unavailable
  case failed
  /// Only the original would do, and nobody asked for it.
  case needsTap
}

/// Shown when a `media:<hash>` reference answers 404 or arrives as the
/// server's `[media unavailable: <name> (<mime>)]` placeholder.
struct MediaAttachmentUnavailableView: View {
  var name: String?
  var compact = false
  var onRetry: (() -> Void)? = nil
  var isTransientFailure = false

  private var displayTitle: String {
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      return name
    }
    return "Image"
  }

  private var subtitle: String {
    isTransientFailure ? "Couldn’t load image" : "Media unavailable"
  }

  var body: some View {
    if compact {
      ZStack {
        Color(.secondarySystemBackground)
        Image(systemName: "photo.badge.exclamationmark")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(displayTitle)
      .accessibilityValue(subtitle)
      .accessibilityIdentifier("media-unavailable")
    } else {
      let content = VStack(spacing: 6) {
        Image(systemName: isTransientFailure ? "arrow.clockwise" : "photo.badge.exclamationmark")
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(displayTitle)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(subtitle)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(10)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.secondarySystemBackground))
      if let onRetry, isTransientFailure {
        Button(action: onRetry) { content }
          .buttonStyle(.plain)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityHint("Tries again")
          .accessibilityIdentifier("media-unavailable")
      } else {
        content
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityIdentifier("media-unavailable")
      }
    }
  }
}

/// Renders one image attachment in a user message strip: inline bytes, a
/// `media:<hash>` reference loaded through `MediaReferenceClient`, or a
/// clear unavailable state on 404 / `[media unavailable: ...]`.
struct UserImageAttachmentTile: View {
  let messageID: String
  let images: [OpenCodeImageAttachment]
  let attachment: OpenCodeImageAttachment
  let index: Int
  let side: CGFloat
  let corners: UserSurfaceCorners
  let isPending: Bool
  let isZoomHidden: Bool
  let onPreviewImage: (TranscriptImagePreview) -> Void

  @Environment(\.transcriptDragContext) private var dragContext
  @Environment(\.displayScale) private var displayScale
  @State private var loadedImage: UIImage?
  @State private var retryState = MediaAttachmentRetryState()
  @State private var place = MediaTilePlace.away

  private var usesPreviews: Bool { MediaReferenceResolver.usesPreviews(attachment.mediaHash, server: dragContext.server) }
  private var previewSize: MediaPreviewSize {
    .filling(squarePoints: side, scale: displayScale, aspect: attachment.aspectRatio)
  }

  /// Never decoded here: the task below does that, off the main thread.
  private var resolvedImage: UIImage? {
    loadedImage ?? MediaReferenceResolver.cachedThumbnail(for: attachment)
  }

  private var isUnavailable: Bool {
    attachment.isUnavailable
      || retryState.failure == .unavailable
      || MediaReferenceResolver.isUnavailable(attachment, server: dragContext.server)
  }

  var body: some View {
    let shape = corners.shape(radius: TranscriptMetrics.cardCornerRadius)
    if let image = resolvedImage, !isUnavailable {
      let dragData = MediaReferenceResolver.resolvedData(for: attachment)
      Button(action: open) {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
          .frame(width: side, height: side)
          .background { InlineImageBacking() }
          // A white screenshot still has an edge on a white page.
          .inlineImageEdge(shape)
          .opacity(isZoomHidden ? 0 : 1) // tap-target: ok full-screen media zooms out of this image; it's back when the viewer closes
          .mediaZoomSource(id: attachment.id, cornerRadius: TranscriptMetrics.cardCornerRadius)
          .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
      }
      .buttonStyle(.plain)
      .disabled(isPending)
      .transcriptDragSource(
        isPending ? nil : .attachment(attachment, data: dragData, name: attachment.name ?? "image-\(index + 1)", server: dragContext.server),
        cornerRadius: TranscriptMetrics.cardCornerRadius
      )
      .accessibilityLabel(images.count == 1 ? "Open attached image" : "Open attached image \(index + 1) of \(images.count)")
      .task(id: loadID) {
        // Kept while it's shown, so the caches letting go never blanks it.
        if loadedImage == nil { loadedImage = image }
      }
      .onDisappear { loadedImage = nil }
    } else if isUnavailable {
      MediaAttachmentUnavailableView(name: attachment.name)
        .frame(width: side, height: side)
        .clipShape(shape)
        .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
    } else if retryState.isTransientFailure {
      MediaAttachmentUnavailableView(name: attachment.name, onRetry: { retryState.retry() }, isTransientFailure: true)
        .frame(width: side, height: side)
        .clipShape(shape)
        .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
    } else {
      Group {
        if usesPreviews {
          Button { retryState.request() } label: {
            MediaLoadingPlaceholder(attachment: attachment, load: retryState, size: previewSize) { place = $0 }
          }
          // Not dimmed while it can't be tapped.
          .buttonStyle(ComposerPhotoViewer.TileButtonStyle())
          .allowsHitTesting(retryState.isHeld)
          .disabled(!retryState.isHeld)
          .accessibilityLabel(
            retryState.isHeld ? MediaLoadingPlaceholder.title(attachment, retryState, size: previewSize) : "Loading image")
          .accessibilityIdentifier(retryState.isHeld ? "media-load" : "media-loading")
        } else {
          ZStack {
            InlineImageBacking()
            AgentImageWaiting()
          }
        }
      }
      .frame(width: side, height: side)
      .inlineImageEdge(shape)
      .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
      .task(id: "\(loadID)|\(place)") {
        guard await MediaReferenceResolver.isTurn(of: attachment, at: place, server: dragContext.server) else { return }
        retryState.beginLoad()
        let result = await MediaReferenceResolver.loadImage(
          server: dragContext.server, attachment: attachment,
          preview: MediaPreviewRequest(isRequested: retryState.isRequested, size: previewSize) { event in
            Task { @MainActor in retryState.receive(event) }
          }
        )
        guard !Task.isCancelled else { return }
        switch result {
        case let .success(image):
          loadedImage = image
        case let .failure(reason):
          retryState.failure = reason
        }
      }
    }
  }

  private var loadID: String {
    "\(dragContext.server?.persistenceID ?? "")|\(attachment.mediaHash ?? attachment.id)#\(retryState.attempt)"
  }

  private func open() {
    guard let preview = TranscriptImagePreview(
      attachments: images, selectedID: attachment.id, label: "Attached image", server: dragContext.server
    ) else { return }
    onPreviewImage(preview)
  }
}

/// One tile in `ToolImageMosaic`, supporting inline bytes, `media:<hash>`
/// references, unavailable placeholders, and an optional `+N` overflow badge.
/// Never decompresses image bytes synchronously in `body`. Its picture fills
/// it edge to edge: a tile takes the picture's own shape.
struct ToolImageMosaicTile: View {
  let attachment: OpenCodeImageAttachment
  let initialImage: UIImage?
  let index: Int
  let total: Int
  var maxLongEdge: Int = ImageDownsampling.thumbnailLongEdge
  var overflowCount: Int = 0
  var mediaIDs: [String]? = nil
  var cornerRadius: CGFloat = JustifiedImageRows.cornerRadius
  /// The corners on the group's own edge; the others are small.
  var corners: CACornerMask = .all
  let onPreview: (String) -> Void
  /// The loaded image's size, for the mosaic to lay out its shape.
  var onLoad: (CGSize) -> Void = { _ in }
  /// The server no longer has it.
  var onMissing: () -> Void = {}

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedImage: UIImage?
  @State private var retryState = MediaAttachmentRetryState()
  @State private var place = MediaTilePlace.away

  private var usesPreviews: Bool { MediaReferenceResolver.usesPreviews(attachment.mediaHash, server: dragContext.server) }

  private var resolvedImage: UIImage? {
    loadedImage ?? initialImage ?? MediaReferenceResolver.cachedThumbnail(for: attachment, maxLongEdge: maxLongEdge)
  }

  private var previewSize: MediaPreviewSize { .fitting(maxLongEdge: maxLongEdge, aspect: attachment.aspectRatio) }

  /// The load task's identity. It includes whether the image is shown and the
  /// decode size bucket, so the task runs again when a memory warning empties
  /// the caches under a tile shown warm, not only for a new hash or a retry.
  nonisolated static func loadKey(
    server: OpenCodeServer?,
    hash: String?,
    attempt: Int,
    hasImage: Bool,
    id: String = "",
    maxLongEdge: Int = ImageDownsampling.thumbnailLongEdge
  ) -> String {
    "\(server?.persistenceID ?? "")|\(hash ?? id)|\(maxLongEdge)#\(attempt)|\(hasImage)"
  }

  nonisolated static func accessibilityLabel(index: Int, total: Int, overflowCount: Int) -> String {
    if overflowCount > 0 {
      return overflowCount == 1 ? "Show 1 more image" : "Show \(overflowCount) more images"
    }
    return "Open tool image \(index + 1) of \(total)"
  }

  private var shape: UnevenRoundedRectangle {
    corners.tileShape(outer: cornerRadius, inner: min(cornerRadius, AgentImageTunables.innerRadius.value))
  }

  private var name: String { attachment.name ?? "tool-image-\(index + 1)" }

  private var isUnavailable: Bool {
    attachment.isUnavailable
      || retryState.failure == .unavailable
      || MediaReferenceResolver.isUnavailable(attachment, server: dragContext.server)
  }

  var body: some View {
    let resolved = resolvedImage
    let label = Self.accessibilityLabel(index: index, total: total, overflowCount: overflowCount)
    if isUnavailable {
      unavailableTile(isTransientFailure: false, label: label)
    } else if retryState.isTransientFailure, resolved == nil {
      unavailableTile(isTransientFailure: true, label: label)
    } else {
      let dragData = MediaReferenceResolver.resolvedData(for: attachment)
      let tileIDs = mediaIDs ?? [attachment.id]
      // SwiftUI starts `.task` outside the dependencies this body is drawn
      // with (a test's or preview's `withDependencies`), so carry them in.
      let dependencies = withEscapedDependencies { $0 }
      let isHeld = resolved == nil && retryState.isHeld && overflowCount == 0
      Button {
        if isHeld { retryState.request() } else { onPreview(attachment.id) }
      } label: {
        ZStack {
          InlineImageBacking(hasDarkInk: resolved != nil && MediaReferenceResolver.hasDarkInk(attachment))
          if let image = resolved {
            MediaThumbnail(image: image, ids: tileIDs, fits: false, cornerRadius: cornerRadius, corners: corners)
          } else if usesPreviews {
            MediaLoadingPlaceholder(attachment: attachment, load: overflowCount > 0 ? .init() : retryState, size: previewSize) { place = $0 }
          } else {
            AgentImageWaiting()
          }
          if overflowCount > 0 { ImageOverflowCount(count: overflowCount) }
        }
        .background {
          if resolved == nil { Color.clear.mediaZoomSource(id: attachment.id, cornerRadius: cornerRadius) }
        }
        .inlineImageEdge(shape)
      }
      .buttonStyle(.plain)
      .transcriptDragSource(
        overflowCount > 0
          ? nil
          : resolved == nil && dragData == nil
            ? nil : .attachment(attachment, data: dragData, name: name, server: dragContext.server),
        cornerRadius: cornerRadius
      )
      .inlineImageMenu(
        outline: shape, image: overflowCount > 0 ? nil : resolved, name: name,
        source: attachment.mediaHash.map(OpenCodeMediaReference.uri(forHash:)), open: { onPreview(attachment.id) }
      )
      .accessibilityLabel(isHeld ? MediaLoadingPlaceholder.title(attachment, retryState, size: previewSize) : label)
      .onDisappear { loadedImage = nil }
      .task(id: Self.loadKey(
        server: dragContext.server,
        hash: attachment.mediaHash,
        attempt: retryState.attempt,
        hasImage: resolved != nil,
        id: attachment.id,
        maxLongEdge: maxLongEdge
      ) + (resolved == nil ? "|\(place)" : "")) {
        await dependencies.yield {
          guard attachment.mediaHash != nil || !attachment.data.isEmpty else { return }
          // Shown warm: the mosaic keeps the shape for when the caches are emptied.
          if let image = resolved {
            onLoad(MediaReferenceResolver.headerPixelSize(for: attachment) ?? image.size)
            return
          }
          guard !Task.isCancelled, await MediaReferenceResolver.isTurn(of: attachment, at: place, server: dragContext.server) else { return }
          retryState.beginLoad()
          switch await MediaReferenceResolver.loadImage(
            server: dragContext.server,
            attachment: attachment,
            maxLongEdge: maxLongEdge,
            preview: MediaPreviewRequest(isRequested: retryState.isRequested, size: previewSize) { event in
              Task { @MainActor in retryState.receive(event) }
            }
          ) {
          case let .success(image):
            guard !Task.isCancelled else { return }
            loadedImage = image
            onLoad(MediaReferenceResolver.headerPixelSize(for: attachment) ?? image.size)
          case let .failure(reason):
            guard !Task.isCancelled else { return }
            retryState.failure = reason
            if reason == .unavailable { onMissing() }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func unavailableTile(isTransientFailure: Bool, label: String) -> some View {
    if overflowCount > 0 {
      Button { onPreview(attachment.id) } label: {
        ZStack {
          MediaAttachmentUnavailableView(name: attachment.name, isTransientFailure: isTransientFailure)
          ImageOverflowCount(count: overflowCount)
        }
        .inlineImageEdge(shape)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(label)
    } else {
      MediaAttachmentUnavailableView(
        name: attachment.name,
        onRetry: isTransientFailure ? { retryState.retry() } : nil,
        isTransientFailure: isTransientFailure
      )
      .inlineImageEdge(shape)
    }
  }
}

/// Non-image `media:<hash>` or unavailable file chip in `TranscriptFileChips`.
struct TranscriptMediaFileChip: View {
  let file: OpenCodeTranscriptFile
  let corners: UserSurfaceCorners
  var onOpen: ((AgentFileReference) -> Void)? = nil

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedText: (text: String, summary: PastedTextSummary)?
  @State private var unavailable = false

  private var isUnavailable: Bool {
    file.isUnavailable || unavailable || MediaReferenceResolver.isUnavailable(file: file, server: dragContext.server)
  }

  var body: some View {
    if let loaded = loadedText {
      PastedTextCard(text: loaded.text, summary: loaded.summary, id: "pasted-\(file.id)", corners: corners)
    } else {
      let symbol = isUnavailable ? "exclamationmark.triangle" : file.symbolName
      let label = isUnavailable ? "Media unavailable" : file.typeLabel
      // As in `ToolImageMosaicTile`: the task runs with this body's dependencies.
      let dependencies = withEscapedDependencies { $0 }
      let card = FileAttachmentCard(name: file.name, symbolName: symbol) {
        Text(label)
      }
      .background(Color(.secondarySystemBackground), in: corners.shape(radius: TranscriptMetrics.cardCornerRadius))
      Group {
        if !isUnavailable, let reference = file.movieReference, let onOpen {
          Button { onOpen(reference) } label: {
            card.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: TranscriptMetrics.cardCornerRadius)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens the file")
        } else {
          card.accessibilityElement(children: .ignore)
        }
      }
      .accessibilityLabel("Attached file \(file.name)")
      .accessibilityValue(label)
      .accessibilityIdentifier(isUnavailable ? "media-unavailable" : "attached-file-\(file.name)")
      .task(id: "\(dragContext.server?.persistenceID ?? "")|\(file.mediaHash ?? "")") {
        await dependencies.yield {
          guard !file.isUnavailable, let hash = file.mediaHash else { return }
          // Only plain text shows its bytes; any other file only asks whether
          // the server still has it, so a PDF's megabytes never download.
          guard PastedText.isText(mime: file.mime) else {
            guard let server = dragContext.server else { return }
            if await MediaReferenceResolver.probe(server: server, hash: hash) == .unavailable { unavailable = true }
            return
          }
          if let data = MediaReferenceResolver.cachedData(hash) {
            await showText(data)
            return
          }
          guard let server = dragContext.server else { return }
          switch await MediaReferenceResolver.loadData(server: server, hash: hash) {
          case let .loaded(data):
            await showText(data)
          case .unavailable:
            unavailable = true
          case .failed:
            break
          }
        }
      }
    }
  }

  private func showText(_ data: Data) async {
    guard let loaded = await MediaReferenceResolver.pastedText(mime: file.mime, data: data), !Task.isCancelled else { return }
    loadedText = loaded
  }
}
