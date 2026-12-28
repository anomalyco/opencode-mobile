import Dependencies
import Foundation
import UIKit

/// How a view asks for a smaller copy.
nonisolated struct MediaPreviewRequest: Sendable {
  /// The reader opened or tapped something to see it. Otherwise it waits on a slow link.
  var isRequested = true
  /// Nil: what `maxLongEdge` needs.
  var size: MediaPreviewSize?
  var onEvent: @Sendable (MediaPreviewLoader.Event) -> Void = { _ in }
}

nonisolated extension MediaReferenceResolver {
  /// With Compact Image Previews (experimental) what is shown is a smaller copy, and the original comes when it's asked for.
  static func usesPreviews(_ hash: String?, server: OpenCodeServer?) -> Bool {
    @Dependency(\.experimentalFeatures) var experimentalFeatures
    guard server != nil, let hash, OpenCodeMediaReference.isValidHash(hash) else { return false }
    return experimentalFeatures(.compactImagePreviews)
  }

  /// Then a tile loads once it's near the screen, and stops when it leaves. What the reader sees goes first.
  static func isTurn(of attachment: OpenCodeImageAttachment, at place: MediaTilePlace, server: OpenCodeServer?) async -> Bool {
    guard usesPreviews(attachment.mediaHash, server: server) else { return true }
    // The rest queues a moment later.
    if place == .near { try? await Task.sleep(for: .milliseconds(50)) }
    return place != .away && !Task.isCancelled
  }

  /// Decodes a smaller copy at the original's point size. Its scale stays under 1, which says that there is an original.
  @concurrent
  private static func decodePreview(
    _ data: Data, id: String, hash: String, size: CGSize?, maxLongEdge: Int, isKept: Bool = true
  ) async -> UIImage? {
    @Dependency(\.transcriptImageCache) var cache
    let clamp = thumbnailClampLongEdge(for: maxLongEdge)
    return await cache.decodeLimiter.withSlot {
      guard let image = ImageDownsampling.thumbnail(data, maxLongEdge: maxLongEdge, clampLongEdge: clamp), let pixels = image.cgImage
      else { return nil }
      let long = size.map { max($0.width, $0.height) } ?? 0
      let scale = long > 0 ? CGFloat(max(pixels.width, pixels.height)) / long : image.scale
      let preview = UIImage(cgImage: pixels, scale: min(scale, 0.999), orientation: .up)
      noteInk(of: preview, id: id, mediaHash: hash)
      if isKept { cache.insert(preview, forKey: thumbnailCacheKey(id: id, mediaHash: hash, maxLongEdge: maxLongEdge)) }
      return preview
    }
  }

  /// Nil when the original has to be loaded as without Compact Image Previews.
  static func loadPreview(
    server: OpenCodeServer, hash: String, attachment: OpenCodeImageAttachment, maxLongEdge: Int, request: MediaPreviewRequest
  ) async -> Result<UIImage, MediaAttachmentFailure>? {
    @Dependency(\.mediaReferenceClient) var client
    @Dependency(\.mediaPreviews) var previews
    if let width = attachment.pixelWidth, let height = attachment.pixelHeight { client.noteSize(hash, CGSize(width: width, height: height)) }
    if let data = await client.stored(hash) {
      return await decodeThumbnail(id: attachment.id, data: data, mediaHash: hash, maxLongEdge: maxLongEdge).map(Result.success) ?? .failure(.failed)
    }
    let size = client.cachedSize(hash)
    let wanted = request.size ?? .fitting(maxLongEdge: maxLongEdge, aspect: size.map { $0.width / $0.height })
    let answer = await previews.load(server: server, hash: hash, size: wanted, isRequested: request.isRequested, onEvent: request.onEvent)
    switch answer {
    case let .loaded(data):
      return await decodePreview(data, id: attachment.id, hash: hash, size: size, maxLongEdge: maxLongEdge).map(Result.success) ?? .failure(.failed)
    case .original: return nil
    case .noPreviews, .onlyOriginal:
      // It can be of any size, so on a link that holds images back it waits for a tap.
      if request.isRequested { return nil }
      return await previews.holdsImages(for: server) ? .failure(.needsTap) : nil
    case .gone:
      await client.forget(server, hash)
      return .failure(.unavailable)
    case .failed: return .failure(.failed)
    }
  }

  /// For a filmstrip cell: from the original if it's here, else the smallest copy. Downloads an original only when
  /// the server says it is as small as `320w`, or on a server without copies while the link isn't holding images.
  static func filmstripThumbnail(id: String, mediaHash: String?, server: OpenCodeServer?) async -> UIImage? {
    guard let server, let mediaHash, usesPreviews(mediaHash, server: server) else { return nil }
    @Dependency(\.mediaReferenceClient) var client
    @Dependency(\.mediaPreviews) var previews
    let maxLongEdge = MediaFilmstripMath.thumbnailMaxLongEdge
    if let data = await client.stored(mediaHash) {
      return await decodeThumbnail(id: id, data: data, mediaHash: mediaHash, maxLongEdge: maxLongEdge)
    }
    switch await previews.load(server: server, hash: mediaHash, size: .small, isRequested: false) {
    case let .loaded(data):
      return await decodePreview(data, id: id, hash: mediaHash, size: client.cachedSize(mediaHash), maxLongEdge: maxLongEdge)
    case .original:
      guard case let .loaded(data) = await loadData(server: server, hash: mediaHash) else { return nil }
      return await decodeThumbnail(id: id, data: data, mediaHash: mediaHash, maxLongEdge: maxLongEdge)
    case .noPreviews:
      guard !(await previews.holdsImages(for: server)),
            case let .loaded(data) = await loadData(server: server, hash: mediaHash) else { return nil }
      return await decodeThumbnail(id: id, data: data, mediaHash: mediaHash, maxLongEdge: maxLongEdge)
    case .gone:
      await client.forget(server, mediaHash)
      return nil
    case .onlyOriginal, .failed:
      return nil
    }
  }

  /// What the viewer shows until the original is here: the largest copy.
  static func viewerPreview(server: OpenCodeServer, hash: String, id: String) async -> UIImage? {
    @Dependency(\.mediaReferenceClient) var client
    @Dependency(\.mediaPreviews) var previews
    guard await client.stored(hash) == nil,
          case let .loaded(data) = await previews.load(server: server, hash: hash, size: .large, isRequested: true) else { return nil }
    return await decodePreview(data, id: id, hash: hash, size: client.cachedSize(hash), maxLongEdge: 5120, isKept: false)
  }

  /// Whether `page` shows a smaller copy whose original is still to come.
  static func showsCopy(_ page: TranscriptImagePreview.Page, server: OpenCodeServer?) -> Bool {
    page.original != nil && usesPreviews(page.mediaHash, server: server)
  }

  /// What leaves the app for an image on screen as `shown`: with Compact Image Previews its original, decoded. A smaller
  /// copy isn't what was asked for, so nil when there is no original.
  static func exported(_ data: Data = Data(), mediaHash: String?, shown: UIImage, server: OpenCodeServer?) async -> UIImage? {
    guard usesPreviews(mediaHash, server: server) else { return shown }
    return await MediaOriginals.image(data, mediaHash: mediaHash, server: server)
  }
}

nonisolated extension MediaReferenceLoader {
  static func remove(_ file: URL) {
    do {
      try FileManager.default.removeItem(at: file)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch {
      AppLog.network.error("Media refs: couldn’t remove a file (\((error as NSError).code))")
    }
  }
}
