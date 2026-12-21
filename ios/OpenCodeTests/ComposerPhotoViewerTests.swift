import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct ComposerPhotoViewerTests {
  private static func jpeg(width: Int, height: Int, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).jpegData(withCompressionQuality: 0.8) { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func photo(_ id: Int, width: Int = 40, height: Int = 30) -> OpenCodeOutgoingAttachment {
    OpenCodeOutgoingAttachment(
      id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", id))!,
      data: jpeg(width: width, height: height),
      mime: "image/jpeg"
    )
  }

  @Test
  func mediaIDsNeverMatchTheAttachmentAndRoundTrip() {
    let id = UUID()
    let mediaID = ComposerPhotoViewer.mediaID(id)
    #expect(mediaID != id.uuidString)
    #expect(ComposerPhotoViewer.attachmentID(mediaID: mediaID) == id)
    #expect(ComposerPhotoViewer.attachmentID(mediaID: id.uuidString) == nil)
  }

  @Test
  func previewPagesThroughEveryPendingPhotoOpenedOnTheTappedOne() throws {
    let first = Self.photo(1, width: 40, height: 30)
    let paste = PastedText.attachment(String(repeating: "line\n", count: 400))
    let second = Self.photo(2, width: 20, height: 50)
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [first, paste, second], selected: second.id))

    #expect(preview.id == ComposerPhotoViewer.mediaID(second.id))
    #expect(preview.pages.map(\.id) == [first, second].map { ComposerPhotoViewer.mediaID($0.id) })
    #expect(preview.pages.map(\.label) == ["Image attachment 1 of 2", "Image attachment 2 of 2"])
    #expect(preview.pages[0].image == nil && preview.pages[0].original == first.data)
    #expect(preview.pages[1].image != nil)
    #expect(preview.pages.allSatisfy { $0.displayTitle == nil }, "Generic labels show no title")
    let size = ByteCountFormatter.string(fromByteCount: Int64(second.data.count), countStyle: .file)
    #expect(preview.pages[1].detail == "JPEG · 20 × 50 · \(size)")
    #expect(ComposerPhotoViewer.preview(attachments: [first], selected: second.id) == nil)
  }

  @Test
  func coldHashDraftJoinsTheGalleryAndLoadsOnlyWhenSelected() async throws {
    let hash = String(repeating: "a", count: 64)
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let first = Self.photo(1), cold = OpenCodeOutgoingAttachment(data: Data(), mime: "image/jpeg", mediaHash: hash)
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [first, cold], selected: first.id, server: server))
    #expect(preview.pages.count == 2)
    #expect(preview.pages[1].image == nil && preview.pages[1].mediaHash == hash)
    let reads = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.mediaReferenceClient.load = { _, hash in
        reads.withValue { $0.append(hash) }
        return .loaded(first.data)
      }
    }
    await store.send(.task)
    #expect(reads.value.isEmpty)
    let id = ComposerPhotoViewer.mediaID(cold.id)
    await store.send(.pageSelected(id)) { $0.selectedID = id }
    await store.withExhaustivity(.off(showSkippedAssertions: false)) {
      await store.receive(\.mediaLoaded)
      await store.receive(\.mediaDecoded)
    }
    #expect(reads.value == [hash] && store.state.selectedPage?.image != nil)
    await store.finish()
  }

  @Test
  func removeHandsThePhotoBackAndPagesOnThenDiscardsTheLast() async throws {
    let photos = [Self.photo(1), Self.photo(2), Self.photo(3)]
    let preview = try #require(ComposerPhotoViewer.preview(attachments: photos, selected: photos[1].id))
    let removed = LockIsolated<[UUID]>([])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(
      initialState: FullscreenViewerFeature.State(preview: preview, isShowingControls: true, allowsRemove: true)
    ) {
      ComposerPhotoViewerFeature { id in removed.withValue { $0.append(id) } }
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }
    let ids = photos.map { ComposerPhotoViewer.mediaID($0.id) }

    // The middle photo goes; the next one takes its place.
    await store.send(.removeTapped) {
      $0.preview = TranscriptImagePreview(id: ids[1], pages: [preview.pages[0], preview.pages[2]])
      $0.selectedID = ids[2]
    }
    await store.receive(\.delegate, .removed(ids[1]))
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)
    #expect(removed.value == [photos[1].id])

    // The last page steps back to the one before it.
    await store.send(.removeTapped) {
      $0.preview = TranscriptImagePreview(id: ids[1], pages: [preview.pages[0]])
      $0.selectedID = ids[0]
    }
    await store.receive(\.delegate, .removed(ids[2]))

    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)

    // The only photo left: the viewer goes without flying home.
    await store.send(.removeTapped) {
      $0.isDiscarded = true
    }
    await store.receive(\.delegate, .removed(ids[0]))
    await store.send(.removeTapped)
    #expect(removed.value == [photos[1].id, photos[2].id, photos[0].id])
    #expect(haptics.value.isEmpty)
  }

  @Test
  func transcriptViewersCannotRemove() async {
    let preview = TranscriptImagePreview(id: "img-1", image: UIImage(), label: "shot.png")
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    }
    #expect(!store.state.allowsRemove)
    await store.send(.removeTapped)
  }

  @Test
  func coldMediaLoadDecodesAsynchronouslyAndCachesResult() async {
    let hashGood = String(repeating: "b", count: 64)
    let hashBad = String(repeating: "c", count: 64)
    let bytes = Self.jpeg(width: 24, height: 18)
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let cache = DecodedImageCache()
    let preview = TranscriptImagePreview(
      id: "open",
      pages: [
        .init(id: "open", image: UIImage(), label: "Open"),
        .init(id: "good", image: nil, label: "Good", mediaHash: hashGood),
        .init(id: "bad", image: nil, label: "Bad", mediaHash: hashBad),
      ],
      server: server
    )
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.transcriptImageCache = cache
      $0.mediaReferenceClient.load = { _, hash in
        .loaded(hash == hashGood ? bytes : Data([0x00, 0x01]))
      }
    }

    await store.send(.pageSelected("good")) { $0.selectedID = "good" }
    await store.receive(\.mediaLoaded)
    #expect(store.state.selectedPage?.image == nil)
    await store.withExhaustivity(.off(showSkippedAssertions: false)) {
      await store.receive(\.mediaDecoded)
    }
    let decoded = store.state.selectedPage?.image
    #expect(decoded != nil)
    #expect(cache.image(forKey: CachedImage.cacheKey(id: "good", mediaHash: hashGood)) === decoded)

    await store.send(.pageSelected("bad")) { $0.selectedID = "bad" }
    await store.receive(\.mediaLoaded)
    await store.receive(\.mediaDecoded) {
      $0.preview.pages[2].loadFailed = true
    }
    await store.finish()
  }

  @Test
  func offlineMediaHashLoadsCachedDataOffMainAndHandlesMissAndWarmHit() async throws {
    let hashWarm = String(repeating: "d", count: 64)
    let hashCold = String(repeating: "e", count: 64)
    let hashMiss = String(repeating: "f", count: 64)
    let bytes = Self.jpeg(width: 20, height: 20)
    let warmImage = try #require(UIImage(data: bytes))
    let cache = DecodedImageCache()
    cache.insert(warmImage, forKey: CachedImage.cacheKey(id: "warm", mediaHash: hashWarm))
    let cachedReads = LockIsolated<[(hash: String, onMain: Bool)]>([])
    let preview = TranscriptImagePreview(
      id: "warm",
      pages: [
        .init(id: "warm", image: nil, label: "Warm", mediaHash: hashWarm),
        .init(id: "cold", image: nil, label: "Cold", mediaHash: hashCold),
        .init(id: "miss", image: nil, label: "Miss", mediaHash: hashMiss),
      ],
      server: nil
    )
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.transcriptImageCache = cache
      $0.mediaReferenceClient.cachedData = { hash in
        cachedReads.withValue { $0.append((hash, Thread.isMainThread)) }
        return hash == hashCold ? bytes : nil
      }
    }
    // TestStore redirects Swift's global executor to the main thread by default;
    // disable it here so the @concurrent hop off MainActor is actually observed.
    store.useMainSerialExecutor = false

    await store.send(.task) {
      $0.preview.pages[0].image = warmImage
    }
    #expect(cachedReads.value.isEmpty)

    await store.send(.pageSelected("cold")) { $0.selectedID = "cold" }
    await store.withExhaustivity(.off(showSkippedAssertions: false)) {
      await store.receive(\.mediaDecoded)
    }
    #expect(store.state.selectedPage?.image != nil)
    #expect(cache.image(forKey: CachedImage.cacheKey(id: "cold", mediaHash: hashCold)) === store.state.selectedPage?.image)
    #expect(cachedReads.value.first?.hash == hashCold && cachedReads.value.first?.onMain == false)

    await store.send(.pageSelected("miss")) { $0.selectedID = "miss" }
    await store.receive(\.mediaLoaded) {
      $0.preview.pages[2].isUnavailable = true
    }
    await store.finish()
  }
}

