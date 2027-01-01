import ComposableArchitecture
import Foundation
import ImageIO
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Media decode and memory work, counted: thumbnails decoded once at display
/// size, viewer pages that never compare pixels, file chips that fetch no
/// bytes they don't show, a bounded disk tier, and outside-folder Markdown
/// images that wait for a tap.
@MainActor
struct MediaDecodeTests {
  nonisolated private static let hashA = String(repeating: "a1", count: 32)
  nonisolated private static let hashB = String(repeating: "b2", count: 32)
  private static let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")

  private static func png(width: Int, height: Int, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func pixels(_ image: UIImage) -> CGSize {
    CGSize(width: image.cgImage?.width ?? 0, height: image.cgImage?.height ?? 0)
  }

  // MARK: Thumbnails (MD-1)

  @Test
  func aFiveKThumbnailKeepsItsPointSizeDecodesOnceAndFitsTheCache() throws {
    let data = Self.png(width: 5120, height: 2880)
    let cache = DecodedImageCache(byteLimit: 48 * 1024 * 1024)
    try withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      let first = try #require(MediaReferenceResolver.thumbnail(id: "shot", data: data, mediaHash: nil))
      #expect(first.size == CGSize(width: 5120, height: 2880), "same point size: layouts don't move")
      #expect(Self.pixels(first) == CGSize(width: 1600, height: 900))
      #expect(DecodedImageCache.pixelBytes(first) <= 6 * 1024 * 1024)
      // A second row showing it is a cache hit, not a second decode.
      let second = try #require(MediaReferenceResolver.thumbnail(id: "shot", data: data, mediaHash: nil))
      #expect(second === first)
      #expect(cache.retainedBytes == DecodedImageCache.pixelBytes(first))

      // The original (59 MB of pixels) is over the whole budget: never
      // retained, so every row decode used to start again.
      let original = try #require(CachedImage.decoded(id: "shot", data: data))
      #expect(DecodedImageCache.pixelBytes(original) > cache.byteLimit)
      #expect(try #require(CachedImage.decoded(id: "shot", data: data)) !== original)
    }
  }

  @Test
  func aTallThumbnailKeepsItsShortEdgeUpToTheClamp() throws {
    let tall = try #require(ImageDownsampling.thumbnail(Self.png(width: 1000, height: 2400)))
    #expect(Self.pixels(tall).height == 1920 && abs(Self.pixels(tall).width - 800) <= 1, "sharp in a square crop")
    let capture = try #require(ImageDownsampling.thumbnail(Self.png(width: 1000, height: 6000)))
    #expect(Self.pixels(capture).height == CGFloat(ImageDownsampling.defaultClampLongEdge), "a whole page never decodes tall")
    #expect(capture.size.height == 6000 && abs(capture.size.width - 1000) < 4, "same point size: layouts don't move")
    // Small images keep every pixel, at scale 1.
    let small = try #require(ImageDownsampling.thumbnail(Self.png(width: 400, height: 300)))
    #expect(Self.pixels(small) == CGSize(width: 400, height: 300))
    #expect(small.scale == 1)
  }

