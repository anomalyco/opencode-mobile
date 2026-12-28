import CryptoKit
import Dependencies
import ImageIO
import Synchronization
import UIKit

/// Bounds concurrent off-main-actor thumbnail decodes so a large mosaic cannot
/// stampede the cooperative thread pool. Waiters cancelled while queued drop
/// out immediately without occupying a slot.
nonisolated final class ThumbnailDecodeLimiter: Sendable {
  static let defaultMaxConcurrent = 4
  let maxConcurrent: Int

  private struct Waiter: Sendable {
    let id: UInt64
    let continuation: CheckedContinuation<Bool, Never>
  }

  private struct State: Sendable {
    var active = 0
    var nextWaiterID: UInt64 = 0
    var waiters: [Waiter] = []
  }

  private let state = Mutex(State())

  init(maxConcurrent: Int = defaultMaxConcurrent) {
    self.maxConcurrent = max(1, maxConcurrent)
  }

  /// Acquires one decode slot, returning `false` if cancelled before starting.
  func acquire() async -> Bool {
    if Task.isCancelled { return false }
    let waiterID: UInt64? = state.withLock { state -> UInt64? in
      if state.active < maxConcurrent {
        state.active += 1
        return nil
      }
      state.nextWaiterID &+= 1
      return state.nextWaiterID
    }
    guard let waiterID else { return true }

    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let immediate: Bool? = state.withLock { state -> Bool? in
          if Task.isCancelled { return false }
          if state.active < maxConcurrent {
            state.active += 1
            return true
          }
          state.waiters.append(Waiter(id: waiterID, continuation: continuation))
          return nil
        }
        if let immediate {
          continuation.resume(returning: immediate)
        }
      }
    } onCancel: {
      let cancelled: CheckedContinuation<Bool, Never>? = state.withLock { state -> CheckedContinuation<Bool, Never>? in
        guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
        return state.waiters.remove(at: index).continuation
      }
      cancelled?.resume(returning: false)
    }
  }

  func release() {
    let next: CheckedContinuation<Bool, Never>? = state.withLock { state in
      if !state.waiters.isEmpty {
        return state.waiters.removeFirst().continuation
      }
      state.active = max(0, state.active - 1)
      return nil
    }
    next?.resume(returning: true)
  }

  /// Runs `work` on the global concurrent executor while holding one decode
  /// slot, returning `nil` if cancelled before starting.
  @concurrent
  func withSlot<T: Sendable>(_ work: @Sendable () -> T?) async -> T? {
    guard await acquire() else { return nil }
    defer { release() }
    guard !Task.isCancelled else { return nil }
    return work()
  }
}

/// A dictionary that remembers which keys were used last. Every operation is
/// O(1): the nodes form a doubly linked list by index, so a hit among
/// thousands of shapes costs the same as one among ten.
nonisolated struct RecencyMap<Key: Hashable, Value> {
  fileprivate struct Node {
    var key: Key
    var value: Value
    var newer: Int
    var older: Int
  }

  private static var none: Int { -1 }
  private var nodes: [Node?] = []
  private var indexes: [Key: Int] = [:]
  private var free: [Int] = []
  private var newest = -1
  private var oldest = -1

  init() {}

  var count: Int { indexes.count }
  var isEmpty: Bool { indexes.isEmpty }

  /// Reads without counting as a use.
  func peek(_ key: Key) -> Value? {
    indexes[key].flatMap { nodes[$0]?.value }
  }

  /// Reads and makes `key` the most recently used.
  mutating func value(forKey key: Key) -> Value? {
    guard let index = indexes[key] else { return nil }
    touch(index)
    return nodes[index]?.value
  }

  /// Stores `value` as the most recently used, returning what it replaced.
  @discardableResult
  mutating func set(_ value: Value, forKey key: Key) -> Value? {
    if let index = indexes[key] {
      let old = nodes[index]?.value
      nodes[index]?.value = value
      touch(index)
      return old
    }
    let node = Node(key: key, value: value, newer: Self.none, older: Self.none)
    let index: Int
    if let reused = free.popLast() {
      nodes[reused] = node
      index = reused
    } else {
      nodes.append(node)
      index = nodes.count - 1
    }
    indexes[key] = index
    link(index)
    return nil
  }

  @discardableResult
  mutating func remove(_ key: Key) -> Value? {
    guard let index = indexes.removeValue(forKey: key) else { return nil }
    unlink(index)
    let old = nodes[index]?.value
    nodes[index] = nil
    free.append(index)
    return old
  }

  @discardableResult
  mutating func removeOldest() -> (key: Key, value: Value)? {
    guard oldest != Self.none, let node = nodes[oldest] else { return nil }
    remove(node.key)
    return (node.key, node.value)
  }

  mutating func removeAll() { self = Self() }

  /// Every key, least recently used first.
  var keysOldestFirst: [Key] {
    var keys: [Key] = []
    keys.reserveCapacity(count)
    var index = oldest
    while index != Self.none, let node = nodes[index] {
      keys.append(node.key)
      index = node.newer
    }
    return keys
  }

  private mutating func touch(_ index: Int) {
    guard index != newest else { return }
    unlink(index)
    link(index)
  }

  private mutating func link(_ index: Int) {
    nodes[index]?.older = newest
    nodes[index]?.newer = Self.none
    if newest != Self.none { nodes[newest]?.newer = index }
    newest = index
    if oldest == Self.none { oldest = index }
  }

  private mutating func unlink(_ index: Int) {
    guard let node = nodes[index] else { return }
    if node.newer != Self.none { nodes[node.newer]?.older = node.older } else { newest = node.older }
    if node.older != Self.none { nodes[node.older]?.newer = node.newer } else { oldest = node.newer }
  }
}

