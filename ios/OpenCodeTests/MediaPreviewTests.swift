import ComposableArchitecture
import CryptoKit
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct MediaLinkSpeedTests {
  /// A 40 KB copy at so many kilobits a second.
  private func speed(_ kilobits: Double..., from speed: MediaLinkSpeed = .init()) -> MediaLinkSpeed {
    var speed = speed
    for value in kilobits { speed.measured(bytes: 40_000, seconds: 320 / value) }
    return speed
  }

  @Test func theFirstImageDecidesAndOneBadOneDoesNot() {
    #expect(speed(230).pace == .slow)
    #expect(speed(700).pace == .normal)
    #expect(speed(5000, 300).pace == .normal)
    #expect(speed(5000, 300, 300).pace == .slow)
    #expect(speed(5000, 300, 5000, 300).pace == .normal)
  }

  @Test func aLinkNearTheLimitDoesNotSwitchBackAndForth() {
    let slow = speed(230)
    #expect(speed(600, 600, 600, from: slow).pace == .slow)
    #expect(speed(900, from: slow).pace == .unknown, "one image alone decides")
    #expect(speed(900, 600, from: slow).pace == .slow)
    #expect(speed(900, 900, from: slow).pace == .normal)
  }

  @Test func anotherLinkStartsOverAndSmallAnswersSayNothing() {
    var changed = speed(230)
    changed.linkChanged()
    #expect(speed(600, from: changed).pace == .normal)
    var small = MediaLinkSpeed()
    small.measured(bytes: 1000, seconds: 1)
    #expect(small.pace == .unknown)
  }
}

struct MediaPreviewLoaderTests {
  private static let server = OpenCodeServer(url: "https://previews.example", username: "", password: "")

  /// A server whose answers the test gives out one by one.
  private final class Desk: Sendable {
    let waiting = LockIsolated<[(id: String, answer: CheckedContinuation<MediaPreviewLoader.Reply, any Error>)]>([])
    let asked = LockIsolated<[String]>([])
    let cancelled = LockIsolated<[String]>([])

    func fetch(_ hash: String, _ size: MediaPreviewSize) async throws -> MediaPreviewLoader.Reply {
      let id = "\(hash)-\(size.rawValue)"
      asked.withValue { $0.append(id) }
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { answer in waiting.withValue { $0.append((id, answer)) } }
      } onCancel: {
        cancelled.withValue { $0.append(id) }
        waiting.withValue { waiting in
          waiting.filter { $0.id == id }.forEach { $0.answer.resume(throwing: CancellationError()) }
          waiting.removeAll { $0.id == id }
        }
      }
    }

