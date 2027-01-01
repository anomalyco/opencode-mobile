import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

/// Shapes first: a header probe as soon as a reply names an image.
@MainActor
struct AgentImageProbeTests {
  final class Prober: @unchecked Sendable {
    struct Call {
      var request: URLRequest
      var entityTag: String?
      var continuation: CheckedContinuation<AgentImageProbeResult, any Error>
    }
    private let lock = NSLock()
    private var pending: [Call] = []
    private(set) var count = 0

    func probe(_ request: URLRequest, _ tag: String?) async throws -> AgentImageProbeResult {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          count += 1
          pending.append(Call(request: request, entityTag: tag, continuation: continuation))
        }
      }
    }

    func take() -> Call? { lock.withLock { pending.isEmpty ? nil : pending.removeFirst() } }
  }

  let prober = Prober()
  let gate = AgentImagePreviewReadTests.Gate()
  let sizes = AgentImageSizeCache.inMemory
  let previews: AgentImagePreviews
  let key = AgentImagePreviews.Key(server: "s", path: "/game/render.png")
  let request = URLRequest(url: URL(string: "http://lab/api/fs/read/render.png")!)

  init() {
    let prober = prober, gate = gate
    previews = AgentImagePreviews(
      sizes: sizes,
      loader: { _, _, _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() },
      decoder: { UIImage(data: $0) },
      sleep: { _ in await gate.wait() },
      prober: { try await prober.probe($0, $1) }
    )
  }

  @Test func theProbesShapeArrivesBeforeAnyPixels() async throws {
    var revised = 0
    previews.onLayoutChange = { _ in revised += 1 }
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    #expect(previews.entry(key).size == nil, "held: no shape yet")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 640, height: 360), entityTag: "\"v1\""))
    await settle { previews.entry(key).size != nil }
    #expect(previews.entry(key).size == CGSize(width: 640, height: 360))
    #expect(previews.entry(key).phase == .waiting, "pixels are read separately")
    #expect(!previews.entry(key).overdue)
    #expect(revised == 1, "one layout change: the image enters")
    #expect(sizes.size(for: key) == CGSize(width: 640, height: 360))
    #expect(sizes.entityTag(for: key) == "\"v1\"")
  }

  @Test func eachImageIsProbedOncePerRun() async {
    previews.probe(key, request: request)
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    await settle()
    #expect(prober.count == 1)
    // No answer isn't one: it may be asked again.
    prober.take()?.continuation.resume(returning: .unknown)
    await settle()
    #expect(previews.entry(key) == .init(), "and says nothing about the file")
    previews.probe(key, request: request)
    await settle { prober.count == 2 }
    #expect(prober.count == 2)
  }

  @Test func onlyAnImageTheServerHasBegunToSendGetsAPlaceholder() async throws {
    var revised = 0
    previews.onLayoutChange = { _ in revised += 1 }
    previews.probe(key, request: request)
    previews.show(AgentImageSighting(key: key, occurrence: "reply"), request: request)
    await settle { prober.count == 1 }
    await gate.open()
    await settle()
    #expect(!previews.entry(key).overdue && AgentImagePreviews.isHeld(previews.entry(key)), "silence: nothing shows, however long")
    #expect(revised == 0)
    // Its headers came, so it's there, but not its shape.
    previews.headersArrived(key)
    await settle { previews.entry(key).overdue }
    #expect(previews.entry(key).overdue, "a placeholder stands in")
    #expect(revised == 1)
    // The shape lands late: one more change, the placeholder takes it.
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 300, height: 600), entityTag: nil))
    await settle { previews.entry(key).size != nil }
    #expect(previews.entry(key).size == CGSize(width: 300, height: 600))
    #expect(revised == 2)
  }

  @Test func aShapeInTimeNeverShowsAPlaceholder() async throws {
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 4, height: 3), entityTag: nil))
    await settle { previews.entry(key).size != nil }
    await gate.open()
    await settle()
    #expect(!previews.entry(key).overdue)
  }

  @Test func aMissingFileIsNotFoundFromItsProbe() async throws {
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle { previews.entry(key).phase == .missing }
    #expect(previews.entry(key).phase == .missing)
  }

  @Test func aRememberedImageThatsGoneForgetsItsShape() async throws {
    sizes.store(CGSize(width: 640, height: 360), for: key)
    var revised = 0
    previews.onLayoutChange = { _ in revised += 1 }
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    try #require(prober.take()).continuation.resume(throwing: AgentImageDownload.Failure.empty)
    await settle { previews.entry(key).phase == .missing }
    #expect(previews.entry(key) == .init(phase: .missing), "a file with nothing in it is as good as gone")
    #expect(revised == 1, "one collapse")
    #expect(sizes.size(for: key) == nil, "and never again")
  }

  @Test func aMissingImageAppearsOnceItsWritten() async throws {
    let (loader, prober, previews) = makeProbeHarness()
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.show(sighting, request: request)
    await settle { loader.count == 1 }
    loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { previews.entry(key).phase == .missing }
    #expect(prober.count == 0)
    previews.recheckMissing(serverID: "another", directory: nil)
    previews.recheckMissing(serverID: "s", directory: nil)
    await settle { prober.count == 1 }
    #expect(prober.count == 1)
    #expect(previews.entry(key).phase == .missing, "still nothing until it answers")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: nil))
    await settle { loader.count == 2 }
    #expect(previews.entry(key).size == CGSize(width: 40, height: 30), "it enters at its own shape")
    loader.take("render.png")?.continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func aProbeWithNoRequestIsAskedAgainWhenItsFileCanBeRead() async throws {
    let (_, prober, previews) = makeProbeHarness()
    let box = previews.box(key)
    let server = OpenCodeServer(url: "https://box", username: "opencode", password: "pw")
    box.source = .init(server: server, file: AgentFileReference(path: "~/shot.png"), directory: "/srv/app")
    previews.probe(key, request: request)
    await settle()
    #expect(prober.count == 0)
    #expect(!box.isProbed, "a probe with no request is asked again")
    box.source = .init(server: server, file: AgentFileReference(path: "~/shot.png"), directory: "/Users/kit/app")
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    #expect(prober.count == 1)
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: nil))
    await settle()
  }

  @Test func aStalledImageIsLookedForAgain() async throws {
    let loader = AgentImagePreviewReadTests.Loader(), prober = Prober()
    let previews = AgentImagePreviewReadTests.makePreviews(
      loader: loader, sleep: { _ in }, prober: { try await prober.probe($0, $1) }
    )
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.show(sighting, request: request)
    for _ in 0..<4 {
      await settle { loader.waiting.contains { $0.request.url?.path.hasSuffix("render.png") == true } }
      loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
      await settle()
    }
    #expect(previews.entry(key).phase == .stalled)
    previews.recheckMissing(serverID: "s", directory: nil)
    await settle {
      prober.count == 1 && loader.waiting.contains { $0.request.url?.path.hasSuffix("render.png") == true }
    }
    #expect(prober.count == 1, "its shape is asked for again")
    #expect(loader.calls("render.png") >= 2, "and its pixels")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: nil))
    try #require(loader.take("render.png")).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
    previews.hide(sighting)
  }

  @Test func anExhaustedWaitingProbeIsLookedForAgain() async throws {
    let prober = Prober()
    let previews = AgentImagePreviewReadTests.makePreviews(
      loader: AgentImagePreviewReadTests.Loader(), sleep: { _ in }, prober: { try await prober.probe($0, $1) }
    )
    let server = OpenCodeServer(url: "https://box", username: "opencode", password: "pw")
    previews.box(key).source = .init(server: server, file: AgentFileReference(path: "render.png"), directory: "/game")
    let shapes = Task { await previews.shapes([key]) }
    for attempt in 0..<4 {
      await settle { prober.count == attempt + 1 }
      try #require(prober.take()).continuation.resume(returning: .unknown)
      await settle()
    }
    await settle { previews.box(key).probeFailures == AgentImagePreviews.retryDelays.count }
    #expect(prober.count == 4)
    #expect(previews.entry(key).phase == .waiting)
    previews.recheckMissing(serverID: "s", directory: nil)
    await settle { prober.count == 5 }
    #expect(prober.count == 5, "the exhausted probe is tried again")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: nil))
    await settle { previews.entry(key).size != nil }
    shapes.cancel()
    await shapes.value
  }

  @Test func anExhaustedWaitingProbeIsLookedForAgainWithARememberedShape() async throws {
    let sizes = AgentImageSizeCache.inMemory
    sizes.store(CGSize(width: 64, height: 48), for: key)
    let prober = Prober()
    let previews = AgentImagePreviewReadTests.makePreviews(
      sizes: sizes, loader: AgentImagePreviewReadTests.Loader(), sleep: { _ in },
      prober: { try await prober.probe($0, $1) }
    )
    let server = OpenCodeServer(url: "https://box", username: "opencode", password: "pw")
    previews.box(key).source = .init(server: server, file: AgentFileReference(path: "render.png"), directory: "/game")
    let shapes = Task { await previews.shapes([key]) }
    for attempt in 0..<4 {
      await settle { prober.count == attempt + 1 }
      try #require(prober.take()).continuation.resume(returning: .unknown)
      await settle()
    }
    await settle { previews.box(key).probeFailures == AgentImagePreviews.retryDelays.count }
    #expect(previews.entry(key).size == CGSize(width: 64, height: 48))
    #expect(previews.entry(key).phase == .waiting)
    previews.recheckMissing(serverID: "s", directory: nil)
    await settle { prober.count == 5 }
    #expect(prober.count == 5, "the exhausted probe is tried again even with a remembered shape")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: nil))
    await settle { previews.entry(key).size == CGSize(width: 40, height: 30) }
    shapes.cancel()
    await shapes.value
  }

  @Test func aRememberedShapeIsRevalidatedByItsETag() async throws {
    sizes.store(CGSize(width: 640, height: 360), for: key)
    sizes.store(entityTag: "\"v1\"", for: key)
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    let call = try #require(prober.take())
    #expect(call.entityTag == "\"v1\"")
    #expect(previews.entry(key).size == CGSize(width: 640, height: 360), "shown at once at its remembered shape")
    // The file changed shape since: the new one replaces it.
    call.continuation.resume(returning: .size(CGSize(width: 360, height: 640), entityTag: "\"v2\""))
    await settle { previews.entry(key).size?.width == 360 }
    #expect(previews.entry(key).size == CGSize(width: 360, height: 640))
    #expect(sizes.entityTag(for: key) == "\"v2\"")
  }

  private func makeProbeHarness(
    sizes: AgentImageSizeCache = .inMemory,
    gate: AgentImagePreviewReadTests.Gate? = nil
  ) -> (loader: AgentImagePreviewReadTests.Loader, prober: Prober, previews: AgentImagePreviews) {
    let loader = AgentImagePreviewReadTests.Loader(), prober = Prober()
    let previews = AgentImagePreviewReadTests.makePreviews(
      sizes: sizes,
      loader: loader,
      sleep: { _ in
        if let gate { await gate.wait() } else { try await Task.sleep(for: .seconds(60)) }
      },
      prober: { try await prober.probe($0, $1) }
    )
    return (loader, prober, previews)
  }

  @Test func aLateProbeNeverOverridesANewerRead() async throws {
    let sizes = AgentImageSizeCache.inMemory
    let (loader, prober, previews) = makeProbeHarness(sizes: sizes)
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.probe(key, request: request)
    previews.show(sighting, request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    // The file was overwritten: the read's header (version B) arrives first.
    let read = try #require(loader.take("render.png"))
    read.onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).size != nil }
    // The probe that started earlier answers with version A, then a 404.
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: "\"a\""))
    await settle()
    #expect(previews.entry(key).size == CGSize(width: 30, height: 40), "the newer read's shape stays")
    #expect(sizes.entityTag(for: key) == nil, "no old validator paired with the new shape")
    read.continuation.resume(returning: .file(AgentImagePreviewReadTests.blue, .init(entityTag: "\"b\"")))
    await settle { previews.entry(key).phase == .loaded }
    #expect(sizes.size(for: key) == CGSize(width: 30, height: 40))
    #expect(sizes.entityTag(for: key) == "\"b\"")
  }

  @Test func aProbe404AfterANewerReadIsIgnored() async throws {
    let (loader, prober, previews) = makeProbeHarness()
    previews.probe(key, request: request)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-1"), request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    try #require(loader.take("render.png")).onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).size != nil }
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle()
    #expect(previews.entry(key).phase == .loading, "the file the read is getting exists")
  }

  @Test func aNewerReadsHeaderOverridesAProbes404() async throws {
    let (loader, prober, previews) = makeProbeHarness()
    previews.probe(key, request: request)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-1"), request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    // The probe found nothing; the file appears, and the read's header says so.
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle { previews.entry(key).phase == .missing }
    let read = try #require(loader.take("render.png"))
    read.onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).phase != .missing }
    #expect(previews.entry(key).phase == .loading)
    #expect(previews.entry(key).size == CGSize(width: 30, height: 40))
    read.continuation.resume(returning: .file(AgentImagePreviewReadTests.blue, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func anImageNeverConfirmedStaysOutAndAConfirmedOneKeepsItsPlace() async throws {
    let gate = AgentImagePreviewReadTests.Gate()
    let (loader, prober, previews) = makeProbeHarness(gate: gate)
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.probe(key, request: request)
    previews.show(sighting, request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .unknown)
    // Every read fails: nobody ever said it's there.
    await gate.open()
    for _ in 0..<4 {
      await settle { loader.waiting.count == 1 }
      loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
      await settle()
    }
    #expect(previews.entry(key).phase == .stalled)
    #expect(AgentImagePreviews.isHeld(previews.entry(key)), "no placeholder, no card")
    // A later reply names it; this time it begins to arrive, then the link drops.
    previews.hide(sighting)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-2"), request: request)
    await settle { loader.waiting.count == 1 }
    previews.headersArrived(key)
    await settle { previews.entry(key).overdue }
    loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
    await settle()
    #expect(!AgentImagePreviews.isHeld(previews.entry(key)), "a placeholder stands in, not nothing")
  }

  @Test func aGalleryDrawsTwelveAndCountsTheRest() {
    let sizes = AgentImageSizeCache.inMemory
    let server = OpenCodeServer(url: "https://example.invalid", username: "", password: "")
    let files = (0..<30).map { AgentFileReference(path: "shots/\($0).png") }
    for file in files { sizes.store(CGSize(width: 640, height: 480), for: .init(server: server.persistenceID, path: "/game/" + file.path)) }
    let previews = AgentImagePreviews(sizes: sizes), row = InlineImageRow()
    let layout = previews.gallery("reply").current(
      .init(files: files, server: server, directory: "/game", gathering: false, usesCarousel: false),
      row: row, gap: 0, availability: nil, fallbackPaths: []
    )
    #expect(layout.segments == [.run(Array(0..<12))], "remembered shapes: there from the first frame")
    #expect(layout.overflow?.tile == 11 && layout.overflow?.count == 18)
    #expect(layout.probes.count == 24)
    #expect(layout.tiles.values.reduce(0) { $0 + ($1.corners.contains(.layerMinXMinYCorner) ? 1 : 0) } == 1)
  }

  @Test func aProbeAsksForTheFirstBytesOnly() async throws {
    // The live probe's request, built but never sent.
    var request = request
    request.setValue("bytes=0-\(AgentImageProbe.bytes - 1)", forHTTPHeaderField: "Range")
    #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-131071")
    let configuration = OpenCodeTransport.liveValue.media.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.timeoutIntervalForRequest == 20)
    #expect(configuration.httpMaximumConnectionsPerHost == RotatingPools.connectionsPerHost)
  }
}
