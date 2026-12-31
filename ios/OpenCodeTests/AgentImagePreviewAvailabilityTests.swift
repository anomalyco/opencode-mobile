import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// What image previews do when a miss reaches `MediaAvailability`.
@MainActor
struct AgentImagePreviewAvailabilityTests {
  private let server = OpenCodeServer(url: "https://box", username: "opencode", password: "pw")
  private let file = AgentFileReference(path: "shot.png")
  private let request = URLRequest(url: URL(string: "http://lab/api/fs/read/shot.png")!)
  private var key: AgentImagePreviews.Key { .init(server: server.persistenceID, path: "/game/shot.png") }

  private func makePreviews(
    availability: MediaAvailability,
    loader: AgentImagePreviewReadTests.Loader,
    prober: (@Sendable (URLRequest, String?) async throws -> AgentImageProbeResult)? = nil
  ) -> AgentImagePreviews {
    withDependencies {
      $0.mediaAvailability = availability
    } operation: {
      AgentImagePreviewReadTests.makePreviews(loader: loader, sleep: { _ in }, prober: prober)
    }
  }

  private func state(_ availability: MediaAvailability) -> MediaState {
    availability.state(for: file, server: server, directory: "/game")
  }

  private func source(fallbackPaths: [String] = []) -> AgentImagePreviews.Source {
    .init(server: server, file: file, directory: "/game", fallbackPaths: fallbackPaths)
  }

  private func sighting(_ occurrence: String = "reply-1") -> AgentImageSighting {
    AgentImageSighting(key: key, occurrence: occurrence)
  }

  @Test func aTransientMissIsRetriedWithBackoffInsteadOfHidden() async throws {
    let reads = LockIsolated<[String]>([])
    let availability = MediaAvailability(checker: MediaChecker(read: { read in
      reads.withValue { $0.append(read.target?.absolutePath ?? read.reference.path) }
      return .unavailable(canRetry: true)
    }))
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source()
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { loader.count == 2 }
    #expect(loader.count == 2, "the existing backoff asks again")
    #expect(previews.entry(key).phase != .missing, "a transient miss doesn't hide it")
    #expect(reads.value.isEmpty, "the direct read that just 404ed is skipped")
    await settle { self.state(availability) == .transient(attempt: 1) }
    #expect(state(availability) == .transient(attempt: 1))
    try #require(loader.take("shot.png")).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
    previews.hide(sighting())
  }

  @Test func aFoundSamePathIsntOverwrittenByAStale404() async throws {
    let availability = MediaAvailability(checker: MediaChecker(read: { _ in .missing }))
    let loader = AgentImagePreviewReadTests.Loader()
    availability.record(
      .found(ResolvedMedia(reference: file, kind: .image, pixelSize: CGSize(width: 40, height: 30))),
      for: file, server: server, directory: "/game"
    )
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source()
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { loader.count == 2 }
    #expect(loader.count == 2, "it tries again later instead of spinning or hiding")
    #expect(previews.entry(key).phase != .missing)
    await settle { self.state(availability).media != nil }
    #expect(state(availability).media != nil, "the found answer stays")
    try #require(loader.take("shot.png")).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
    previews.hide(sighting())
  }

  @Test func repeated404sOnALoadedImageSettleItMissing() async throws {
    let availability = MediaAvailability(checker: MediaChecker(read: { _ in .missing }))
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source()
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    await settle { self.state(availability).media != nil }

    previews.show(sighting("reply-2"), request: request)
    for _ in 0..<4 {
      await settle { loader.waiting.contains { $0.request.url?.path.hasSuffix("shot.png") == true } }
      try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
      await settle()
    }
    await settle { previews.entry(key).phase == .missing }
    #expect(previews.entry(key).phase == .missing, "a deleted image stops showing stale pixels")
    await settle { self.state(availability).isMissing }
    #expect(state(availability).isMissing, "and the found answer is corrected")
  }

  @Test func aTooLargeCardIsntDemotedByA404Recheck() async throws {
    let availability = MediaAvailability(checker: MediaChecker(read: { _ in .missing }))
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source()
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.tooLarge)
    await settle { previews.entry(key).phase == .unavailable }
    await settle { self.state(availability).media != nil }

    previews.show(sighting("reply-2"), request: request)
    await settle { loader.count == 2 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle()
    #expect(previews.entry(key).phase == .unavailable, "the file card stays")
    #expect(state(availability).media != nil, "and its found answer stays")
  }

  @Test func aLowDataModeCandidateResolvesAndLoadsAfterTap() async throws {
    let reads = LockIsolated<[String]>([])
    let availability = MediaAvailability(
      checker: MediaChecker(read: { read in
        reads.withValue { $0.append(read.target?.absolutePath ?? read.reference.path) }
        return .found(ResolvedMedia(reference: read.reference, kind: read.reference.kind))
      }),
      shouldDefer: { true }
    )
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = makePreviews(
      availability: availability, loader: loader,
      prober: { _, _ in .size(CGSize(width: 40, height: 30), entityTag: nil) }
    )
    previews.box(key).source = source(fallbackPaths: ["/game/out/shot.png"])
    previews.allow(key)
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { loader.count == 2 }
    #expect(previews.box(key).resolved?.path == "out/shot.png")
    #expect(previews.entry(key).phase != .missing, "a deferred answer doesn't hide it")
    #expect(reads.value == ["/game/out/shot.png"])
    await settle { !self.state(availability).isMissing }
    #expect(!state(availability).isMissing)
    try #require(loader.waiting.first).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
    previews.hide(sighting())
  }

  @Test func aLowDataModeDeferralWithoutMediaDoesntHideTheImage() async throws {
    let availability = MediaAvailability(
      checker: MediaChecker(read: { _ in .constrained }),
      shouldDefer: { true }
    )
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source(fallbackPaths: ["/game/out/shot.png"])
    previews.allow(key)
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { self.state(availability) == .deferredConstrained(nil) }
    #expect(state(availability) == .deferredConstrained(nil), "the deferred state stays")
    #expect(!state(availability).isMissing)
    #expect(previews.entry(key).phase != .missing)
    #expect(loader.count == 1, "no retry is scheduled for a deferred check")
  }

  @Test func aNoAnswerAfterAGenerationBumpRetriesInsteadOfHiding() async throws {
    let availability = MediaAvailability(checker: MediaChecker(read: { _ in .unavailable(canRetry: true) }))
    let loader = AgentImagePreviewReadTests.Loader()
    availability.record(.missing(generation: 0), for: file, server: server, directory: "/game")
    availability.bumpGeneration(serverID: server.persistenceID, directory: "/game")
    let previews = makePreviews(availability: availability, loader: loader)
    previews.box(key).source = source()
    previews.show(sighting(), request: request)
    await settle { loader.count == 1 }
    try #require(loader.take("shot.png")).continuation.resume(throwing: AgentImageDownload.Failure.notFound)
    await settle { loader.count == 2 }
    #expect(loader.count == 2, "the failed lookup after the bump is retried")
    #expect(previews.entry(key).phase != .missing, "a transient lookup doesn't re-hide it")
    try #require(loader.waiting.first).continuation.resume(returning: .file(AgentImagePreviewReadTests.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
    previews.hide(sighting())
  }
}