nonisolated extension RecencyMap.Node: Sendable where Key: Sendable, Value: Sendable {}
nonisolated extension RecencyMap: Sendable where Key: Sendable, Value: Sendable {}

/// A hard retained-pixel bound (NSCache.totalCostLimit is advisory). Originals
/// retain their resolution for zoom/export; an image larger than the budget is
/// returned to its visible owner but never retained by this cache.
///
/// Shapes (`headerSizes`) outlive pixels: a memory warning drops every pixel
/// but no shape, or the next layout would lose the sizes it was built from.
nonisolated final class DecodedImageCache: Sendable {
  static let defaultByteLimit = 96 * 1024 * 1024
  /// The budget while the full-screen viewer holds pixels of its own.
  static let viewerActiveByteLimit = 48 * 1024 * 1024
  static let defaultMaxCount = 256
  static let defaultHeaderSizeLimit = 4_096
  let byteLimit: Int
  let maxCount: Int
  let decodeLimiter = ThumbnailDecodeLimiter()
  private struct Entry: Sendable {
    let image: UIImage
    let bytes: Int
  }
  private struct State: Sendable {
    /// What pixels may use now: `byteLimit`, or less under the viewer.
    var limit: Int
    var entries = RecencyMap<String, Entry>()
    var bytes = 0
    var headerSizes = RecencyMap<String, CGSize>()

    mutating func removePixels(_ key: String) {
      if let old = entries.remove(key) { bytes -= old.bytes }
    }

    mutating func trim(to bytesLeft: Int, count: Int) {
      while bytes > bytesLeft || entries.count > count, let oldest = entries.removeOldest() {
        bytes -= oldest.value.bytes
      }
    }
  }
  private let state: Mutex<State>
  private let memoryWarning = MemoryWarningObserver()

  init(
    byteLimit: Int = defaultByteLimit,
    maxCount: Int = defaultMaxCount,
    notificationCenter: NotificationCenter = .default
  ) {
    let limit = max(0, byteLimit)
    self.byteLimit = limit
    self.maxCount = max(1, maxCount)
    state = Mutex(State(limit: limit))
    memoryWarning.start(center: notificationCenter) { [weak self] in self?.purgePixels() }
  }
  var retainedBytes: Int { state.withLock { $0.bytes } }

  /// Drops every pixel and keeps every shape.
  private func purgePixels() {
    state.withLock {
      $0.entries.removeAll()
      $0.bytes = 0
    }
  }

  /// Halves what inline pixels may keep while the full-screen viewer is open
  /// (it holds originals), and gives it back once the viewer closes.
  func setViewerActive(_ active: Bool) {
    state.withLock {
      $0.limit = active ? min(byteLimit, Self.viewerActiveByteLimit) : byteLimit
      $0.trim(to: $0.limit, count: maxCount)
    }
  }

  static func pixelBytes(_ image: UIImage) -> Int {
    guard let cg = image.cgImage else { return Int.max }
    let cost = cg.bytesPerRow.multipliedReportingOverflow(by: cg.height)
    return cost.overflow ? Int.max : cost.partialValue
  }

  private static let digestPrefix = "digest:"
  private static let longestDigestKey = 128

  /// A short key for a long source (a `data:` URL). Made once, where the
  /// source is parsed, it's used as it is from then on instead of hashing
  /// megabytes on every lookup.
  static func digestKey(_ raw: String) -> String { digestPrefix + sha256Hex(raw) }

  static func sha256Hex(_ text: String) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var hex: [UInt8] = []
    hex.reserveCapacity(64)
    for byte in SHA256.hash(data: Data(text.utf8)) {
      hex.append(digits[Int(byte >> 4)])
      hex.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: hex, as: UTF8.self)
  }

  private func key(_ source: String) -> String {
    if source.hasPrefix(Self.digestPrefix), source.utf8.count <= Self.longestDigestKey { return source }
    // Data URLs must not become multi-megabyte dictionary keys.
    return Self.sha256Hex(source)
  }

  func image(forKey source: String) -> UIImage? {
    let key = key(source)
    return state.withLock { $0.entries.value(forKey: key)?.image }
  }

  func insert(_ image: UIImage, forKey source: String) {
    let key = key(source)
    let bytes = Self.pixelBytes(image)
    state.withLock {
      $0.removePixels(key)
      guard bytes > 0, bytes <= $0.limit else { return }
      $0.trim(to: $0.limit - bytes, count: maxCount - 1)
      $0.entries.set(Entry(image: image, bytes: bytes), forKey: key)
      $0.bytes += bytes
    }
  }

  /// Forgets the pixels only; the shape stays (`removeHeaderSize`).
  func remove(forKey source: String) {
    let key = key(source)
    state.withLock { $0.removePixels(key) }
  }

  func headerSize(forKey source: String) -> CGSize? {
    let key = key(source)
    return state.withLock { $0.headerSizes.value(forKey: key) }
  }

  func insertHeaderSize(_ size: CGSize, forKey source: String) {
    guard size.width > 0, size.height > 0 else { return }
    let key = key(source)
    state.withLock {
      $0.headerSizes.set(size, forKey: key)
      while $0.headerSizes.count > Self.defaultHeaderSizeLimit { $0.headerSizes.removeOldest() }
    }
  }

  func removeHeaderSize(forKey source: String) {
    let key = key(source)
    state.withLock { _ = $0.headerSizes.remove(key) }
  }
}

