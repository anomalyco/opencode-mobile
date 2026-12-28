import ComposableArchitecture
import CryptoKit
import Testing
import UIKit
@testable import OpenCode

@MainActor struct DecodedImageCacheTests {
  private func image(size: Int, color: UIColor = .red) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    }
  }

  @Test func retainedPixelsPlateauAtTheSharedBudget() {
    let cache = DecodedImageCache()
    var unboundedBytes = 0
    for index in 0..<8 {
      let image = image(size: 2048, color: index.isMultiple(of: 2) ? .red : .blue)
      unboundedBytes += DecodedImageCache.pixelBytes(image)
      cache.insert(image, forKey: "\(index.isMultiple(of: 2) ? "markdown" : "attachment"):\(index)")
      #expect(cache.retainedBytes <= cache.byteLimit)
    }
    print("PERF_IMAGES unboundedBytes=\(unboundedBytes) retainedBytes=\(cache.retainedBytes) budget=\(cache.byteLimit)")
    #expect(cache.retainedBytes > 0)
    #expect(cache.retainedBytes < unboundedBytes)
    #expect(cache.image(forKey: "markdown:0") == nil)
    #expect(cache.image(forKey: "attachment:7") != nil)
  }

  @Test func replacesCostsAndEvictsLeastRecentlyUsed() {
    let small = image(size: 32)
    let cost = DecodedImageCache.pixelBytes(small)
    let cache = DecodedImageCache(byteLimit: cost * 2)
    cache.insert(small, forKey: "a")
    cache.insert(small, forKey: "b")
    _ = cache.image(forKey: "a")
    cache.insert(small, forKey: "c")
    #expect(cache.image(forKey: "b") == nil)
    #expect(cache.image(forKey: "a") === small)
    cache.insert(small, forKey: "a")
    #expect(cache.retainedBytes == cost * 2)
    cache.insert(image(size: 128), forKey: "a")
    #expect(cache.image(forKey: "a") == nil)
    #expect(cache.retainedBytes == cost)
  }

  @Test func memoryWarningPurgesEntriesAndPixelCost() {
    let cache = DecodedImageCache()
    cache.insert(image(size: 32), forKey: "markdown:a")
    cache.insert(image(size: 64), forKey: "attachment:b")
    cache.insertHeaderSize(CGSize(width: 32, height: 32), forKey: "markdown:a")
    #expect(cache.retainedBytes > 0)
    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #expect(cache.retainedBytes == 0)
    #expect(cache.image(forKey: "markdown:a") == nil)
    #expect(cache.image(forKey: "attachment:b") == nil)
    #expect(cache.headerSize(forKey: "markdown:a") == CGSize(width: 32, height: 32), "the next layout keeps its shapes")
    cache.insert(image(size: 32), forKey: "after-warning")
    #expect(cache.retainedBytes > 0)
  }

  @Test func theOpenViewerLeavesInlinePixelsHalfTheBudget() {
    let cache = DecodedImageCache()
    for index in 0..<8 { cache.insert(image(size: 2048), forKey: "\(index)") }
    #expect(cache.retainedBytes > DecodedImageCache.viewerActiveByteLimit)
    cache.setViewerActive(true)
    #expect(cache.retainedBytes <= DecodedImageCache.viewerActiveByteLimit)
    #expect(cache.image(forKey: "7") != nil, "the oldest go first")
    cache.insert(image(size: 2048), forKey: "8")
    #expect(cache.retainedBytes <= DecodedImageCache.viewerActiveByteLimit)
    cache.setViewerActive(false)
    for index in 9..<16 { cache.insert(image(size: 2048), forKey: "\(index)") }
    #expect(cache.retainedBytes > DecodedImageCache.viewerActiveByteLimit)

    let small = DecodedImageCache(byteLimit: 1_000)
    small.setViewerActive(true)
    small.insert(image(size: 64), forKey: "a")
    #expect(small.retainedBytes == 0, "a smaller budget never grows")
  }

  @Test func entriesAreCountedAndForgottenOneByOne() {
    let cache = DecodedImageCache(maxCount: 3)
    for index in 0..<4 { cache.insert(image(size: 8), forKey: "\(index)") }
    #expect(cache.image(forKey: "0") == nil)
    #expect(cache.image(forKey: "1") != nil)
    cache.insertHeaderSize(CGSize(width: 8, height: 8), forKey: "1")
    cache.remove(forKey: "1")
    #expect(cache.image(forKey: "1") == nil)
    #expect(cache.headerSize(forKey: "1") == CGSize(width: 8, height: 8))
    cache.removeHeaderSize(forKey: "1")
    #expect(cache.headerSize(forKey: "1") == nil)
    #expect(cache.retainedBytes == 2 * DecodedImageCache.pixelBytes(image(size: 8)))
  }

  @Test func aDigestIsMadeOnceAndUsedAsItIs() {
    let source = "data:image/png;base64," + String(repeating: "QUJD", count: 50_000)
    let key = DecodedImageCache.digestKey(source)
    #expect(key.hasPrefix("digest:") && key.utf8.count == 7 + 64)
    #expect(key == DecodedImageCache.digestKey(source))
    #expect(key != DecodedImageCache.digestKey(source + "QQ=="))
    let cache = DecodedImageCache()
    let picture = image(size: 8)
    cache.insert(picture, forKey: key)
    #expect(cache.image(forKey: key) === picture)
    #expect(cache.image(forKey: source) == nil)
  }

  @Test func recencyIsKeptThroughReusedPlaces() {
    var map = RecencyMap<String, Int>()
    for (index, key) in ["a", "b", "c", "d"].enumerated() { map.set(index, forKey: key) }
    #expect(map.value(forKey: "a") == 0)
    #expect(map.peek("b") == 1)
    #expect(map.keysOldestFirst == ["b", "c", "d", "a"], "a peek isn't a use")
    #expect(map.remove("c") == 2)
    #expect(map.set(9, forKey: "e") == nil)
    #expect(map.set(5, forKey: "b") == 1)
    #expect(map.keysOldestFirst == ["d", "a", "e", "b"])
    #expect(map.removeOldest()?.key == "d")
    while map.removeOldest() != nil {}
    #expect(map.isEmpty && map.keysOldestFirst.isEmpty)
    map.set(1, forKey: "z")
    #expect(map.keysOldestFirst == ["z"])
  }

  // MARK: Decoding

  private func png(_ size: CGSize, opaque: Bool = true, draw: (CGContext) -> Void) throws -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = opaque
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: size, format: format).pngData { draw($0.cgContext) }
  }

  @Test func thumbnailsAreCappedByAreaAndKeepTheirPointSize() throws {
    let panorama = try png(CGSize(width: 12_000, height: 200)) { $0.fill(CGRect(x: 0, y: 0, width: 12_000, height: 200)) }
    let wide = try #require(ImageDownsampling.thumbnail(panorama))
    #expect(wide.cgImage?.width == ImageDownsampling.defaultClampLongEdge)
    #expect(wide.size.width == 12_000)
    #expect(abs(wide.size.height - 200) < 3)

    let square = try png(CGSize(width: 3_000, height: 3_000)) { $0.fill(CGRect(x: 0, y: 0, width: 3_000, height: 3_000)) }
    let large = try #require(ImageDownsampling.thumbnail(square, maxLongEdge: 2_048))
    let pixels = try #require(large.cgImage)
    #expect(pixels.width * pixels.height <= ImageDownsampling.maxThumbnailPixels)
    #expect(pixels.width >= 1_990, "no smaller than it has to be")
    #expect(large.size == CGSize(width: 3_000, height: 3_000))

    let file = FileManager.default.temporaryDirectory.appending(component: "thumbnail-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    try square.write(to: file)
    #expect(ImageDownsampling.thumbnail(contentsOf: file, maxLongEdge: 640)?.cgImage?.width == 640)
    #expect(ImageDownsampling.viewerImage(data: square, maxPixels: 1_000_000)?.cgImage?.width == 1_000)
    #expect(ImageDownsampling.isSafeToDecode(url: file))
  }

  /// A blank black-and-white PNG: a few kilobytes, whatever its size.
  private func blankPNG(width: Int, height: Int) throws -> Data {
    func word(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
    func chunk(_ name: String, _ body: [UInt8]) -> [UInt8] {
      let bytes = Array(name.utf8) + body
      let crc = bytes.reduce(UInt32.max) { crc, byte in
        (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
      }
      return word(UInt32(body.count)) + bytes + word(~crc)
    }
    let rows = height * ((width + 7) / 8 + 1)
    let deflated = try (Data(count: rows) as NSData).compressed(using: .zlib) as Data
    let checksum = UInt32(rows % 65_521) << 16 | 1
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      + chunk("IHDR", word(UInt32(width)) + word(UInt32(height)) + [1, 0, 0, 0, 0])
      + chunk("IDAT", [0x78, 0x9C] + deflated + word(checksum)) + chunk("IEND", []))
  }

  @Test func anImageWithTooManyPixelsIsNeverUnpacked() throws {
    let bomb = try blankPNG(width: 8_000, height: 8_000)
    #expect(bomb.count < 64_000)
    #expect(ImageDownsampling.pixelSize(of: bomb) == CGSize(width: 8_000, height: 8_000))
    #expect(!ImageDownsampling.isSafeToDecode(data: bomb))
    #expect(ImageDownsampling.thumbnail(bomb) == nil)
    #expect(ImageDownsampling.viewerImage(data: bomb) == nil)
    #expect(ImageDownsampling.isSafeToDecode(data: try blankPNG(width: 7_000, height: 7_000)))
    #expect(!ImageDownsampling.isSafeToDecode(data: Data("not an image".utf8)))

    let photo = CGSize(width: 9_000, height: 9_000)
    #expect(ImageDownsampling.isSafeToDecode(size: photo, type: "public.jpeg"))
    #expect(ImageDownsampling.isSafeToDecode(size: photo, type: nil))
    for type in ["public.png", "com.compuserve.gif", "com.microsoft.bmp", "public.tiff"] {
      #expect(!ImageDownsampling.isSafeToDecode(size: photo, type: type))
    }
    #expect(!ImageDownsampling.isSafeToDecode(size: CGSize(width: 10_001, height: 10_001), type: "public.heic"))
    #expect(!ImageDownsampling.isSafeToDecode(size: CGSize(width: 70_000, height: 10), type: nil))
    #expect(!ImageDownsampling.isSafeToDecode(size: CGSize(width: 0, height: 10), type: nil))
    #expect(!ImageDownsampling.isSafeToDecode(size: CGSize(width: CGFloat.infinity, height: 1), type: nil))
  }

  @Test func onlyDarkInkOnATransparentBackgroundNeedsABacking() throws {
    func ink(_ color: UIColor, opaque: Bool = false, hole: CGRect? = nil) throws -> UIImage {
      let data = try png(CGSize(width: 320, height: 160), opaque: opaque) { context in
        context.setFillColor(color.cgColor)
        context.fill(hole == nil ? CGRect(x: 80, y: 40, width: 160, height: 80) : CGRect(x: 0, y: 0, width: 320, height: 160))
        if let hole { context.clear(hole) }
      }
      return try #require(UIImage(data: data))
    }
    #expect(ImageDownsampling.hasDarkTransparentInk(try ink(.black)))
    #expect(!ImageDownsampling.hasDarkTransparentInk(try ink(.white)))
    #expect(!ImageDownsampling.hasDarkTransparentInk(try ink(.black, opaque: true)), "it has its own background")
    #expect(!ImageDownsampling.hasDarkTransparentInk(try ink(.black, hole: CGRect(x: 0, y: 0, width: 20, height: 20))), "a rounded corner isn't a background")
    #expect(!ImageDownsampling.hasDarkTransparentInk(try ink(.clear)))
  }

  @Test func attachmentAndMarkdownUseTheSameBudgetAndPreserveOriginalDimensions() async throws {
    let original = image(size: 128)
    let data = try #require(original.pngData())
    let cache = DecodedImageCache(byteLimit: DecodedImageCache.pixelBytes(original))
    try await withDependencies {
      $0.transcriptImageCache = cache
      $0.openCodeClient = .liveValue
    } operation: {
      let attachment = try #require(CachedImage.decoded(id: "a", data: data))
      #expect(attachment.size == original.size)
      @Dependency(\.openCodeClient) var client
      let markdown = try #require(await client.markdownImage(
        .init(url: "http://127.0.0.1:4096", username: "", password: ""), nil,
        "data:image/png;base64," + data.base64EncodedString(), nil
      ))
      #expect(markdown.size == original.size)
      #expect(cache.retainedBytes <= cache.byteLimit)
      #expect(cache.image(forKey: "attachment:a") == nil)
    }
  }
}