  private static func standardPNG(width: Int, height: Int, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func rotatedJPEG(width: Int, height: Int, exifOrientation: Int) -> Data? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    let rendered = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
      UIColor.systemGreen.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    guard let cgImage = rendered.cgImage else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
      return nil
    }
    let properties: [CFString: Any] = [kCGImagePropertyOrientation: exifOrientation]
    CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
  }

  @Test
  func cachedThumbnailIsLookupOnlyAndNeverDecodesColdBytes() {
    let data = Self.standardPNG(width: 1440, height: 900)
    let attachment = OpenCodeImageAttachment(id: "cold-shot", data: data, mime: "image/png")
    let cache = DecodedImageCache()
    withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      #expect(MediaReferenceResolver.cachedThumbnail(for: attachment) == nil)
      #expect(MediaReferenceResolver.cachedThumbnail(
        for: attachment, maxLongEdge: ImageDownsampling.mosaicThumbnailLongEdge
      ) == nil)
      #expect(cache.retainedBytes == 0, "cold lookup must not decode or insert pixels")
    }
  }

  @Test
  func headerPixelSizeReadsDimensionsAndExifOrientationWithoutDecodingPixels() throws {
    let data = Self.standardPNG(width: 1440, height: 900)
    let attachment = OpenCodeImageAttachment(id: "hdr-shot", data: data, mime: "image/png")
    let cache = DecodedImageCache()
    try withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      let size = try #require(MediaReferenceResolver.headerPixelSize(for: attachment))
      #expect(size == CGSize(width: 1440, height: 900))
      #expect(cache.retainedBytes == 0, "header read must not retain decoded pixels")
      #expect(MediaReferenceResolver.cachedThumbnail(for: attachment) == nil)

      // Quarter-turn EXIF orientation (6 = 90° CW) reports swapped display dimensions.
      let rotated = try #require(Self.rotatedJPEG(width: 18, height: 32, exifOrientation: 6))
      #expect(ImageDownsampling.displayPixelSize(of: rotated) == CGSize(width: 32, height: 18))
      #expect(cache.retainedBytes == 0)

      // Missing bytes return nil.
      let empty = OpenCodeImageAttachment(id: "empty-shot", mediaHash: Self.hashA, mime: "image/png")
      #expect(MediaReferenceResolver.headerPixelSize(for: empty) == nil)
    }
  }

  @Test
  func thirtyMosaicTilesFitInsideDefaultDecodedImageCacheWithZeroEviction() async throws {
    let data = Self.standardPNG(width: 1440, height: 900)
    let tileEdge = ImageDownsampling.mosaicThumbnailLongEdge
    let cache = DecodedImageCache()
    try await withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      let sample = try #require(ImageDownsampling.mosaicThumbnail(data))
      #expect(Self.pixels(sample) == CGSize(width: 640, height: 400))
      #expect(sample.size == CGSize(width: 1440, height: 900), "keeps original point size")
      let tileBytes = DecodedImageCache.pixelBytes(sample)
      #expect(tileBytes < 1_500_000, "each 1440x900 mosaic tile stays under 1.5 MB RGBA")

      let count = 30
      for index in 0..<count {
        let decoded = try #require(await MediaReferenceResolver.decodeThumbnail(
          id: "mosaic-shot-\(index)",
          data: data,
          mediaHash: nil,
          maxLongEdge: tileEdge
        ))
        #expect(DecodedImageCache.pixelBytes(decoded) == tileBytes)
      }
      #expect(cache.retainedBytes == count * tileBytes)
      #expect(cache.retainedBytes <= DecodedImageCache.defaultByteLimit)
      for index in 0..<count {
        #expect(
          MediaReferenceResolver.cachedThumbnail(id: "mosaic-shot-\(index)", mediaHash: nil, maxLongEdge: tileEdge) != nil,
          "tile \(index) must not be evicted"
        )
      }

      // Separate bucket keys: a 640 px tile never pollutes the 1,600 px viewer/single key.
      #expect(MediaReferenceResolver.thumbnailCacheKey(id: "mosaic-shot-0", mediaHash: nil, maxLongEdge: tileEdge)
        != MediaReferenceResolver.thumbnailCacheKey(id: "mosaic-shot-0", mediaHash: nil))
      #expect(MediaReferenceResolver.cachedThumbnail(id: "mosaic-shot-0", mediaHash: nil) == nil)

      // Tapping a mosaic tile opens immediately on the cached 640 px tile (no sync 1,600 px hitch)
      // and carries `original` bytes so the viewer upgrades to full 1440x900 off the main actor.
      let attachment = OpenCodeImageAttachment(id: "mosaic-shot-0", data: data, mime: "image/png")
      let preview = try #require(TranscriptImagePreview(attachments: [attachment], selectedID: attachment.id, label: "Tool image"))
      let placeholder = try #require(preview.pages[0].image)
      #expect(Self.pixels(placeholder) == CGSize(width: 640, height: 400))
      #expect(MediaReferenceResolver.cachedThumbnail(id: "mosaic-shot-0", mediaHash: nil) == nil)
      let originalBytes = try #require(preview.pages[0].original)
      let fullImage = try #require(await MediaReferenceResolver.original(data: originalBytes, mediaHash: nil, server: nil))
      #expect(Self.pixels(fullImage) == CGSize(width: 1440, height: 900))

      // Extreme aspect ratios in a mosaic clamp at thumbnailLongEdge (1,600 px).
      let extreme = try #require(ImageDownsampling.mosaicThumbnail(Self.standardPNG(width: 1000, height: 6000)))
      let extremePixels = Self.pixels(extreme)
      #expect(max(extremePixels.width, extremePixels.height) <= CGFloat(ImageDownsampling.thumbnailLongEdge))
    }
  }

  @Test
  func thumbnailDecodeLimiterCancelsQueuedWaitersWithoutLeakingSlots() async {
    let limiter = ThumbnailDecodeLimiter(maxConcurrent: 2)
    #expect(await limiter.acquire())
    #expect(await limiter.acquire())

    let queued = Task { await limiter.acquire() }
    try? await Task.sleep(for: .milliseconds(20))
    queued.cancel()
    #expect(await queued.value == false)

    limiter.release()
    limiter.release()
    #expect(await limiter.acquire())
    limiter.release()

    // A pre-cancelled decode never runs or inserts into DecodedImageCache.
    let cache = DecodedImageCache()
    let data = Self.standardPNG(width: 64, height: 64)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await withDependencies {
        $0.transcriptImageCache = cache
      } operation: {
        await MediaReferenceResolver.decodeThumbnail(
          id: "cancelled-shot",
          data: data,
          mediaHash: nil,
          maxLongEdge: ImageDownsampling.mosaicThumbnailLongEdge
        )
      }
    }
    #expect(await cancelled.value == nil)
    #expect(cache.retainedBytes == 0)
  }

  @Test
  func theFileViewerDecodesAtMostItsPixelBudget() throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "viewer-cap-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    try Self.png(width: 400, height: 200).write(to: url)
    let capped = try #require(ImageDownsampling.viewerImage(contentsOf: url, maxPixels: 20_000))
    let size = Self.pixels(capped)
    #expect(size.width * size.height <= 20_000)
    #expect(abs(size.width / size.height - 2) < 0.02)
    let whole = try #require(ImageDownsampling.viewerImage(contentsOf: url))
    #expect(Self.pixels(whole) == CGSize(width: 400, height: 200))
  }

  // MARK: Viewer pages (MD-8, MD-1)

  @Test
  func pagesCompareImagesByIdentityNeverByPixels() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let render = { UIGraphicsImageRenderer(size: CGSize(width: 2048, height: 2048), format: format).image { _ in } }
    let a = render(), b = render()
    let page = { (image: UIImage) in TranscriptImagePreview.Page(id: "p", image: image, label: "Image") }
    let clock = ContinuousClock()
    let elapsed = clock.measure {
      for _ in 0..<1_000 { #expect(page(a) != page(b)) }
    }
    // PNG-encoding two 2048² images per comparison took ~100 ms each.
    #expect(elapsed < .seconds(1))
    #expect(page(a) == page(a))
    let sameBitmap = UIImage(cgImage: try #require(a.cgImage))
    #expect(page(a) == page(sameBitmap), "one bitmap is one picture")
  }

  @Test
  func theViewerOpensOnTheThumbnailAndTakesTheOriginalOffTheMainActor() async throws {
    let data = Self.png(width: 3200, height: 1800)
    let cache = DecodedImageCache()
    let attachment = OpenCodeImageAttachment(id: "img", data: data, mime: "image/png")
    let preview = try #require(withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      // The row shows the thumbnail first, as a tap would find it.
      _ = MediaReferenceResolver.thumbnail(for: attachment)
      return TranscriptImagePreview(attachments: [attachment], selectedID: "img", label: "Attached image")
    })
    let shown = try #require(preview.pages[0].image)
    #expect(shown.size == CGSize(width: 3200, height: 1800))
    #expect(Self.pixels(shown) == CGSize(width: 1600, height: 900))
    #expect(preview.pages[0].original == data)

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.transcriptImageCache = cache
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    await store.receive(\.originalDecoded)
    let original = try #require(store.state.preview.pages[0].image)
    #expect(Self.pixels(original) == CGSize(width: 3200, height: 1800))
    #expect(original.size == shown.size, "the swap moves nothing")
    #expect(store.state.preview.pages[0].original == nil)
  }

  @Test
  func onlyDistantReloadablePixelsLeaveAndLateLoadsCannotBringThemBack() async throws {
    let bytes = Self.png(width: 80, height: 50), snapshot = UIImage()
    var failed = TranscriptImagePreview.Page(id: "failed", image: snapshot, label: "Thumbnail", reloadBytes: Data([0]))
    failed.originalFailed = true
    let pages: [TranscriptImagePreview.Page] = [
      .init(id: "bytes", image: nil, label: "Original", original: bytes),
      .init(id: "neighbor", image: snapshot, label: "Neighbor", reloadBytes: bytes),
      .init(id: "last", image: snapshot, label: "Image only"), failed,
    ]
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: .init(id: "bytes", pages: pages))) {
      FullscreenViewerFeature()
    }
    #expect(store.state.preview.pages[3].image === snapshot, "The failed original cannot replace its thumbnail")
    await store.send(.task)
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)
    await store.send(.pageSelected("last")) {
      $0.selectedID = "last"
      $0.preview.pages[0].image = nil
      $0.preview.pages[0].original = bytes
    }
    #expect(store.state.preview.pages[1].image === snapshot)
    await store.send(.originalDecoded(pageID: "bytes", snapshot))
    await store.send(.mediaLoaded(pageID: "bytes", .unavailable))
    await store.send(.pageSelected("bytes")) { $0.selectedID = "bytes" }
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    let image = try #require(store.state.selectedPage?.image)
    #expect(Self.pixels(image) == CGSize(width: 80, height: 50))
    #expect(store.state.preview.pages[2].image === snapshot)
    await store.finish()
  }

  // MARK: File chips (MD-9)

  @Test
  func aProbeAsksWithTheHashAsETagAndFetchesNoBytes() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fetches = LockIsolated(0)
    let probes = LockIsolated<[String]>([])
    let client = MediaReferenceClient.live(
      directory: tempDir,
      fetch: { _, _ throws(OpenCodeClientError) in
        fetches.withValue { $0 += 1 }
        return .init(statusCode: 200, data: Data())
      },
      probe: { _, hash throws(OpenCodeClientError) in
        probes.withValue { $0.append(hash) }
        if hash == Self.hashB {
          return .init(
            statusCode: 404,
            data: Data(#"{"_tag":"FileNotFoundError","path":"/api/experimental/media/\(Self.hashB)","message":"Media blob not found"}"#.utf8)
          )
        }
        return .init(statusCode: 304, data: Data())
      },
      notificationCenter: NotificationCenter()
    )
    #expect(await client.probe(Self.server, Self.hashA) == .available)
    #expect(await client.probe(Self.server, Self.hashA) == .available)
    #expect(await client.probe(Self.server, Self.hashB) == .unavailable)
    #expect(await client.probe(Self.server, Self.hashB) == .unavailable)
    #expect(client.isUnavailable(Self.server, hash: Self.hashB))
    #expect(probes.value == [Self.hashA, Self.hashB], "each answer is remembered")
    #expect(fetches.value == 0)

    let fixture = WireFixture { request in
      request.path.hasSuffix(Self.hashB)
        ? .json(status: 404, body: #"{"_tag":"FileNotFoundError","path":"/api/experimental/media/\(Self.hashB)","message":"Media blob not found"}"#)
        : .status(304)
    }
    defer { fixture.close() }
    let live304 = try await MediaReferenceLoader.liveProbe(server: fixture.server, hash: Self.hashA)
    #expect(live304.statusCode == 304)
    let live404 = try await MediaReferenceLoader.liveProbe(server: fixture.server, hash: Self.hashB)
    #expect(live404.statusCode == 404)
    #expect(AgentFileError.isAuthoritativeNotFound(status: live404.statusCode, body: live404.data))
    #expect(fixture.requests.map(\.route) == ["GET /api/experimental/media/\(Self.hashA)", "GET /api/experimental/media/\(Self.hashB)"])
    #expect(fixture.requests[0].headers["If-None-Match"] == "\"\(Self.hashA)\"")
  }

  @Test
  func aPDFChipProbesAndNeverDownloadsItsBytes() async throws {
    let loads = LockIsolated(0)
    let probes = LockIsolated(0)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
    window.isHidden = false
    defer { window.isHidden = true }
    try await withDependencies {
      $0.mediaReferenceClient = MediaReferenceClient(
        cachedData: { _ in nil },
        isUnavailable: { _, _ in false },
        load: { _, _ in
          loads.withValue { $0 += 1 }
          return .loaded(Data(count: 1024))
        },
        probe: { _, _ in
          probes.withValue { $0 += 1 }
          return .unavailable
        }
      )
    } operation: {
      let chip = TranscriptMediaFileChip(
        file: OpenCodeTranscriptFile(id: "f", name: "report.pdf", mime: "application/pdf", mediaHash: Self.hashA),
        corners: .round
      )
      .environment(\.transcriptDragContext, TranscriptDragContext(server: Self.server))
      let host = UIHostingController(rootView: chip)
      host.view.frame = window.bounds
      window.addSubview(host.view)
      defer { host.view.removeFromSuperview() }
      host.view.layoutIfNeeded()
      for _ in 0..<200 where probes.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
      #expect(probes.value == 1)
      #expect(loads.value == 0)
    }
  }

  @Test
  func plainTextIsReadOffTheMainActor() async throws {
    let text = String(repeating: "line\n", count: 40)
    let loaded = try #require(await MediaReferenceResolver.pastedText(mime: "text/plain", data: Data(text.utf8)))
    #expect(loaded.text == text)
    #expect(loaded.summary == PastedTextSummary(text))
    #expect(await MediaReferenceResolver.pastedText(mime: "application/pdf", data: Data(text.utf8)) == nil)
  }

  // MARK: Disk budget (IO-7)

  @Test
  func theDiskTierTrimsLeastRecentlyUsedBlobsPastItsBudget() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-trim-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let hashes = ["c3", "d4", "e5", "f6"].map { String(repeating: $0, count: 32) }
    let fetches = LockIsolated(0)
    let loader = MediaReferenceLoader(
      directory: tempDir,
      maxDiskBytes: 3 * 1024,
      fetch: { _, _ throws(OpenCodeClientError) in
        fetches.withValue { $0 += 1 }
        return .init(statusCode: 200, data: Data(count: 1024))
      },
      notificationCenter: NotificationCenter()
    )
    let onDisk = { (hash: String) in FileManager.default.fileExists(atPath: tempDir.appending(component: "\(hash).blob").path) }

    for hash in hashes.prefix(3) { _ = await loader.load(server: Self.server, hash: hash) }
    #expect(hashes.prefix(3).allSatisfy(onDisk), "at the budget, nothing goes")
    // The oldest is read again from disk, which makes it the newest.
    loader.purgeMemory()
    try await Task.sleep(for: .milliseconds(20))
    _ = await loader.load(server: Self.server, hash: hashes[0])
    #expect(fetches.value == 3)

    _ = await loader.load(server: Self.server, hash: hashes[3])
    #expect(onDisk(hashes[0]) && onDisk(hashes[3]))
    #expect(!onDisk(hashes[1]) && !onDisk(hashes[2]))
    #expect(MediaReferenceLoader.trim(tempDir, to: .max, keeping: "") <= 3 * 1024 / 4 * 3)
  }

  // MARK: Markdown images

  /// Answers a loader's reads by hand, by the last part of their path.
  private final class Reads: @unchecked Sendable {
    typealias Answer = Result<AgentImageResponse, any Error>
    private let state = LockIsolated<(urls: [URL], tags: [String?], active: Int, most: Int)>(([], [], 0, 0))
    private let answers = LockIsolated<[String: Answer]>([:])
    var urls: [URL] { state.value.urls }
    var tags: [String?] { state.value.tags }
    var most: Int { state.value.most }

    func answer(_ name: String, _ answer: Answer) { answers.withValue { $0[name] = answer } }

    func fetch(_ request: URLRequest, _ validators: AgentImageValidators?, onSize: @Sendable (CGSize) -> Void) async throws -> AgentImageResponse {
      let url = try #require(request.url)
      state.withValue {
        $0.urls.append(url)
        $0.tags.append(validators?.entityTag)
        $0.active += 1
        $0.most = max($0.most, $0.active)
      }
      defer { state.withValue { $0.active -= 1 } }
      while true {
        try Task.checkCancellation()
        if let answer = answers.value[url.lastPathComponent] {
          if case let .success(.file(data, _)) = answer, let size = AgentImageHeader.size(of: data) { onSize(size) }
          return try answer.get()
        }
        try await Task.sleep(for: .milliseconds(2))
      }
    }
  }

  private func markdownLoader(
    _ reads: Reads, cache: DecodedImageCache = DecodedImageCache(), disk: MediaThumbnailDiskCache = .disabled,
    sizes: AgentImageSizeCache = .inMemory
  ) -> MarkdownImageLoader {
    MarkdownImageLoader(cache: cache, disk: disk, sizes: sizes, fetch: { request, validators, _, onSize in
      try await reads.fetch(request, validators, onSize: onSize)
    })
  }

  private func markdownImage(_ source: String) -> MarkdownImageSource {
    MarkdownImageSource(source, server: Self.server, directory: "/work/repo")
  }

  @Test
  func aMarkdownImageTakesNoRoomUntilItsThereThenIsRememberedOnDisk() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "markdown-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let disk = MediaThumbnailDiskCache(directory: folder), sizes = AgentImageSizeCache.inMemory
    let reads = Reads(), loader = markdownLoader(reads, disk: disk, sizes: sizes), source = markdownImage("https://example.com/big.png")
    let slot = loader.slot(for: source), token = UUID()
    #expect(!slot.shown.isShown, "no guess before it answers")
    var changes: [(from: CGSize?, to: CGSize?)] = []
    loader.show(source, at: token, .init(isVisible: true, occurrence: "reply", willChange: { old, new in
      #expect(slot.shown == old, "the row hears first")
      changes.append((old.frame, new.frame))
    }))
    reads.answer("big.png", .success(.file(Self.png(width: 4000, height: 3000), .init())))
    #expect(await eventually { slot.shown.phase == .loaded })
    #expect(slot.shown.frame == CGSize(width: 4000, height: 3000))
    #expect(changes.count == 1 && changes[0].from == nil && changes[0].to == CGSize(width: 4000, height: 3000), "it enters once")
    #expect(try Self.pixels(#require(slot.shown.image)).width == CGFloat(ImageDownsampling.markdownThumbnailLongEdge))
    #expect(await eventually { disk.retainedBytes > 0 })

    // Another run: its place is held from the first frame, and its picture comes without the network.
    let later = markdownLoader(reads, disk: disk, sizes: sizes), again = later.slot(for: source)
    #expect(again.shown.frame == CGSize(width: 4000, height: 3000) && again.shown.image == nil)
    later.show(source, at: token, .init(isVisible: true, occurrence: "reply"))
    #expect(await eventually { again.shown.image != nil })
    #expect(reads.urls.count == 1)
  }

  @Test
  func aMarkdownImageThatsGoneOrNoPictureTakesNoRoomAndIsntFetchedAgain() async throws {
    let reads = Reads(), loader = markdownLoader(reads)
    let failures: [(String, Reads.Answer)] = [
      ("gone.png", .failure(AgentImageDownload.Failure.notFound)), ("page.png", .failure(AgentImageDownload.Failure.notImage)),
      ("empty.png", .failure(AgentImageDownload.Failure.empty)), ("cut.png", .success(.file(Data("nothing".utf8), .init()))),
    ]
    for (name, answer) in failures {
      reads.answer(name, answer)
      let source = markdownImage("https://example.com/\(name)"), slot = loader.slot(for: source), token = UUID()
      loader.show(source, at: token, .init(isVisible: true, occurrence: "reply"))
      #expect(await eventually { slot.shown.phase == .missing }, "\(name)")
      #expect(!slot.shown.isShown)
      loader.leave(token)
      loader.show(source, at: token, .init(isVisible: true, occurrence: "reply"))
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(reads.urls.count == failures.count, "scrolling back asks nothing")
    let pairing = markdownImage("https://user:secret@example.com/a.png")
    #expect(pairing.origin == .unreadable)
    // One with too many pixels to unpack is there: a card, never a decode.
    reads.answer("bomb.png", .success(.file(try Self.oversizedPNG(), .init())))
    let bomb = markdownImage("shots/bomb.png"), slot = loader.slot(for: bomb)
    loader.show(bomb, at: UUID(), .init(isVisible: true, occurrence: "reply"))
    #expect(await eventually { slot.shown.phase == .card(AgentFileReference(path: "shots/bomb.png")) })
    #expect(slot.shown.frame == nil && slot.shown.image == nil)
  }

  /// 8,000 pixels square, in a few kilobytes: more than is safe to unpack.
  private static func oversizedPNG() throws -> Data {
    func word(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
    func chunk(_ name: String, _ body: [UInt8]) -> [UInt8] {
      let bytes = Array(name.utf8) + body
      let crc = bytes.reduce(UInt32.max) { crc, byte in
        (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
      }
      return word(UInt32(body.count)) + bytes + word(~crc)
    }
    let rows = 8_000 * (1_000 + 1)
    let deflated = try (Data(count: rows) as NSData).compressed(using: .zlib) as Data
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      + chunk("IHDR", word(8_000) + word(8_000) + [1, 0, 0, 0, 0])
      + chunk("IDAT", [0x78, 0x9C] + deflated + word(UInt32(rows % 65_521) << 16 | 1)) + chunk("IEND", []))
  }

  @Test
  func aMarkdownFileIsReadWhereItsPathSaysAndAskedAboutOncePerReply() async throws {
    let reads = Reads(), loader = markdownLoader(reads), source = markdownImage("shots/final%20cut.png?v=2")
    reads.answer("final cut.png", .success(.file(Self.png(width: 40, height: 30), .init(entityTag: "\"v1\""))))
    let slot = loader.slot(for: source), first = UUID()
    loader.show(source, at: first, .init(isVisible: true, occurrence: "reply-1"))
    #expect(await eventually { slot.shown.phase == .loaded })
    #expect(reads.urls.first?.path == "/api/fs/read/shots/final cut.png")
    // The same reply again asks nothing; another one asks whether it changed.
    loader.show(source, at: first, .init(isVisible: true, occurrence: "reply-1"))
    try await Task.sleep(for: .milliseconds(30))
    #expect(reads.tags == [nil])
    reads.answer("final cut.png", .success(.notModified))
    loader.show(source, at: UUID(), .init(isVisible: true, occurrence: "reply-2"))
    #expect(await eventually { reads.tags.count == 2 })
    #expect(reads.tags == [nil, "\"v1\""])
    #expect(slot.shown.image != nil, "its picture stays up meanwhile")
  }

  @Test
  func aMarkdownFileKeepsItsDownloadedBytesSoTheViewerOnlyRevalidates() async throws {
    let fm = FileManager.default
    let fixture = WireFixture { req in
      let tag = req.headers.first { $0.key.caseInsensitiveCompare("If-None-Match") == .orderedSame }?.value
      return tag == "\"v1\"" ? .status(304) : .status(200)
    }
    defer { fixture.close() }
    let data = Self.png(width: 40, height: 30)
    let file = AgentFileReference(path: "shots/kept.png")
    let directory = "/work/repo"
    let target = try #require(file.target(in: directory))
    let copy = AgentFileLoader.cacheURL(server: fixture.server, absolutePath: target.absolutePath, name: file.name)
    let sidecar = copy.appendingPathExtension("validators")
    defer { try? fm.removeItem(at: copy.deletingLastPathComponent()) }
    let reads = Reads(), loader = markdownLoader(reads)
    let source = MarkdownImageSource("shots/kept.png", server: fixture.server, directory: directory)
    let slot = loader.slot(for: source)
    reads.answer("kept.png", .success(.file(data, .init(entityTag: "\"v1\"", lastModified: "Wed, 01 Jan 2026 00:00:00 GMT"))))
    loader.show(source, at: UUID(), .init(isVisible: true, occurrence: "reply"))
    #expect(await eventually { slot.shown.phase == .loaded })
    #expect(await eventually { fm.fileExists(atPath: copy.path) && fm.fileExists(atPath: sidecar.path) })
    #expect(try Data(contentsOf: copy) == data)
    #expect(try JSONDecoder().decode(AgentFileLoader.Validators.self, from: Data(contentsOf: sidecar))
      == AgentFileLoader.Validators(entityTag: "\"v1\"", lastModified: "Wed, 01 Jan 2026 00:00:00 GMT"))

    let original = try #require(await withDependencies {
      $0.markdownImageLoader = loader
    } operation: {
      await OpenCodeClient.requestMarkdownImageOriginal(fixture.server, directory: directory, source: "shots/kept.png", fallback: nil)
    })
    let sentTag = fixture.requests.first.flatMap { request in
      request.headers.first { $0.key.caseInsensitiveCompare("If-None-Match") == .orderedSame }?.value
    }
    #expect(original.data == data)
    #expect(fixture.requests.count == 1)
    #expect(sentTag == "\"v1\"")
  }

  @Test
  func markdownImagesLoadThreeAtATimeAndStopOnceScrolledAway() async throws {
    let reads = Reads(), loader = markdownLoader(reads)
    let sources = (0..<8).map { markdownImage("https://example.com/\($0).png") }, tokens = sources.map { _ in UUID() }
    for (source, token) in zip(sources, tokens) { loader.show(source, at: token, .init(isVisible: false, occurrence: "reply")) }
    #expect(await eventually { reads.urls.count == 3 })
    let seen = markdownImage("https://example.com/seen.png")
    loader.show(seen, at: UUID(), .init(isVisible: true, occurrence: "reply"))
    try await Task.sleep(for: .milliseconds(30))
    #expect(reads.urls.count == 3)
    for token in tokens { loader.leave(token) }
    #expect(await eventually { reads.urls.count == 4 })
    #expect(reads.urls.last?.lastPathComponent == "seen.png", "what's on screen goes next, and the rest are let go")
    #expect(reads.most == 3)
    #expect(await eventually { loader.activeReads == 1 })
  }

  @Test
  func aDataImageGoesByItsDigestAndOpensAtMostAtTheViewersSize() async throws {
    let data = Self.png(width: 5000, height: 4000), source = "data:image/png;base64," + data.base64EncodedString()
    let key = OpenCodeClient.markdownImageCacheKey(server: Self.server, directory: "/work/repo", source: source)
    #expect(key.utf8.count < 256 && key.contains("|digest:"))
    #expect(key == OpenCodeClient.markdownImageCacheKey(server: Self.server, directory: "/work/repo", source: String(source.map { $0 })))
    #expect(key != OpenCodeClient.markdownImageCacheKey(server: Self.server, directory: "/work/repo", source: source + "AAAA"))
    let short = OpenCodeClient.markdownImageCacheKey(server: Self.server, directory: "/work/repo", source: "docs/a.png")
    #expect(short.hasSuffix("|/work/repo|docs/a.png"))

    let original = try #require(await OpenCodeClient.requestMarkdownImageOriginal(
      Self.server, directory: "/work/repo", source: source, fallback: nil
    ))
    let pixels = Self.pixels(original.image)
    #expect(pixels.width * pixels.height <= CGFloat(ImageDownsampling.viewerMaxPixels) && pixels.width > 3_800)
    #expect(original.data == data, "saved as it came")
  }

  @Test
  func aMarkdownImageOutsideTheFolderWaitsForATap() {
    #expect(markdownImage("/tmp/shots/a.png").isOutside)
    #expect(markdownImage("sandbox:/tmp/shots/a.png").file?.path == "/tmp/shots/a.png")
    for source in ["/work/repo/docs/a.png", "docs/a.png", "https://example.com/a.png"] {
      #expect(!markdownImage(source).isOutside, "\(source)")
    }
  }

  @Test
  func anOutsideMarkdownImageLoadsAutomaticallyAndDefersWhenConstrained() async throws {
    let reads = Reads(), loader = markdownLoader(reads)
    let outside = markdownImage("/tmp/shots/a.png"), slot = loader.slot(for: outside)
    reads.answer("a.png", .failure(AgentImageDownload.Failure.constrained))
    loader.show(outside, at: UUID(), .init(isVisible: true, occurrence: "reply"))
    loader.show(markdownImage("docs/b.png"), at: UUID(), .init(isVisible: true, occurrence: "reply"))
    let file = AgentFileReference(path: "/tmp/shots/a.png")
    #expect(await eventually { slot.shown.phase == .outside(file, isLoading: false) })
    #expect(Set(reads.urls.map(\.lastPathComponent)) == ["a.png", "b.png"], "outside image loads without a tap, anchored to /tmp")
    let aURL = try #require(reads.urls.first { $0.lastPathComponent == "a.png" })
    #expect(URLComponents(url: aURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "location[directory]" })?.value == "/tmp")
    // Tapped while deferred, and it isn't there: it says so rather than vanish under the finger.
    reads.answer("a.png", .failure(AgentImageDownload.Failure.notFound))
    loader.allowOutside(outside)
    #expect(slot.shown.phase == .outside(file, isLoading: true))
    #expect(await eventually { slot.shown.phase == .notFound(file) })
  }

  // MARK: Blocks with nothing to show

  @Test
  func aHiddenBlockLeavesNoGap() {
    let text = OpenCodeMarkdownBlock.Kind.paragraph(AttributedString("Text"))
    let bullet = OpenCodeMarkdownBlock.Kind.listItem(marker: "•", level: 0, AttributedString("Item"))
    let heading = OpenCodeMarkdownBlock.Kind.heading(level: 2, AttributedString("Title"))
    let image = OpenCodeMarkdownBlock.Kind.image(alt: "", source: "a.png"), files = OpenCodeMarkdownBlock.Kind.files([])
    let style = MarkdownStyle()
    func height(_ kinds: [OpenCodeMarkdownBlock.Kind], _ heights: [CGFloat]) -> CGFloat {
      MarkdownFlow(kinds: kinds, style: style).arrange(heights).height
    }
    for (before, after) in [(text, text), (bullet, bullet), (heading, text), (text, heading)] {
      let bare = height([before, after], [20, 20])
      #expect(height([before, image, after], [20, 0, 20]) == bare)
      #expect(height([before, files, image, after], [20, 0, 0, 20]) == bare)
      #expect(height([image, before, after], [0, 20, 20]) == bare, "nothing at the top of the reply")
      #expect(height([before, image, after], [20, 100, 20]) == 140 + style.gap(after: before, before: image) + style.gap(after: image, before: after))
    }
    #expect(height([image, files], [0, 0]) == 0)
    #expect(MarkdownFlow(kinds: [.divider, text], style: style).arrange([0.33, 20]).height > 20, "a hairline is still a block")
    let blocks = [text, image, text].enumerated().map { OpenCodeMarkdownBlock(id: $0.offset, kind: $0.element) }
    #expect(!MarkdownBlocksView.mayBeEmpty(blocks) && MarkdownBlocksView.mayBeEmpty([blocks[1]]))

    // Coming in, it adds its height and the room the others make for it.
    let media = MarkdownMediaHeights()
    func laidOut(_ height: CGFloat) -> CGFloat? { media.laidOut(1, height: height, blocks: blocks, style: style, scope: "reply") }
    #expect(laidOut(0) == nil, "the row was measured with it")
    let grown = height([text, image, text], [20, 100, 20]) - height([text, text], [20, 20])
    #expect(laidOut(100) == grown)
    #expect(laidOut(140) == 40)
    #expect(laidOut(0) == -grown - 40)
  }

  @Test
  func filesShowOnlyOnceTheyreKnownToBeThere() {
    let file = AgentFileReference(path: "demo.mp4")
    let media = ResolvedMedia(reference: AgentFileReference(path: "out/demo.mp4"), kind: .video, isPlayable: true)
    for state in [MediaState.found(media), .deferredOutside(media), .deferredConstrained(nil)] {
      #expect(AgentFileCards.shows(state, isRemembered: false))
    }
    for state in [MediaState.pending, .transient(attempt: 1)] {
      #expect(!AgentFileCards.shows(state, isRemembered: false))
      #expect(AgentFileCards.shows(state, isRemembered: true), "its place is held")
    }
    for state in [MediaState.missing(generation: 0), .unready(tag: nil, generation: 0)] {
      #expect(!AgentFileCards.shows(state, isRemembered: true))
    }

    // Videos named together share a stack; one the phone can't open keeps its card.
    let pdf = AgentFileReference(path: "spec.pdf"), web = AgentFileReference(path: "take.webm"), broken = AgentFileReference(path: "old.mov")
    var unplayable = media
    unplayable.isPlayable = false
    let segments = AgentFileCards.segments(
      for: [file, AgentFileReference(path: "b.mp4"), pdf, web, broken], inlineAudioEnabled: true, inlineVideoEnabled: true,
      resolved: ["demo.mp4": media, "old.mov": unplayable]
    )
    #expect(segments == [
      .videos([.init(file: file, resolved: media), .init(file: AgentFileReference(path: "b.mp4"))]), .strip([pdf, web, broken]),
    ])
  }
}