extension FullscreenViewerFeatureTests {
  @Test
  func disappearedCancelsInFlightPageLoadAndOriginalDecode() async {
    let hashLoad = String(repeating: "1", count: 64)
    let hashOrig = String(repeating: "2", count: 64)
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let (loadStarted, loadStartedCont) = AsyncStream.makeStream(of: Void.self)
    let (origStarted, origStartedCont) = AsyncStream.makeStream(of: Void.self)
    let (loadGate, loadGateCont) = AsyncStream.makeStream(of: MediaReferenceLoadResult.self)
    let (origGate, origGateCont) = AsyncStream.makeStream(of: MediaReferenceLoadResult.self)
    defer {
      loadGateCont.finish()
      origGateCont.finish()
    }
    let loadCancelled = LockIsolated(false)
    let origCancelled = LockIsolated(false)
    let preview = TranscriptImagePreview(
      id: "open",
      pages: [
        .init(id: "open", image: UIImage(), label: "Open"),
        .init(id: "p-load", image: nil, label: "Load", mediaHash: hashLoad),
        .init(id: "p-orig", image: nil, label: "Original", mediaHash: hashOrig, original: Data()),
      ],
      server: server
    )
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.mediaReferenceClient.cachedData = { _ in nil }
      $0.mediaReferenceClient.load = { _, hash in
        if hash == hashLoad {
          loadStartedCont.yield()
          return await withTaskCancellationHandler {
            for await result in loadGate { return result }
            return .unavailable
          } onCancel: { loadCancelled.setValue(true) }
        }
        origStartedCont.yield()
        return await withTaskCancellationHandler {
          for await result in origGate { return result }
          return .unavailable
        } onCancel: { origCancelled.setValue(true) }
      }
    }

