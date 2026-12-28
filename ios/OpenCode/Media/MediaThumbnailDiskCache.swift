import CryptoKit
import Dependencies
import Foundation
import ImageIO
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Downsampled copies of images and video posters in Caches, so one that left
/// memory comes back without the network. The key carries the source's ETag:
/// a file overwritten in place never answers with its old picture.
///
/// Each file is a 32-byte header (the image's point size and orientation, as
/// a thumbnail has fewer pixels than points) followed by a JPEG, or a PNG when
/// some of it is transparent. Least recently used files go first.
nonisolated final class MediaThumbnailDiskCache: Sendable {
  static let maxBytes = 128 * 1024 * 1024
  /// A read counts as a use on disk at most this often: writing the date on
  /// every scroll past an image would cost more than it's worth.
  static let useInterval: TimeInterval = 60 * 60
  private static let fileExtension = "thumb"

  fileprivate static let shared = MediaThumbnailDiskCache(
    directory: LabTranscriptDiskCache.isDisabled ? nil
      : URL.cachesDirectory.appending(component: "MediaThumbs", directoryHint: .isDirectory)
  )

  private struct Item: Sendable {
    var bytes: Int
    var used: Date
  }

  /// What's on disk, counted once from metadata, then kept by reads and writes.
  private struct Ledger: Sendable {
    var items = RecencyMap<String, Item>()
    var bytes = 0

    @discardableResult
    mutating func remove(_ key: String) -> Bool {
      guard let old = items.remove(key) else { return false }
      bytes -= old.bytes
      return true
    }
  }

  private let directory: URL?
  private let limit: Int
  private let ledger = Mutex<Ledger?>(nil)

  init(directory: URL?, maxBytes: Int = maxBytes) {
    self.directory = directory
    limit = max(0, maxBytes)
  }

  /// Keeps nothing.
  static var disabled: MediaThumbnailDiskCache { MediaThumbnailDiskCache(directory: nil) }

  /// One file's name: the source, the version of it that was read, and the
  /// size it was decoded for.
  static func cacheKey(source: String, entityTag: String?, bucket: Int) -> String {
    DecodedImageCache.sha256Hex("\(source)\u{0}\(entityTag ?? "")\u{0}\(bucket)")
  }

  /// Bytes on disk now.
  var retainedBytes: Int {
    guard let directory else { return 0 }
    return withLedger(directory) { $0.bytes }
  }

  /// The image, already unpacked so drawing it costs the main thread nothing.
  @concurrent
  func load(key: String) async -> UIImage? {
    guard let directory, let file = file(key, in: directory), !Task.isCancelled else { return nil }
    guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
      // Caches was emptied by the system: the ledger follows.
      withLedger(directory) { _ = $0.remove(key) }
      return nil
    }
    guard let image = Self.decode(data) else {
      AppLog.app.notice("Thumbnail cache: dropped an unreadable file (\(data.count) bytes)")
      await remove(key: key)
      return nil
    }
    noteUse(key, file: file, bytes: data.count, in: directory)
    return image
  }

  @concurrent
  func store(_ image: UIImage, key: String) async {
    guard let directory, let file = file(key, in: directory), let data = Self.encode(image), data.count <= limit else { return }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    } catch {
      AppLog.app.error("Thumbnail cache: couldn’t save (\((error as NSError).code))")
      return
    }
    let evicted = withLedger(directory) { ledger -> [String] in
      ledger.remove(key)
      ledger.items.set(Item(bytes: data.count, used: .now), forKey: key)
      ledger.bytes += data.count
      var evicted: [String] = []
      while ledger.bytes > limit, let oldest = ledger.items.removeOldest() {
        ledger.bytes -= oldest.value.bytes
        evicted.append(oldest.key)
      }
      return evicted
    }
    for old in evicted { delete(old, in: directory) }
  }

  @concurrent
  func remove(key: String) async {
    guard let directory else { return }
    withLedger(directory) { _ = $0.remove(key) }
    delete(key, in: directory)
  }

  // MARK: Files

  /// Nil for anything but a hash, so a key can never name another file.
  private func file(_ key: String, in directory: URL) -> URL? {
    guard !key.isEmpty, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
    return directory.appending(component: key).appendingPathExtension(Self.fileExtension)
  }

  private func delete(_ key: String, in directory: URL) {
    guard let file = file(key, in: directory) else { return }
    do {
      try FileManager.default.removeItem(at: file)
    } catch {
      // Already gone is fine: the system empties Caches when it needs the space.
      guard (error as? CocoaError)?.code != .fileNoSuchFile else { return }
      AppLog.app.error("Thumbnail cache: couldn’t delete a file (\((error as NSError).code))")
    }
  }

  private func noteUse(_ key: String, file: URL, bytes: Int, in directory: URL) {
    let isDue = withLedger(directory) { ledger -> Bool in
      guard var item = ledger.items.value(forKey: key) else {
        ledger.items.set(Item(bytes: bytes, used: .now), forKey: key)
        ledger.bytes += bytes
        return true
      }
      guard Date.now.timeIntervalSince(item.used) > Self.useInterval else { return false }
      item.used = .now
      ledger.items.set(item, forKey: key)
      return true
    }
    guard isDue else { return }
    do {
      try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
    } catch {
      AppLog.app.error("Thumbnail cache: couldn’t mark a file used (\((error as NSError).code))")
    }
  }

  /// The ledger, read from the folder's metadata the first time. Only the
  /// async methods reach it, so that scan never runs on the main thread.
  private func withLedger<R: Sendable>(_ directory: URL, _ body: (inout Ledger) -> R) -> R {
    ledger.withLock { ledger in
      var current = ledger ?? Self.scan(directory)
      defer { ledger = current }
      return body(&current)
    }
  }

  private static func scan(_ directory: URL) -> Ledger {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
    let items = files.compactMap { url -> (key: String, item: Item)? in
      guard url.pathExtension == fileExtension, let values = try? url.resourceValues(forKeys: keys) else { return nil }
      return (
        url.deletingPathExtension().lastPathComponent,
        Item(bytes: values.fileSize ?? 0, used: values.contentModificationDate ?? .distantPast)
      )
    }
    var ledger = Ledger()
    for (key, item) in items.sorted(by: { $0.item.used < $1.item.used }) {
      ledger.items.set(item, forKey: key)
      ledger.bytes += item.bytes
    }
    return ledger
  }

  // MARK: The file format

  private static let magic = Array("OCTHUMB1".utf8)
  private static let headerBytes = 32

  static func encode(_ image: UIImage) -> Data? {
    guard let cg = image.cgImage else { return nil }
    let opaque = isOpaque(cg)
    var data = Data(magic)
    data.append(UInt8(clamping: image.imageOrientation.rawValue))
    data.append(Data(count: 7))
    for side in [image.size.width, image.size.height] {
      withUnsafeBytes(of: Double(side).bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }
    let encoded = NSMutableData()
    let type = opaque ? UTType.jpeg : UTType.png
    guard let destination = CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) else { return nil }
    let options = opaque ? [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary : nil
    CGImageDestinationAddImage(destination, cg, options)
    guard CGImageDestinationFinalize(destination) else { return nil }
    data.append(encoded as Data)
    return data
  }

  static func decode(_ data: Data) -> UIImage? {
    guard data.count > headerBytes, data.prefix(magic.count).elementsEqual(magic) else { return nil }
    let header = Array(data.prefix(headerBytes))
    func side(_ at: Int) -> CGFloat {
      CGFloat(Double(bitPattern: (0..<8).reduce(UInt64(0)) { $0 | UInt64(header[at + $1]) << (8 * UInt64($1)) }))
    }
    let points = CGSize(width: side(16), height: side(24))
    let orientation = UIImage.Orientation(rawValue: Int(header[magic.count])) ?? .up
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard points.width.isFinite, points.height.isFinite, points.width > 0, points.height > 0,
          let source = CGImageSourceCreateWithData(data.dropFirst(headerBytes) as CFData, options),
          let cg = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
          ] as CFDictionary)
    else { return nil }
    let scale = CGFloat(max(cg.width, cg.height)) / max(points.width, points.height)
    return UIImage(cgImage: cg, scale: scale, orientation: orientation)
  }

  /// Most PNG screenshots have an alpha channel and nothing transparent in
  /// it: as JPEGs they take a tenth of the space.
  static func isOpaque(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return true
    default: break
    }
    let width = image.width, height = image.height
    let (count, overflow) = width.multipliedReportingOverflow(by: height)
    guard !overflow, count > 0 else { return false }
    var alpha = [UInt8](repeating: 0, count: count)
    return alpha.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
      ) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return buffer.allSatisfy { $0 == 255 }
    }
  }
}

nonisolated extension MediaThumbnailDiskCache: DependencyKey {
  static var liveValue: MediaThumbnailDiskCache { shared }
  /// Tests never touch the disk unless they make a cache of their own.
  static var testValue: MediaThumbnailDiskCache { disabled }
}

nonisolated extension DependencyValues {
  var mediaThumbnailDiskCache: MediaThumbnailDiskCache {
    get { self[MediaThumbnailDiskCache.self] }
    set { self[MediaThumbnailDiskCache.self] = newValue }
  }
}