// MARK: - What's kept on disk

extension DecodedImageCacheTests {
  private func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory.appending(component: "media-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  @Test func aShapeInUseOutlivesOnesThatArent() {
    let cache = AgentImageSizeCache.inMemory
    let key = AgentImagePreviews.Key(server: "s", path: "/kept.png")
    cache.store(CGSize(width: 640, height: 360), for: key)
    for index in 0..<AgentImageSizeCache.limit {
      cache.store(CGSize(width: 10, height: 10), for: .init(server: "s", path: "/\(index).png"))
      if index.isMultiple(of: 1_000) { _ = cache.size(for: key) }
    }
    #expect(cache.size(for: key) == CGSize(width: 640, height: 360))
    #expect(cache.size(for: .init(server: "s", path: "/0.png")) == nil)

    let clip = MediaShape(size: CGSize(width: 1_920, height: 1_080), duration: 12.5, isPlayable: true, entityTag: "\"v1\"")
    cache.store(shape: clip, for: key)
    #expect(cache.shape(for: key) == clip && cache.entityTag(for: key) == "\"v1\"")
    cache.store(CGSize(width: 1_280, height: 720), for: key)
    #expect(cache.shape(for: key)?.duration == 12.5, "a new size keeps what else is known")
    cache.remove(for: key)
    #expect(cache.shape(for: key) == nil)
    cache.store(shape: clip, forRawKey: "https://example.com/a.mp4")
    #expect(cache.shape(forRawKey: "https://example.com/a.mp4") == clip)
    cache.remove(forRawKey: "https://example.com/a.mp4")
    #expect(cache.shape(forRawKey: "https://example.com/a.mp4") == nil)
    cache.store(shape: MediaShape(size: .zero), for: key)
    #expect(cache.shape(for: key) == nil, "nothing to hold a place with")
  }