    /// Answers the oldest request, after `kilobits` a second.
    func answer(_ kilobits: Double = 10_000, bytes: Int = 40_000) {
      waiting.withValue { waiting in
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().answer.resume(
          returning: .init(status: 200, body: Data(count: bytes), seconds: Double(bytes) * 8 / 1000 / kilobits))
      }
    }
  }

  private func loader(_ desk: Desk, priority: MediaPriority = .init(), clock: any Clock<Duration> = TestClock(), constrained: LockIsolated<Bool> = .init(false)) -> MediaPreviewLoader {
    MediaPreviewLoader(directory: nil, priority: priority, clock: clock, isConstrained: { constrained.value }) { _, hash, size in
      try await desk.fetch(hash, size)
    }
  }

  private func load(_ loader: MediaPreviewLoader, _ hash: String, requested: Bool = false, held: LockIsolated<[Bool]> = .init([])) -> Task<MediaPreviewLoader.Answer, Never> {
    Task {
      await loader.load(server: Self.server, hash: hash, size: .medium, isRequested: requested) { event in
        if case let .held(value) = event { held.withValue { $0.append(value) } }
      }
    }
  }

  private func answer(_ reply: MediaPreviewLoader.Reply, count: LockIsolated<Int> = .init(0)) async -> MediaPreviewLoader.Answer {
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: ImmediateClock(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      return count.value > 1 ? .init(status: 200, body: Data([1])) : reply
    }
    return await loader.load(server: Self.server, hash: "a", size: .medium)
  }

  nonisolated fileprivate struct Case: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var reply: MediaPreviewLoader.Reply
    var means: MediaPreviewLoader.Answer
    var asks = 1

    init(_ name: String, _ status: Int, _ body: String = "", isImage: Bool = false, retryAfter: TimeInterval? = nil, means: MediaPreviewLoader.Answer, asks: Int = 1) {
      testDescription = name
      reply = .init(status: status, body: Data(body.utf8), isImage: isImage, retryAfter: retryAfter)
      self.means = means
      self.asks = asks
    }
  }

  nonisolated fileprivate static let cases = [
    Case("a drawing", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"undecodable","bytes":6}"#, means: .onlyOriginal),
    Case("an image as small as a copy", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"original_smaller","bytes":70}"#, means: .original),
    Case("more pixels than are decoded", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"too_large","bytes":900000}"#, means: .onlyOriginal),
    Case("a server that can't make any", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"unsupported","bytes":125000}"#, means: .original),
    Case("a reason this app doesn't know", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"moving","bytes":125000}"#, means: .onlyOriginal),
    Case("nothing shows it", 404, #"{"_tag":"FileNotFoundError","message":"Media blob not found"}"#, means: .gone),
    Case("a server without the route", 404, means: .original),
    Case("a page for a route it doesn't know", 200, "<!doctype html>", means: .original),
    Case("off", 503, #"{"_tag":"ServiceUnavailableError","reason":"disabled"}"#, means: .original),
    Case("off, with a time to come back", 503, #"{"reason":"disabled"}"#, retryAfter: 5, means: .original),
    Case("off, without a reason", 503, means: .original),
    Case("busy", 503, #"{"_tag":"ServiceUnavailableError","reason":"busy"}"#, retryAfter: 5, means: .loaded(Data([1])), asks: 2),
    Case("busy, without a time", 503, #"{"reason":"busy"}"#, means: .loaded(Data([1])), asks: 2),
    Case("busy, without a reason", 503, retryAfter: 5, means: .loaded(Data([1])), asks: 2),
    Case("failing once", 500, means: .loaded(Data([1])), asks: 2),
    Case("not allowed", 401, means: .failed),
  ]

  /// What the app makes of each of the server's answers.
  @Test(arguments: cases)
  fileprivate func everyAnswerMeansWhatTheContractSays(_ item: Case) async {
    let count = LockIsolated(0)
    #expect(await answer(item.reply, count: count) == item.means)
    #expect(count.value == item.asks)
  }

  @Test(arguments: [500, 503]) func aServerThatStaysBusyLeavesTheOriginal(status: Int) async {
    let count = LockIsolated(0)
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: ImmediateClock(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      return .init(status: status, body: Data(#"{"reason":"busy"}"#.utf8), retryAfter: 1)
    }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .onlyOriginal)
    #expect(count.value == 1 + MediaPreviewLoader.maxWaits)
  }
  @Test func aServerWithoutCopiesIsAskedOnce() async {
    let count = LockIsolated(0)
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      return .init(status: 404)
    }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .original)
    #expect(await loader.load(server: Self.server, hash: "b", size: .medium) == .original)
    #expect(count.value == 1)
  }

  @Test func oneAloneThenAFewAtATime() async {
    let desk = Desk(), loader = loader(desk)
    let loads = ["a", "b", "c", "d", "e"].map { load(loader, $0) }
    #expect(await eventually { desk.asked.value.count == 1 })
    try? await Task.sleep(for: .milliseconds(30))
    #expect(desk.asked.value.count == 1, "nothing is known about the link yet")
    desk.answer()
    #expect(await eventually { desk.asked.value.count == 4 })
    try? await Task.sleep(for: .milliseconds(30))
    #expect(desk.waiting.value.count == MediaPreviewLoader.maxActive)
    while desk.asked.value.count < 5 || !desk.waiting.value.isEmpty { desk.answer(); await Task.yield() }
    for load in loads { #expect(await load.value == .loaded(Data(count: 40_000))) }
  }

  @Test func whatScrolledAwayIsStopped() async {
    let desk = Desk(), loader = loader(desk)
    let first = load(loader, "a"), alsoFirst = load(loader, "a")
    #expect(await eventually { desk.asked.value.count == 1 })
    let second = load(loader, "b")
    first.cancel()
    _ = await first.value
    #expect(desk.cancelled.value.isEmpty, "another view still waits for it")
    alsoFirst.cancel()
    _ = await alsoFirst.value
    #expect(await eventually { desk.cancelled.value == ["a-640w"] && desk.asked.value.last == "b-640w" })
    desk.answer()
    #expect(await second.value == .loaded(Data(count: 40_000)))
  }

  @Test func textGoesFirstAndRepliesLeaveOneAtATime() async {
    let desk = Desk(), priority = MediaPriority(), loader = loader(desk, priority: priority), session = NSObject()
    priority.set(session, isReading: true)
    let loads = ["a", "b", "c"].map { load(loader, $0) }
    try? await Task.sleep(for: .milliseconds(30))
    #expect(desk.asked.value.isEmpty)
    priority.set(session, isReading: false, isReplying: true)
    #expect(await eventually { desk.asked.value.count == 1 })
    desk.answer()
    #expect(await eventually { desk.asked.value.count == 2 })
    try? await Task.sleep(for: .milliseconds(30))
    #expect(desk.waiting.value.count == 1)
    priority.set(session, isReading: false, isReplying: false)
    #expect(await eventually { desk.asked.value.count == 3 })
    desk.answer(); desk.answer()
    for load in loads { _ = await load.value }
  }

  @Test func onASlowLinkImagesWaitForATapAndGoOnWhenItRecovers() async {
    let clock = TestClock(), desk = Desk(), loader = loader(desk, clock: clock), held = LockIsolated<[Bool]>([])
    let first = load(loader, "a")
    #expect(await eventually { desk.asked.value.count == 1 })
    let second = load(loader, "b", held: held), third = load(loader, "c")
    desk.answer(230)
    _ = await first.value
    #expect(await eventually { held.value.last == true })
    #expect(desk.asked.value.count == 1)
    // A tap loads that one and no other.
    await loader.request(server: Self.server, hash: "b")
    #expect(await eventually { desk.asked.value.last == "b-640w" })
    desk.answer(230)
    #expect(await second.value == .loaded(Data(count: 40_000)))
    #expect(desk.asked.value.count == 2)
    // The smallest copy of one that waits shows that the link is back.
    let fourthHeld = LockIsolated<[Bool]>([]), fourth = load(loader, "d", held: fourthHeld)
    #expect(await eventually { fourthHeld.value.last == true })
    await clock.advance(by: MediaPreviewLoader.probeInterval)
    #expect(await eventually { desk.asked.value.last == "c-320w" })
    desk.answer(5000, bytes: 2500)
    #expect(await eventually { desk.asked.value.last == "d-320w" }, "2.5 KB can't tell")
    desk.answer(5000, bytes: 9000)
    #expect(await eventually { desk.asked.value.last == "c-640w" })
    desk.answer(5000)
    #expect(await eventually { desk.asked.value.last == "d-640w" })
    desk.answer(5000)
    _ = await fourth.value
    #expect(await third.value == .loaded(Data(count: 40_000)))
    #expect(await loader.speed.pace == .normal)
  }

  @Test func lowDataModeWaitsForATapAndNeverProbes() async {
    let clock = TestClock(), desk = Desk(), constrained = LockIsolated(true), held = LockIsolated<[Bool]>([])
    let loader = loader(desk, clock: clock, constrained: constrained)
    let waiting = load(loader, "a", held: held)
    #expect(await eventually { held.value.last == true })
    await clock.advance(by: .seconds(120))
    #expect(desk.asked.value.isEmpty)
    constrained.setValue(false)
    await loader.linkChanged()
    #expect(await eventually { held.value.last == false && desk.asked.value == ["a-640w"] })
    desk.answer()
    #expect(await waiting.value == .loaded(Data(count: 40_000)))
  }

  @Test func aCutDownloadGoesOnWhenTheServerAnswersAgain() async {
    let count = LockIsolated(0), server = OpenCodeServer(url: "https://cut.example", username: "", password: "")
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: TestClock(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      if count.value == 1 { throw URLError(.networkConnectionLost) }
      return .init(status: 200, body: Data([1]))
    }
    let load = Task { await loader.load(server: server, hash: "a", size: .medium) }
    #expect(await eventually { count.value == 1 })
    try? await Task.sleep(for: .milliseconds(30))
    #expect(count.value == 1)
    ServerContact.shared.heard(from: server.persistenceID)
    #expect(await load.value == .loaded(Data([1])))
  }

  @Test func copiesStayOnThePhoneAndGoWithTheirImage() async throws {
    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let replies = LockIsolated<[MediaPreviewLoader.Reply]>([.init(status: 200, body: Data([1, 2])), .init(status: 404, body: Data(#"{"_tag":"FileNotFoundError"}"#.utf8))])
    let loader = MediaPreviewLoader(directory: folder, priority: .init(), isConstrained: { false }) { _, _, _ in replies.withValue { $0.removeFirst() } }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .loaded(Data([1, 2])))
    #expect(await loader.load(server: Self.server, hash: "a", size: .small) == .loaded(Data([1, 2])), "a larger one will do")
    #expect(await loader.load(server: Self.server, hash: "a", size: .large) == .gone)
    #expect(await loader.stored("a", .small) == nil)
  }
}

/// With Compact Image Previews, a smaller copy never passes for the original.
@MainActor
struct MediaOriginalTests {
  private static let server = OpenCodeServer(url: "https://originals.example", username: "", password: "")
  nonisolated private static let png = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
  private static let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()

  private func picture(_ side: CGFloat) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    }
  }

  private func dependencies(_ values: inout DependencyValues, original: MediaReferenceLoadResult, cache: DecodedImageCache, constrained: Bool = false) {
    let copy = picture(64)
    values.experimentalFeatures = .enabling([.compactImagePreviews])
    values.transcriptImageCache = cache
    values.mediaPreviews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { constrained }) { _, _, _ in .init(status: 200, body: copy) }
    values.mediaReferenceClient.load = { _, _ in Issue.record("Loaded as with the experiment off"); return .failed }
    values.mediaReferenceClient.original = { _, _ in original }
    values.mediaReferenceClient.cachedSize = { _ in CGSize(width: 640, height: 640) }
  }

  @Test func aTileShowsACopyAtTheOriginalsSize() async throws {
    let cache = DecodedImageCache()
    let attachment = OpenCodeImageAttachment(id: "i", mediaHash: Self.hash, pixelWidth: 640, pixelHeight: 640)
    try await withDependencies { dependencies(&$0, original: .failed, cache: cache) } operation: {
      let image = try #require(try? await MediaReferenceResolver.loadImage(server: Self.server, attachment: attachment, preview: .init(isRequested: false)).get())
      #expect(abs(image.size.width - 640) < 1)
      #expect(image.scale < 1, "which tells the viewer that there is an original")
      let page = MediaReferenceResolver.viewerPage(id: "i", data: Data(), mediaHash: Self.hash, needsPixels: true)
      #expect(page?.image != nil && page?.original != nil)
      #expect(MediaReferenceResolver.cachedData(Self.hash) == nil)
    }
  }

  private func viewer(_ original: MediaReferenceLoadResult, constrained: Bool = false, saved: LockIsolated<[CGSize]>) -> TestStoreOf<FullscreenViewerFeature> {
    let preview = UIImage(data: picture(64))!
    let page = TranscriptImagePreview.Page(id: "i", image: preview, label: "Image", mediaHash: Self.hash, original: Data())
    let store = TestStore(
      initialState: FullscreenViewerFeature.State(preview: .init(id: "i", pages: [page], server: Self.server))
    ) { FullscreenViewerFeature() } withDependencies: {
      dependencies(&$0, original: original, cache: DecodedImageCache(), constrained: constrained)
      $0.photoSave.saveImage = { image in saved.withValue { $0.append(image.size) } }
      $0.haptics = .testValue
    }
    store.exhaustivity = .off
    return store
  }

  @Test func savingTakesTheOriginalOrFails() async {
    let saved = LockIsolated<[CGSize]>([])
    let store = viewer(.loaded(Self.png), saved: saved)
    await store.send(.saveTapped)
    await store.receive(\.saveFinished, true)
    #expect(saved.value == [CGSize(width: 1, height: 1)])
    let failing = viewer(.failed, saved: saved)
    await failing.send(.task)
    await failing.receive(\.originalDecoded)
    #expect(failing.state.selectedPage?.original != nil, "so the next Save asks again")
    await failing.send(.saveTapped)
    await failing.receive(\.saveFinished, false)
    #expect(saved.value.count == 1, "the copy on screen wasn't saved instead")
  }

  @Test func onASlowLinkTheOriginalWaitsUntilSomeoneLooksCloser() async {
    let store = viewer(.loaded(Self.png), constrained: true, saved: .init([]))
    await store.send(.task)
    await store.receive(\.previewDecoded)
    await store.finish()
    #expect(store.state.selectedPage?.original != nil)
    await store.send(.zoomed(pageID: "i"))
    await store.receive(\.originalDecoded)
    #expect(store.state.selectedPage?.original == nil)
    #expect(store.state.selectedPage?.image?.size == CGSize(width: 1, height: 1))
  }

  @Test func offNothingUsesCopies() async {
    let loads = LockIsolated(0)
    await withDependencies {
      $0.experimentalFeatures = .enabling([])
      $0.transcriptImageCache = DecodedImageCache()
      $0.mediaPreviews = MediaPreviewLoader(directory: nil, isConstrained: { true }) { _, _, _ in Issue.record("Asked for a copy"); return .init(status: 404) }
      $0.mediaReferenceClient.load = { _, _ in loads.withValue { $0 += 1 }; return .loaded(Self.png) }
    } operation: {
      let result = await MediaReferenceResolver.loadImage(
        server: Self.server, attachment: .init(id: "i", mediaHash: Self.hash), preview: .init(isRequested: false))
      #expect((try? result.get()) != nil)
      #expect(!MediaReferenceResolver.usesPreviews(Self.hash, server: Self.server))
      #expect(await MediaReferenceResolver.isTurn(of: .init(id: "i", mediaHash: Self.hash), at: .away, server: Self.server), "loads once mounted")
    }
    #expect(loads.value == 1)
  }

  @Test func anOriginalIsWhatItsNameSays() async {
    let fixture = WireFixture { _ in .json(status: 200, body: "something else") }
    defer { fixture.close() }
    let loader = MediaReferenceLoader(directory: nil, notificationCenter: NotificationCenter())
    #expect(await loader.original(server: fixture.server, hash: Self.hash) == .failed)
    #expect(await loader.stored(Self.hash) == nil)
  }

  /// The first servers with copies send no size, or none for this image.
  @Test func aCopyShowsWithoutASizeFromTheServer() async throws {
    let attachment = OpenCodeImageAttachment(id: "i", mediaHash: Self.hash)
    #expect(MediaPreviewSize.fitting(maxLongEdge: 1600, aspect: attachment.aspectRatio) == .large)
    try await withDependencies {
      dependencies(&$0, original: .failed, cache: DecodedImageCache())
      $0.mediaReferenceClient.cachedSize = { _ in nil }
    } operation: {
      let image = try #require(try? await MediaReferenceResolver.loadImage(server: Self.server, attachment: attachment, preview: .init(isRequested: false)).get())
      #expect(abs(image.size.width - 64) < 1 && abs(image.size.height - 64) < 1)
      #expect(image.scale < 1)
    }
    #expect(MediaLoadingPlaceholder.title(attachment, .init(waitsForLink: true), size: .medium) == "Load image, up to 64 kB")
    #expect(MediaLoadingPlaceholder.title(attachment, .init(failure: .needsTap), size: .medium) == "Load image")
  }

  /// An image that only exists whole loads like before, unless the link holds images back.
  @Test(arguments: [false, true]) func anImageWithoutCopiesWaitsOnlyOnASlowLink(isConstrained: Bool) async {
    let loads = LockIsolated(0)
    let load = { (isRequested: Bool) in
      await withDependencies {
        dependencies(&$0, original: .failed, cache: DecodedImageCache())
        $0.mediaPreviews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { isConstrained }) { _, _, _ in
          .init(status: 422, body: Data(#"{"reason":"undecodable"}"#.utf8))
        }
        $0.mediaReferenceClient.load = { _, _ in loads.withValue { $0 += 1 }; return .loaded(Self.png) }
      } operation: {
        await MediaReferenceResolver.loadImage(server: Self.server, attachment: .init(id: "i", mediaHash: Self.hash), preview: .init(isRequested: isRequested))
      }
    }
    if isConstrained {
      // Low Data Mode asks for nothing until a tap.
      #expect((try? await load(true).get()) != nil)
    } else {
      #expect((try? await load(false).get()) != nil)
    }
    #expect(loads.value == 1)
  }

  /// A server without the route costs one extra request, however many images there are.
  @Test func anOlderServerIsAskedForACopyOnceAndSendsOriginals() async {
    let hashes = (0..<6).map { String(repeating: "\($0)a", count: 32) }
    let png = Self.png
    let loads = LockIsolated(0)
    let fixture = WireFixture { _ in .status(404) }
    defer { fixture.close() }
    let previews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { false })
    await withDependencies {
      $0.experimentalFeatures = .enabling([.compactImagePreviews])
      $0.transcriptImageCache = DecodedImageCache()
      $0.mediaPreviews = previews
      $0.mediaReferenceClient.load = { _, _ in loads.withValue { $0 += 1 }; return .loaded(png) }
    } operation: {
      for hash in hashes {
        let result = await MediaReferenceResolver.loadImage(server: fixture.server, attachment: .init(id: hash, mediaHash: hash), preview: .init(isRequested: false))
        #expect((try? result.get()) != nil)
      }
    }
    #expect(fixture.requests.map(\.path) == ["/api/experimental/media/\(hashes[0])/1280w"])
    #expect(loads.value == hashes.count)
  }
}

/// An original that was cut goes on where it stopped.
struct BlobDownloadTests {
  private static let blob = String(repeating: "0123456789", count: 200)
  private static let hash = SHA256.hash(data: Data(blob.utf8)).map { String(format: "%02x", $0) }.joined()
  private static let held = 700

  enum Server: CaseIterable {
    case ranges, ignoresRange, refusesRange, sendsAnotherPart
  }

  @Test(arguments: Server.allCases) func goesOnWithWhatItHolds(_ server: Server) async throws {
    let blob = Self.blob, held = Self.held, count = LockIsolated(0)
    let rest = String(blob.dropFirst(held))
    let fixture = WireFixture { request in
      count.withValue { $0 += 1 }
      if count.value == 1 { return .open(status: 200, body: String(blob.prefix(held))) }
      guard request.headers["Range"] != nil else { return .json(status: 200, body: blob) }
      switch server {
      case .ranges: return .json(status: 206, body: rest, headers: ["Content-Range": "bytes \(held)-\(blob.count - 1)/\(blob.count)"])
      case .ignoresRange: return .json(status: 200, body: blob)
      case .refusesRange: return .status(416)
      case .sendsAnotherPart: return .json(status: 206, body: blob, headers: ["Content-Range": "bytes 0-\(blob.count - 1)/\(blob.count)"])
      }
    }
    defer { fixture.close() }
    let download = BlobDownload()
    let cut = Task { try? await download.bytes(server: fixture.server, hash: Self.hash) }
    #expect(await eventually(wallClock: true) { download.held.count == held })
    cut.cancel()
    #expect(await cut.value == nil)
    #expect(try await download.bytes(server: fixture.server, hash: Self.hash) == Data(blob.utf8))
    let requests = fixture.requests
    #expect(requests[0].headers["Range"] == nil)
    #expect(requests[1].headers["Range"] == "bytes=\(held)-")
    #expect(requests[1].headers["If-Range"] == "\"\(Self.hash)\"")
    #expect(requests.count == (server == .ranges || server == .ignoresRange ? 2 : 3))
  }
}