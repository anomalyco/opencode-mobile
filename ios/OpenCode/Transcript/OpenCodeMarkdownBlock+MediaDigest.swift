import Foundation
import Synchronization

nonisolated extension OpenCodeMarkdownBlock {
  /// A longer source goes by its digest in cache keys.
  static let longestPlainImageSource = 256

  /// Whether an image's source holds the picture itself (`data:image/…`).
  static func isImageData(_ source: String) -> Bool {
    source.utf8.starts(with: "data:".utf8)
  }

  /// What an image's source is called in cache keys and media IDs: itself, or
  /// a short digest for a `data:` URL (often megabytes) and other long ones.
  /// Worked out once per source, then found again without reading it all.
  static func imageSourceKey(_ source: String) -> String {
    guard isImageData(source) || source.utf8.count > longestPlainImageSource else { return source }
    return imageDigests.digest(of: source)
  }

  /// The file an image's source names on the server or a paired machine; nil
  /// for a web address and for a picture in the source itself.
  /// Worked out once per source: rows ask while they draw.
  static func imageFile(_ source: String) -> AgentFileReference? {
    guard !isImageData(source) else { return nil }
    if let known = imageFiles.withLock({ $0.value(forKey: source) }) { return known }
    let sandbox = "sandbox:"
    let file = AgentFileReference.fromLink(source.hasPrefix(sandbox) ? String(source.dropFirst(sandbox.count)) : source)
    imageFiles.withLock { files in
      files.set(file, forKey: source)
      while files.count > maxImageFiles { files.removeOldest() }
    }
    return file
  }

  /// Drops auto-extracted image entries from `.files` blocks when the same
  /// reply already embeds that image explicitly with `![alt](path)`, so one
  /// picture isn't drawn twice (e.g. a `[sheet](/path)` link above `![](/path)`).
  /// Returns the filtered blocks (with sequential IDs) and how many leading
  /// blocks within `0..<committedCount` were removed.
  static func droppingEmbeddedFileDuplicates(
    _ blocks: [OpenCodeMarkdownBlock],
    committedCount: Int = 0
  ) -> (blocks: [OpenCodeMarkdownBlock], droppedCommitted: Int) {
    var hasFiles = false
    var embedded = Set<String>()
    for block in blocks {
      switch block.kind {
      case .files:
        hasFiles = true
      case let .image(_, source):
        if let file = imageFile(source), file.kind == .image {
          embedded.insert(file.path)
          if let clean = AgentFileReference.normalized(file.path) { embedded.insert(clean) }
        }
      default:
        break
      }
    }
    guard hasFiles, !embedded.isEmpty else { return (blocks, 0) }
    var changed = false
    var droppedCommitted = 0
    var result: [OpenCodeMarkdownBlock] = []
    result.reserveCapacity(blocks.count)
    for (index, block) in blocks.enumerated() {
      if case let .files(files) = block.kind {
        let kept = files.filter { file in
          guard file.kind == .image else { return true }
          if embedded.contains(file.path) { return false }
          if let clean = AgentFileReference.normalized(file.path), embedded.contains(clean) { return false }
          return true
        }
        if kept.count != files.count {
          changed = true
          if kept.isEmpty {
            if index < committedCount { droppedCommitted += 1 }
            continue
          }
          result.append(OpenCodeMarkdownBlock(id: result.count, kind: .files(kept)))
          continue
        }
      }
      result.append(changed ? OpenCodeMarkdownBlock(id: result.count, kind: block.kind) : block)
    }
    return changed ? (result, droppedCommitted) : (blocks, 0)
  }

  private static let maxImageFiles = 1_024
  private static let imageFiles = Mutex(RecencyMap<String, AgentFileReference?>())
  private static let imageDigests = ImageSourceDigests()
}

/// Digests of long sources. A source is found by its length and its ends, then
/// compared whole, which costs nothing for the same string: a transcript's
/// blocks keep handing over the very string they were parsed into.
private nonisolated final class ImageSourceDigests: Sendable {
  static let maxEntries = 64
  /// The sources are the blocks' own strings; this bounds how much stays once
  /// their session is gone.
  static let maxBytes = 8 * 1024 * 1024

  private struct Outline: Hashable {
    let count: Int
    let head: [UInt8]
    let tail: [UInt8]

    init(_ source: String) {
      count = source.utf8.count
      head = Array(source.utf8.prefix(48))
      tail = Array(source.utf8.suffix(48))
    }
  }

  private struct State {
    var entries = RecencyMap<Outline, (source: String, digest: String)>()
    var bytes = 0

    mutating func insert(_ digest: String, source: String, outline: Outline) {
      bytes += outline.count
      if entries.set((source, digest), forKey: outline) != nil { bytes -= outline.count }
      // The newest stays whatever its size: it's the one being drawn.
      while entries.count > 1, entries.count > ImageSourceDigests.maxEntries || bytes > ImageSourceDigests.maxBytes,
            let oldest = entries.removeOldest() {
        bytes -= oldest.key.count
      }
    }
  }

  private let state = Mutex(State())

  func digest(of source: String) -> String {
    let outline = Outline(source)
    if let known = state.withLock({ $0.entries.value(forKey: outline) }), known.source == source { return known.digest }
    let digest = DecodedImageCache.digestKey(source)
    state.withLock { $0.insert(digest, source: source, outline: outline) }
    return digest
  }
}