    var loadIter = loadStarted.makeAsyncIterator()
    await store.send(.pageSelected("p-load")) { $0.selectedID = "p-load" }
    _ = await loadIter.next()
    await store.send(.disappeared)
    await store.finish()
    #expect(loadCancelled.value)

    var origIter = origStarted.makeAsyncIterator()
    await store.send(.pageSelected("p-orig")) { $0.selectedID = "p-orig" }
    _ = await origIter.next()
    await store.send(.disappeared)
    await store.finish()
    #expect(origCancelled.value)
  }

  @Test
  func disappearedKeepsPageLoadAndOriginalAliveWhileDrawing() async {
    let hashLoad = String(repeating: "3", count: 64)
    let hashOrig = String(repeating: "4", count: 64)
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let (loadStarted, loadStartedCont) = AsyncStream.makeStream(of: Void.self)
    let (origStarted, origStartedCont) = AsyncStream.makeStream(of: Void.self)
    let (loadGate, loadGateCont) = AsyncStream.makeStream(of: MediaReferenceLoadResult.self)
    let (origGate, origGateCont) = AsyncStream.makeStream(of: MediaReferenceLoadResult.self)
    defer {
      loadGateCont.finish()
      origGateCont.finish()
    }
    let loadCancelled = LockIsolated(false)
    let origCancelled = LockIsolated(false)
    let preview = TranscriptImagePreview(
      id: "open",
      pages: [
        .init(id: "open", image: UIImage(), label: "Open"),
        .init(id: "p-load", image: nil, label: "Load", mediaHash: hashLoad),
        .init(id: "p-orig", image: nil, label: "Original", mediaHash: hashOrig, original: Data()),
      ],
      server: server
    )
    var initial = FullscreenViewerFeature.State(preview: preview)
    initial.drawing = ImageDrawingFeature.State(image: UIImage())
    let store = TestStore(initialState: initial) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.mediaReferenceClient.cachedData = { _ in nil }
      $0.mediaReferenceClient.load = { _, hash in
        if hash == hashLoad {
          loadStartedCont.yield()
          return await withTaskCancellationHandler {
            for await result in loadGate { return result }
            return .unavailable
          } onCancel: { loadCancelled.setValue(true) }
        }
        origStartedCont.yield()
        return await withTaskCancellationHandler {
          for await result in origGate { return result }
          return .unavailable
        } onCancel: { origCancelled.setValue(true) }
      }
    }

    var loadIter = loadStarted.makeAsyncIterator()
    await store.send(.pageSelected("p-load")) { $0.selectedID = "p-load" }
    _ = await loadIter.next()
    await store.send(.disappeared)
    for _ in 0..<20 { await Task.yield() }
    #expect(!loadCancelled.value)
    loadGateCont.yield(.unavailable)
    await store.receive(\.mediaLoaded) {
      $0.preview.pages[1].isUnavailable = true
    }

    var origIter = origStarted.makeAsyncIterator()
    await store.send(.pageSelected("p-orig")) { $0.selectedID = "p-orig" }
    _ = await origIter.next()
    await store.send(.disappeared)
    for _ in 0..<20 { await Task.yield() }
    #expect(!origCancelled.value)
    origGateCont.yield(.unavailable)
    await store.receive(\.originalDecoded) {
      $0.preview.pages[2].originalFailed = true
      $0.preview.pages[2].loadFailed = true
    }
    await store.finish()
  }
}