  @Test func shapesStoredWhileTheFileIsReadJoinTheOnesInIt() async throws {
    let folder = temporaryFolder()
    let url = folder.appending(component: "sizes.json")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func hash(_ path: String) -> String {
      SHA256.hash(data: Data("s|\(path)".utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }
    // As a build before durations wrote it.
    let old = #"{"sizes":{"\#(hash("/a.png"))":[640,360],"\#(hash("/b.png"))":[10,20]},"order":["\#(hash("/a.png"))","\#(hash("/b.png"))"],"tags":{"\#(hash("/a.png"))":"\"v1\""}}"#
    try Data(old.utf8).write(to: url)

    let a = AgentImagePreviews.Key(server: "s", path: "/a.png"), b = AgentImagePreviews.Key(server: "s", path: "/b.png")
    let c = AgentImagePreviews.Key(server: "s", path: "/c.mp4")
    let clip = MediaShape(size: CGSize(width: 320, height: 100), duration: 2.5, isPlayable: true)
    let cache = AgentImageSizeCache(url: url)
    cache.store(shape: clip, for: c)
    cache.remove(for: b)
    await cache.waitUntilReady()
    #expect(cache.shape(for: a) == MediaShape(size: CGSize(width: 640, height: 360), entityTag: "\"v1\""))
    #expect(cache.shape(for: c) == clip)

    let saved = await eventually(timeout: .seconds(5), wallClock: true) {
      (try? String(contentsOf: url, encoding: .utf8))?.contains("durations") == true
    }
    #expect(saved)
    let next = AgentImageSizeCache(url: url)
    await next.waitUntilReady()
    #expect(next.shape(for: a)?.size == CGSize(width: 640, height: 360), "the file's own shapes weren't written over")
    #expect(next.shape(for: c) == clip)
  }

  @Test func thumbnailsComeBackFromDiskAtTheSameSize() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    func picture(_ side: CGFloat, corner: Bool = false) throws -> UIImage {
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.preferredRange = .standard
      let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side / 2), format: format).image { context in
        UIColor.systemRed.setFill()
        context.fill(CGRect(x: corner ? 8 : 0, y: 0, width: side, height: side))
      }
      // Fewer pixels than points, as a downsampled thumbnail has.
      return UIImage(cgImage: try #require(image.cgImage), scale: 0.5, orientation: .up)
    }
    let cache = MediaThumbnailDiskCache(directory: folder)
    let key = MediaThumbnailDiskCache.cacheKey(source: "/a.png", entityTag: "\"v1\"", bucket: 640)
    #expect(key != MediaThumbnailDiskCache.cacheKey(source: "/a.png", entityTag: "\"v2\"", bucket: 640), "a new version is another picture")
    #expect(key != MediaThumbnailDiskCache.cacheKey(source: "/a.png", entityTag: "\"v1\"", bucket: 1_280))
    #expect(await cache.load(key: key) == nil)

    let original = try picture(64)
    await cache.store(original, key: key)
    let loaded = try #require(await cache.load(key: key))
    #expect(loaded.size == original.size && loaded.scale == 0.5)
    #expect(loaded.cgImage?.width == 64)
    #expect(MediaThumbnailDiskCache.isOpaque(try #require(original.cgImage)))
    let cut = try picture(64, corner: true)
    #expect(!MediaThumbnailDiskCache.isOpaque(try #require(cut.cgImage)))
    let encoded = try #require(MediaThumbnailDiskCache.encode(cut))
    let restored = try #require(MediaThumbnailDiskCache.decode(encoded))
    #expect(!MediaThumbnailDiskCache.isOpaque(try #require(restored.cgImage)), "its corner is still clear")

    await cache.remove(key: key)
    #expect(await cache.load(key: key) == nil)
    #expect(cache.retainedBytes == 0)

    // Over its limit, the least recently used go.
    let bytes = try #require(MediaThumbnailDiskCache.encode(original)).count
    let small = MediaThumbnailDiskCache(directory: folder, maxBytes: bytes * 2)
    let keys = (0..<3).map { MediaThumbnailDiskCache.cacheKey(source: "\($0)", entityTag: nil, bucket: 640) }
    await small.store(original, key: keys[0])
    await small.store(original, key: keys[1])
    #expect(await small.load(key: keys[0]) != nil)
    await small.store(original, key: keys[2])
    #expect(await small.load(key: keys[1]) == nil)
    #expect(await small.load(key: keys[0]) != nil)
    #expect(small.retainedBytes == bytes * 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)

    // A file that's damaged, and a cache that keeps nothing.
    try Data("OCTHUMB1 damaged".utf8).write(to: folder.appending(component: keys[0] + ".thumb"))
    #expect(await small.load(key: keys[0]) == nil)
    await MediaThumbnailDiskCache.testValue.store(original, key: key)
    #expect(await MediaThumbnailDiskCache.testValue.load(key: key) == nil)
  }
}