/// ImageIO decodes that hand back bitmap-backed images, so Core Animation
/// never decompresses them on the main thread at commit, sized for where they
/// show instead of at full resolution.
nonisolated enum ImageDownsampling {
  /// An inline thumbnail is at most this many pixels on its long edge…
  static let thumbnailLongEdge = 1600
  /// …unless that leaves the short edge under this many, so a square
  /// fill crop of a tall or wide image stays sharp.
  static let thumbnailShortEdge = 800
  /// A multi-image mosaic tile thumbnail is at most this many pixels on its
  /// long edge (~1 MB RGBA for a 1440×900 screenshot instead of ~5 MB), so
  /// large grids fit inside `DecodedImageCache.defaultByteLimit`.
  static let mosaicThumbnailLongEdge = 640
  /// The proportional short-edge floor for mosaic tiles (clamped so extreme
  /// aspect ratios never exceed `thumbnailLongEdge` pixels on the long edge).
  static let mosaicThumbnailShortEdge = 320
  /// A thumbnail is at most this many pixels on its long edge unless its
  /// caller says otherwise, so a page capture 50,000 pixels tall stays small.
  static let defaultClampLongEdge = 2_048
  /// A thumbnail is at most this many pixels in all (16 MB), whatever its shape.
  static let maxThumbnailPixels = 4_000_000
  /// Images in Markdown show no wider than the text column.
  static let markdownThumbnailLongEdge = 1_280
  /// The full-screen viewer decodes at most this many pixels (48 MB).
  static let viewerMaxPixels = 12_000_000

  // MARK: What's safe to decode

  /// Above this, a format ImageIO may unpack whole just to make a thumbnail
  /// isn't decoded at all: a small PNG can declare gigabytes of pixels.
  static let maxWholeRasterPixels = 50_000_000.0
  /// Above this, no other format is.
  static let maxDecodablePixels = 100_000_000.0
  static let maxDecodableEdge = 65_536.0
  private static let wholeRasterTypes: Set<String> = [
    "public.png", "com.compuserve.gif", "com.microsoft.bmp", "public.tiff",
  ]

  /// Whether pixels of `size` in the format `type` (a uniform type
  /// identifier, nil when unknown) may be decoded.
  static func isSafeToDecode(size: CGSize, type: String?) -> Bool {
    let width = Double(size.width), height = Double(size.height)
    guard width.isFinite, height.isFinite, width > 0, height > 0, max(width, height) <= maxDecodableEdge else { return false }
    let limit = type.map(wholeRasterTypes.contains) == true ? maxWholeRasterPixels : maxDecodablePixels
    return width * height <= limit
  }

  static func isSafeToDecode(source: CGImageSource) -> Bool {
    guard let (width, height) = pixelSize(source) else { return false }
    return isSafeToDecode(size: CGSize(width: width, height: height), type: CGImageSourceGetType(source) as String?)
  }

  /// Reads the header only. False for bytes that aren't an image.
  static func isSafeToDecode(data: Data) -> Bool {
    source(data).map(isSafeToDecode(source:)) ?? false
  }

  static func isSafeToDecode(url: URL) -> Bool {
    source(url).map(isSafeToDecode(source:)) ?? false
  }

  private static func source(_ data: Data) -> CGImageSource? {
    guard !data.isEmpty else { return nil }
    return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
  }

  private static func source(_ url: URL) -> CGImageSource? {
    CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
  }

  /// A transcript or composer thumbnail. Its point size is the original's,
  /// so layouts, aspect ratios and zoom flights are unchanged; only the
  /// pixels behind it are fewer.
  static func thumbnail(
    _ data: Data,
    maxLongEdge: Int = thumbnailLongEdge,
    minShortEdge: Int? = nil,
    clampLongEdge: Int? = defaultClampLongEdge
  ) -> UIImage? {
    source(data).flatMap {
      thumbnail(source: $0, maxLongEdge: maxLongEdge, minShortEdge: minShortEdge, clampLongEdge: clampLongEdge)
    }
  }

  /// The same from a file, without reading it into memory first.
  static func thumbnail(
    contentsOf url: URL,
    maxLongEdge: Int = thumbnailLongEdge,
    minShortEdge: Int? = nil,
    clampLongEdge: Int? = defaultClampLongEdge
  ) -> UIImage? {
    source(url).flatMap {
      thumbnail(source: $0, maxLongEdge: maxLongEdge, minShortEdge: minShortEdge, clampLongEdge: clampLongEdge)
    }
  }

  private static func thumbnail(
    source: CGImageSource, maxLongEdge: Int, minShortEdge: Int?, clampLongEdge: Int?
  ) -> UIImage? {
    guard maxLongEdge > 0, let (width, height) = pixelSize(source), isSafeToDecode(source: source) else { return nil }
    let long = max(width, height), short = min(width, height)
    let resolvedMinShort = minShortEdge
      ?? (maxLongEdge == thumbnailLongEdge ? thumbnailShortEdge : min(maxLongEdge / 2, thumbnailShortEdge))
    let keepsShortEdge = resolvedMinShort > 0
      ? Int((Double(resolvedMinShort) * Double(long) / Double(short)).rounded(.up))
      : 0
    var target = max(maxLongEdge, keepsShortEdge)
    if let clampLongEdge, clampLongEdge >= maxLongEdge {
      target = min(target, clampLongEdge)
    }
    target = capped(min(long, target), long: long, short: short, area: maxThumbnailPixels)
    guard let image = decode(source, maxPixelSize: target) else { return nil }
    // Fewer pixels per point (a scale under 1) keeps the original's size.
    let scale = CGFloat(max(image.width, image.height)) / CGFloat(long)
    return UIImage(cgImage: image, scale: scale, orientation: .up)
  }

  /// `edge`, or less when an image that long would be over `area` pixels.
  private static func capped(_ edge: Int, long: Int, short: Int, area: Int) -> Int {
    let aspect = Double(short) / Double(long)
    guard Double(edge) * Double(edge) * aspect > Double(area) else { return edge }
    return max(1, Int((Double(area) / aspect).squareRoot().rounded(.down)))
  }

  /// A tile thumbnail for a multi-image `ToolImageMosaic` grid.
  static func mosaicThumbnail(_ data: Data) -> UIImage? {
    thumbnail(
      data,
      maxLongEdge: mosaicThumbnailLongEdge,
      minShortEdge: mosaicThumbnailShortEdge,
      clampLongEdge: thumbnailLongEdge
    )
  }

  /// A file for the full-screen viewer, at most `maxPixels` in area. Its
  /// pixels set how far it zooms, so only very large images change.
  static func viewerImage(contentsOf url: URL, maxPixels: Int = viewerMaxPixels) -> UIImage? {
    source(url).flatMap { viewerImage(source: $0, maxPixels: maxPixels) }
  }

  static func viewerImage(data: Data, maxPixels: Int = viewerMaxPixels) -> UIImage? {
    source(data).flatMap { viewerImage(source: $0, maxPixels: maxPixels) }
  }

  private static func viewerImage(source: CGImageSource, maxPixels: Int) -> UIImage? {
    guard maxPixels > 0, let (width, height) = pixelSize(source), isSafeToDecode(source: source) else { return nil }
    let area = Double(width) * Double(height)
    let factor = min(1, (Double(maxPixels) / area).squareRoot())
    let target = max(1, Int((Double(max(width, height)) * factor).rounded(.down)))
    return decode(source, maxPixelSize: target).map { UIImage(cgImage: $0) }
  }

  /// The stored pixel size from the header, before EXIF orientation (a
  /// decoded original's `cgImage` size), without decoding.
  static func pixelSize(of data: Data) -> CGSize? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let (width, height) = pixelSize(source)
    else { return nil }
    return CGSize(width: width, height: height)
  }

  /// The display pixel size from the header, with EXIF orientation applied,
  /// without decoding any pixels.
  static func displayPixelSize(of data: Data) -> CGSize? {
    guard !data.isEmpty,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          CGImageSourceGetCount(source) > 0,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          width > 0, height > 0
    else { return nil }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    // 5–8 are the quarter turns: the picture shows rotated.
    return (5...8).contains(orientation)
      ? CGSize(width: height, height: width)
      : CGSize(width: width, height: height)
  }

  private static func pixelSize(_ source: CGImageSource) -> (Int, Int)? {
    guard CGImageSourceGetCount(source) > 0,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0
    else { return nil }
    return (width, height)
  }

  // MARK: Dark ink

  /// Whether an image is dark ink on a transparent background (a black logo,
  /// a plot saved without one), which disappears on a dark surface. Judged on
  /// a 32 × 32 copy, so call it off the main actor, once per image.
  static func hasDarkTransparentInk(_ image: UIImage) -> Bool {
    guard let cg = image.cgImage else { return false }
    switch cg.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return false
    default: break
    }
    let side = 32
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
              data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
      else { return false }
      context.interpolationQuality = .medium
      context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
      return true
    }
    guard drawn else { return false }
    var transparent = 0
    var visibleAlpha = 0.0, visibleLight = 0.0
    for index in stride(from: 0, to: pixels.count, by: 4) {
      let alpha = pixels[index + 3]
      if alpha < 200 { transparent += 1 }
      guard alpha >= 64 else { continue }
      // Premultiplied, so the sum is already weighted by alpha.
      visibleAlpha += Double(alpha)
      visibleLight += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
    }
    guard visibleAlpha > 0, Double(transparent) >= Double(side * side) * 0.05 else { return false }
    return visibleLight / visibleAlpha < 0.35
  }

  private static func decode(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}

nonisolated private enum TranscriptImageCacheKey: DependencyKey {
  static let liveValue = DecodedImageCache()
  static var testValue: DecodedImageCache { DecodedImageCache() }
}

nonisolated extension DependencyValues {
  /// Markdown and attachment caches share one decoded-pixel budget.
  var transcriptImageCache: DecodedImageCache {
    get { self[TranscriptImageCacheKey.self] }
    set { self[TranscriptImageCacheKey.self] = newValue }
  }
}
