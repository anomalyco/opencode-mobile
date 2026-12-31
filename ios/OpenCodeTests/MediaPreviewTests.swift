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

  @Test func aSingleJitterySmallCopyDoesNotMarkTheLinkSlow() {
    var jitter = MediaLinkSpeed()
    jitter.measured(bytes: 16 * 1024, seconds: 0.35)
    #expect(jitter.pace == .unknown)
    jitter.measured(bytes: 20 * 1024, seconds: 0.1)
    #expect(jitter.pace == .normal)

    var sustained = MediaLinkSpeed()
    sustained.measured(bytes: 16 * 1024, seconds: 0.35)
    sustained.measured(bytes: 16 * 1024, seconds: 0.35)
    #expect(sustained.pace == .slow)

    var tiny = MediaLinkSpeed()
    tiny.measured(bytes: 7 * 1024, seconds: 0.2)
    tiny.measured(bytes: 7 * 1024, seconds: 0.2)
    #expect(tiny.pace == .unknown)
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
    func answer(_ kilobits: Double? = 10_000, bytes: Int = 40_000, isImage: Bool = true) {
      waiting.withValue { waiting in
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().answer.resume(
          returning: .init(status: 200, body: Data(count: bytes), isImage: isImage, seconds: kilobits.map { Double(bytes) * 8 / 1000 / $0 }))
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
        if case let .held(value, _) = event { held.withValue { $0.append(value) } }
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
    Case("a server that can't make any", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"unsupported","bytes":125000}"#, means: .noPreviews),
    Case("a reason this app doesn't know", 422, #"{"_tag":"MediaVariantUnavailableError","reason":"moving","bytes":125000}"#, means: .onlyOriginal),
    Case("nothing shows it", 404, #"{"_tag":"FileNotFoundError","message":"Media blob not found"}"#, means: .gone),
    Case("a server without the route", 404, means: .noPreviews),
    Case("a page for a route it doesn't know", 200, "<!doctype html>", means: .noPreviews),
    Case("off", 503, #"{"_tag":"ServiceUnavailableError","service":"media_blob","message":"Media blobs are off"}"#, means: .noPreviews),
    Case("busy", 503, #"{"_tag":"ServiceUnavailableError","service":"media_blob","message":"Busy"}"#, retryAfter: 5, means: .loaded(Data([1])), asks: 2),
    Case("something else that is off", 503, #"{"_tag":"ServiceUnavailableError","service":"database"}"#, means: .loaded(Data([1])), asks: 2),
    Case("a proxy without its server", 503, "<!doctype html>", means: .loaded(Data([1])), asks: 2),
    Case("a gateway failing once", 502, means: .loaded(Data([1])), asks: 2),
    Case("too many at once", 429, means: .loaded(Data([1])), asks: 2),
    Case("failing on this image", 500, means: .onlyOriginal),
    Case("not allowed", 401, means: .failed),
  ]

  /// What the app makes of each of the server's answers.
  @Test(arguments: cases)
  fileprivate func everyAnswerMeansWhatTheContractSays(_ item: Case) async {
    let count = LockIsolated(0)
    #expect(await answer(item.reply, count: count) == item.means)
    #expect(count.value == item.asks)
  }

  @Test(arguments: [504, 503]) func aServerThatStaysBusyLeavesTheOriginal(status: Int) async {
    let count = LockIsolated(0)
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: ImmediateClock(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      return .init(status: status, retryAfter: 1)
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
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .noPreviews)
    #expect(await loader.load(server: Self.server, hash: "b", size: .medium) == .noPreviews)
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
    let tapped = load(loader, "b", requested: true)
    #expect(await eventually { desk.asked.value.last == "b-640w" })
    desk.answer(230)
    #expect(await second.value == .loaded(Data(count: 40_000)))
    #expect(await tapped.value == .loaded(Data(count: 40_000)))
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
    #expect(await loader.speed(for: Self.server).pace == .normal)
  }

  @Test func aCancelledRequestDoesNotLoadForAnUnrequestedWaiter() async {
    let desk = Desk(), constrained = LockIsolated(true), loader = loader(desk, constrained: constrained)
    let held = LockIsolated<[Bool]>([])
    let busy = load(loader, "a", requested: true)
    #expect(await eventually { desk.asked.value == ["a-640w"] })
    let tile = load(loader, "b", held: held)
    #expect(await eventually { held.value.last == true })
    let viewer = load(loader, "b", requested: true)
    #expect(await eventually { held.value.last == false })
    viewer.cancel()
    _ = await viewer.value
    #expect(await eventually { held.value.last == true })
    desk.answer()
    _ = await busy.value
    try? await Task.sleep(for: .milliseconds(30))
    #expect(desk.asked.value == ["a-640w"])
    tile.cancel()
    _ = await tile.value
  }

  @Test func anAnswerFromThePreviousLinkDoesNotSetTheNewSpeed() async {
    let desk = Desk(), loader = loader(desk)
    let first = load(loader, "a")
    #expect(await eventually { desk.asked.value == ["a-640w"] })
    await loader.linkChanged()
    desk.answer(100)
    _ = await first.value
    #expect(await loader.speed(for: Self.server).pace == .unknown)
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

  /// What can't pass isn't asked for again, and what can isn't asked for without end.
  @Test(arguments: [(URLError.Code.networkConnectionLost, 1 + MediaPreviewLoader.maxCuts), (.serverCertificateUntrusted, 1), (.badURL, 1)])
  func aRequestThatKeepsFailingEnds(code: URLError.Code, asks: Int) async {
    let count = LockIsolated(0)
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: ImmediateClock(), isConstrained: { false }) { _, _, _ in
      count.withValue { $0 += 1 }
      throw URLError(code)
    }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .failed)
    #expect(count.value == asks)
  }

  @Test func cutsAndABusyServerCountApart() async {
    let steps = LockIsolated<[Int?]>([nil, 503, nil, 502, nil, 200])
    let loader = MediaPreviewLoader(directory: nil, priority: .init(), clock: ImmediateClock(), isConstrained: { false }) { _, _, _ in
      #expect(NetworkRetry.currentPolicy == .once, "the loader does the retrying")
      guard let status = steps.withValue({ $0.removeFirst() }) else { throw URLError(.networkConnectionLost) }
      return .init(status: status, body: Data([1]))
    }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .loaded(Data([1])))
    #expect(steps.value.isEmpty)
  }

  @Test func moreThanACopyCanBeIsNoCopy() async throws {
    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let loader = MediaPreviewLoader(directory: folder, priority: .init(), isConstrained: { false }) { _, _, size in
      .init(status: 200, body: Data(count: size.maxBytes + 1))
    }
    #expect(await loader.load(server: Self.server, hash: "a", size: .medium) == .onlyOriginal)
    #expect(await loader.stored("a", .small) == nil)
  }

  @Test func onlyWhatCanTellSaysHowFastTheLinkIs() async {
    let desk = Desk(), loader = loader(desk)
    func answered(_ hashes: [String], _ kilobits: Double?, bytes: Int) async {
      let loads = hashes.map { load(loader, $0) }
      #expect(await eventually { desk.waiting.value.count == hashes.count })
      for _ in hashes { desk.answer(kilobits, bytes: bytes) }
      for load in loads { _ = await load.value }
    }
    await answered(["a"], nil, bytes: 40_000)
    #expect(await loader.speed(for: Self.server).pace == .unknown, "the system gave no times")
    await answered(["b"], 5000, bytes: 40_000)
    #expect(await loader.speed(for: Self.server).pace == .normal)
    // Three times 2 KB is still a few packets.
    await answered(["c", "d", "e"], 50, bytes: 2000)
    #expect(await loader.speed(for: Self.server).pace == .normal)
  }

  @Test func aProbeThatGetsAPageFindsAServerWithoutCopies() async {
    let clock = TestClock(), desk = Desk(), loader = loader(desk, clock: clock), held = LockIsolated<[Bool]>([])
    let first = load(loader, "a")
    #expect(await eventually { desk.asked.value.count == 1 })
    let second = load(loader, "b", held: held), third = load(loader, "c")
    desk.answer(230)
    _ = await first.value
    #expect(await eventually { held.value.last == true })
    await clock.advance(by: MediaPreviewLoader.probeInterval)
    #expect(await eventually { desk.asked.value.last == "b-320w" })
    desk.answer(5000, bytes: 9000, isImage: false)
    #expect(await second.value == .noPreviews)
    #expect(await third.value == .noPreviews)
    #expect(await loader.speed(for: Self.server).pace == .slow)
  }

  @Test func aSlowServerDoesNotHoldAnotherAndProbesDuringAReply() async {
    let clock = TestClock(), desk = Desk(), priority = MediaPriority(), loader = loader(desk, priority: priority, clock: clock)
    let other = OpenCodeServer(url: "https://fast.example", username: "", password: "")
    let held = LockIsolated<[Bool]>([]), session = NSObject()
    let first = load(loader, "a")
    #expect(await eventually { desk.asked.value == ["a-640w"] })
    let waiting = load(loader, "b", held: held)
    desk.answer(230)
    _ = await first.value
    #expect(await eventually { held.value.last == true })

    let fast = Task { await loader.load(server: other, hash: "c", size: .medium) }
    #expect(await eventually { desk.asked.value.last == "c-640w" })
    desk.answer(5000)
    #expect(await fast.value == .loaded(Data(count: 40_000)))
    #expect(await loader.speed(for: other).pace == .normal)
    #expect(await loader.speed(for: Self.server).pace == .slow)

    priority.set(session, isReading: false, isReplying: true)
    await clock.advance(by: MediaPreviewLoader.probeInterval)
    #expect(await eventually { desk.asked.value.last == "b-320w" })
    desk.answer(5000, bytes: 9000)
    #expect(await eventually { desk.asked.value.last == "b-640w" })
    desk.answer(5000)
    #expect(await waiting.value == .loaded(Data(count: 40_000)))
  }

  /// Text that starts to load while the link is probed goes first here too.
  @Test func aProbeStopsForText() async {
    let clock = TestClock(), desk = Desk(), priority = MediaPriority(), loader = loader(desk, priority: priority, clock: clock)
    let held = LockIsolated<[Bool]>([]), session = NSObject()
    let first = load(loader, "a")
    #expect(await eventually { desk.asked.value.count == 1 })
    let waiting = [load(loader, "b", held: held), load(loader, "c")]
    desk.answer(230)
    _ = await first.value
    #expect(await eventually { held.value.last == true })
    await clock.advance(by: MediaPreviewLoader.probeInterval)
    #expect(await eventually { desk.asked.value.last == "b-320w" })
    priority.set(session, isReading: true)
    desk.answer(5000, bytes: 2500)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(desk.asked.value.last == "b-320w")
    waiting.forEach { $0.cancel() }
  }

  /// One that hangs doesn't hide the reads after it.
  @Test func aStuckReadIsOverForThoseThatFollow() async {
    let priority = MediaPriority(longestRead: .milliseconds(100)), changes = LockIsolated(0), stuck = NSObject(), next = NSObject()
    priority.onChange { changes.withValue { $0 += 1 } }
    priority.set(stuck, isReading: true)
    #expect(changes.value == 1)
    #expect(await eventually(wallClock: true) { !priority.isReading })
    priority.set(next, isReading: true)
    #expect(changes.value == 2)
    priority.set(next, isReading: false)
    #expect(changes.value == 3)
  }

  /// A gateway's page isn't the server's answer, and each try finds the address anew.
  @Test func onlyAnAnswerFromTheServerCountsAsOne() async throws {
    let status = LockIsolated(503), routes = LockIsolated(0), invalidated = LockIsolated(0)
    let fixture = WireFixture(scheme: "http") { _ in
      status.value == 0 ? .failure(.cannotConnectToHost) : .json(status: status.value, body: "x", headers: ["Content-Type": "image/webp"])
    }
    defer { fixture.close() }
    let server = fixture.server, url = try #require(URL(string: server.url))
    try await withDependencies {
      $0.serverLink.route = { server in routes.withValue { $0 += 1 }; return server }
      $0.serverLink.invalidate = { _, _ in invalidated.withValue { $0 += 1 } }
    } operation: {
      _ = try await MediaPreviewLoader.liveFetch(server: server, hash: String(repeating: "a", count: 64), size: .small)
      #expect(!ServerContact.shared.hasAnsweredHTTPOrigin(url))
      status.setValue(200)
      let reply = try await MediaPreviewLoader.liveFetch(server: server, hash: String(repeating: "a", count: 64), size: .small)
      #expect(reply.isImage && ServerContact.shared.hasAnsweredHTTPOrigin(url))
      status.setValue(0)
      await #expect(throws: OpenCodeClientError.self) {
        try await MediaPreviewLoader.liveFetch(server: server, hash: String(repeating: "a", count: 64), size: .small)
      }
    }
    #expect(routes.value == 3 && invalidated.value == 1)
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
      $0.mediaExport.savePhotoData = { data, _ in saved.withValue { $0.append(UIImage(data: data)?.size ?? .zero) } }
      $0.mediaExport.savePhotoImage = { image in saved.withValue { $0.append(image.size) } }
      $0.continuousClock = ImmediateClock()
      $0.haptics = .testValue
    }
    store.exhaustivity = .off
    return store
  }

  @Test func savingTakesTheOriginalOrFails() async {
    let saved = LockIsolated<[CGSize]>([])
    let store = viewer(.loaded(Self.png), saved: saved)
    await store.send(.saveTapped)
    await store.receive(.saveFinished(nil))
    #expect(saved.value == [CGSize(width: 1, height: 1)])
    let failing = viewer(.failed, saved: saved)
    await failing.send(.task)
    await failing.receive(\.originalDecoded)
    #expect(failing.state.selectedPage?.original != nil, "so the next Save asks again")
    await failing.send(.saveTapped)
    await failing.receive(.saveFinished(.failed))
    #expect(saved.value.count == 1, "the copy on screen wasn't saved instead")
  }

  /// Photos can refuse the bytes and take the decoded picture: that's the original's too.
  @Test func aFormatPhotosRefusesIsSavedFromTheOriginal() async {
    let saved = LockIsolated<[CGSize]>([])
    let store = viewer(.loaded(Self.png), saved: saved)
    store.dependencies.mediaExport.savePhotoData = { _, _ in throw MediaSaveError.failed }
    await store.send(.saveTapped)
    await store.receive(.saveFinished(nil))
    #expect(saved.value == [CGSize(width: 1, height: 1)])
  }

  @Test(arguments: [FullscreenViewerFeature.Action.shareTapped, .copyImageTapped])
  func sharingAndCopyingWaitForTheOriginal(action: FullscreenViewerFeature.Action) async {
    let handedOn = LockIsolated<[CGSize]>([])
    func store(_ original: MediaReferenceLoadResult) -> TestStoreOf<FullscreenViewerFeature> {
      let store = viewer(original, saved: .init([]))
      store.dependencies.mediaExport.shareImage = { image, _ in handedOn.withValue { $0.append(image.size) } }
      store.dependencies.mediaExport.copyImage = { image in handedOn.withValue { $0.append(image.size) } }
      return store
    }
    let loading = store(.loaded(Self.png))
    await loading.send(action) { $0.shareProgress = "Downloading…" }
    await loading.receive(.originalFetched(pageID: "i", true)) { $0.shareProgress = nil }
    await loading.finish()
    #expect(handedOn.value == [CGSize(width: 1, height: 1)])
    let failing = store(.failed)
    await failing.send(action)
    await failing.receive(.originalFetched(pageID: "i", false)) { $0.shareError = .unreadable }
    await failing.finish()
    #expect(handedOn.value.count == 1, "the copy on screen wasn't handed on instead")
  }

  /// A tile's own menu has only the picture it shows, and where its original is.
  @Test(arguments: [true, false]) func savingFromATileTakesTheOriginalOrFails(isLoaded: Bool) async {
    let saved = LockIsolated<[CGSize]>([])
    let controller = withDependencies {
      dependencies(&$0, original: isLoaded ? .loaded(Self.png) : .failed, cache: DecodedImageCache())
      $0.mediaExport.savePhotoData = { data, _ in saved.withValue { $0.append(UIImage(data: data)?.size ?? .zero) } }
      $0.mediaExport.savePhotoImage = { image in saved.withValue { $0.append(image.size) } }
      $0.haptics = .testValue
    } operation: {
      let controller = InlineVideoPlayerController()
      controller.saveImage(
        UIImage(data: picture(64))!, file: nil, source: OpenCodeMediaReference.uri(forHash: Self.hash), server: Self.server, directory: nil
      )
      return controller
    }
    #expect(await eventually { isLoaded ? !saved.value.isEmpty : controller.pendingSaveError != nil })
    #expect(saved.value == (isLoaded ? [CGSize(width: 1, height: 1)] : []))
  }

  @Test func disappearingClearsShareProgress() async {
    let gate = AsyncStream<Void>.makeStream()
    let store = viewer(.failed, saved: .init([]))
    store.dependencies.mediaReferenceClient.original = { _, _ in
      for await _ in gate.stream { break }
      return .failed
    }
    await store.send(.shareTapped) { $0.shareProgress = "Downloading…" }
    await store.send(.disappeared) { $0.shareProgress = nil }
    await store.finish()
  }

  @Test func onASlowLinkAnOriginalOnDiskIsNotHeld() async {
    let png = Self.png
    let store = viewer(.failed, constrained: true, saved: .init([]))
    store.dependencies.mediaReferenceClient.stored = { _ in png }
    store.dependencies.mediaPreviews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { true }) { _, _, _ in
      Issue.record("Asked for a copy")
      return .init(status: 404)
    }
    await store.send(.task)
    await store.receive(\.originalDecoded)
    #expect(store.state.selectedPage?.original == nil)
    #expect(store.state.selectedPage?.image?.size == CGSize(width: 1, height: 1))
    #expect(store.state.originalLoad == nil)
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

  @Test func anOriginalOnThePhoneNeedsNoCopy() async {
    let png = Self.png
    await withDependencies {
      dependencies(&$0, original: .failed, cache: DecodedImageCache())
      $0.mediaReferenceClient.stored = { _ in png }
      $0.mediaPreviews = MediaPreviewLoader(directory: nil, isConstrained: { false }) { _, _, _ in Issue.record("Asked for a copy"); return .init(status: 404) }
    } operation: {
      #expect(await MediaReferenceResolver.viewerPreview(server: Self.server, hash: Self.hash, id: "i") == nil)
      #expect(await MediaReferenceResolver.filmstripThumbnail(id: "i", mediaHash: Self.hash, server: Self.server) != nil)
    }
  }

  /// The filmstrip downloads an original only for `original_smaller`, or on a server without copies when not held.
  @Test(arguments: [
    (200, "", false, true, 0),
    (422, #"{"_tag":"MediaVariantUnavailableError","reason":"too_large","bytes":900000}"#, false, false, 0),
    (422, #"{"_tag":"MediaVariantUnavailableError","reason":"original_smaller","bytes":70}"#, false, true, 1),
    (404, "", false, true, 1),
    (404, "", true, false, 0),
  ])
  func theFilmstripOnlyDownloadsSmallOrUnsupportedOriginals(
    status: Int, json: String, constrained: Bool, showsImage: Bool, expectedLoads: Int
  ) async {
    let sizes = LockIsolated<[MediaPreviewSize]>([]), loads = LockIsolated(0), copy = picture(64), png = Self.png
    let previews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { constrained }) { _, _, size in
      sizes.withValue { $0.append(size) }
      return .init(status: status, body: status == 200 ? copy : Data(json.utf8), isImage: status == 200)
    }
    if constrained {
      // Prime the server as having no copies via a prior tap so the unrequested cell resolves immediately.
      _ = await previews.load(server: Self.server, hash: String(repeating: "b", count: 64), size: .small, isRequested: true)
    }
    await withDependencies {
      dependencies(&$0, original: .failed, cache: DecodedImageCache(), constrained: constrained)
      $0.mediaPreviews = previews
      $0.mediaReferenceClient.load = { _, _ in loads.withValue { $0 += 1 }; return .loaded(png) }
    } operation: {
      let image = await MediaReferenceResolver.filmstripThumbnail(id: "i", mediaHash: Self.hash, server: Self.server)
      #expect((image != nil) == showsImage)
    }
    #expect(loads.value == expectedLoads)
    #expect(sizes.value == [.small])
  }

  /// Tapping one image in Low Data Mode on an older server must not download the other held images.
  @Test func lowDataModeOnAnOlderServerKeepsOtherImagesHeld() async {
    let otherHash = String(repeating: "b", count: 64)
    let loaded = LockIsolated<[String]>([]), events = LockIsolated<[MediaPreviewLoader.Event]>([]), png = Self.png
    let previews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { true }) { _, _, _ in
      .init(status: 404, isImage: false)
    }
    await withDependencies {
      dependencies(&$0, original: .failed, cache: DecodedImageCache(), constrained: true)
      $0.mediaPreviews = previews
      $0.mediaReferenceClient.load = { _, hash in loaded.withValue { $0.append(hash) }; return .loaded(png) }
    } operation: {
      let held = Task {
        await MediaReferenceResolver.loadImage(
          server: Self.server, attachment: .init(id: "a", mediaHash: Self.hash),
          preview: .init(isRequested: false) { event in events.withValue { $0.append(event) } }
        )
      }
      #expect(await eventually { events.value == [.held(true, hasPreviews: false)] })
      let tapped = await MediaReferenceResolver.loadImage(
        server: Self.server, attachment: .init(id: "b", mediaHash: otherHash),
        preview: .init(isRequested: true)
      )
      #expect((try? tapped.get()) != nil)
      if case .failure(.needsTap) = await held.value {} else {
        Issue.record("Untapped image on an older server must stay behind a tap in Low Data Mode")
      }
    }
    #expect(loaded.value == [otherHash])
  }

  @Test func lookingCloserDoesNotStartTheOriginalOver() async {
    let gate = AsyncStream<Void>.makeStream(), asked = LockIsolated(0), png = Self.png
    let store = viewer(.failed, saved: .init([]))
    store.dependencies.mediaReferenceClient.original = { _, _ in
      asked.withValue { $0 += 1 }
      for await _ in gate.stream { break }
      return Task.isCancelled ? .failed : .loaded(png)
    }
    await store.send(.task)
    #expect(await eventually { asked.value == 1 })
    await store.receive(\.previewDecoded)
    await store.send(.zoomed(pageID: "i"))
    await store.send(.zoomed(pageID: "i"))
    gate.continuation.yield()
    await store.receive(\.originalDecoded)
    #expect(asked.value == 1)
    #expect(store.state.selectedPage?.original == nil && store.state.originalLoad == nil)
  }

  /// Zoomed before the copy is here, on the row's thumbnail or the filmstrip's: the original doesn't wait for a second zoom.
  @Test(arguments: [true, false]) func onASlowLinkAnEarlyZoomIsKept(hasImage: Bool) async {
    let gate = AsyncStream<Void>.makeStream(), copy = picture(64)
    let opened = viewer(.loaded(Self.png), constrained: true, saved: .init([]))
    var state = opened.state
    if !hasImage { state.selectedPage?.image = nil }
    let store = TestStore(initialState: state) { FullscreenViewerFeature() } withDependencies: { $0 = opened.dependencies }
    store.exhaustivity = .off
    store.dependencies.mediaPreviews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { true }) { _, _, _ in
      for await _ in gate.stream { break }
      return .init(status: 200, body: copy)
    }
    await store.send(.task)
    await store.send(.zoomed(pageID: "i"))
    gate.continuation.yield()
    await store.receive(\.originalHeld)
    await store.receive(\.originalDecoded)
    #expect(store.state.selectedPage?.original == nil)
  }

  @Test func anImageThatIsGoneHasNothingToRetry() async {
    let store = viewer(.unavailable, saved: .init([]))
    store.dependencies.mediaReferenceClient.isUnavailable = { _, _ in true }
    store.dependencies.mediaPreviews = MediaPreviewLoader(directory: nil, priority: .init(), isConstrained: { false }) { _, _, _ in .init(status: 500) }
    var state = store.state
    state.selectedPage?.image = nil
    let gone = TestStore(initialState: state) { FullscreenViewerFeature() } withDependencies: { $0 = store.dependencies }
    gone.exhaustivity = .off
    await gone.send(.task)
    await gone.receive(\.originalDecoded)
    #expect(gone.state.selectedPage?.isUnavailable == true && gone.state.selectedPage?.loadFailed == false)
  }

  /// A session under a pushed subagent goes on reading, but its images aren't the ones on screen.
  @Test func onlyTheSessionOnScreenHoldsImagesBack() {
    let suite = "media-preview-priority-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    withDependencies { $0.defaultAppStorage = defaults } operation: {
      @Shared(.experimental(.compactImagePreviews)) var isOn
      $isOn.withLock { $0 = true }
      var state = SessionFeature.State(
        server: Self.server, session: OpenCodeSession(id: "a", title: "a", projectID: "p", directory: "/p", updatedAt: .distantPast), cachedItems: [])
      state.refresh = .init(id: 1, reason: .open)
      let reader = SessionScrollEdgeBridge()
      let visible = SessionTextPriority(store: Store(initialState: state) { EmptyReducer() }, reader: reader).traffic
      #expect(visible.isReading)
      state.isCovered = true
      let covered = SessionTextPriority(store: Store(initialState: state) { EmptyReducer() }, reader: reader).traffic
      #expect(covered == .init())
    }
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
    #expect(MediaPreviewSize.fitting(maxLongEdge: 960, aspect: 16.0 / 9.0) == .large)
    #expect(MediaPreviewSize.fitting(maxLongEdge: 960, aspect: 0.46) == .medium)
    #expect(MediaPreviewSize.filling(squarePoints: 200, scale: 3, aspect: 16.0 / 9.0) == .large)
    #expect(MediaPreviewSize.filling(squarePoints: 200, scale: 3, aspect: 1) == .medium)
    #expect(MediaPreviewSize.filling(squarePoints: 200, scale: 3, aspect: nil) == .medium)
    try await withDependencies {
      dependencies(&$0, original: .failed, cache: DecodedImageCache())
      $0.mediaReferenceClient.cachedSize = { _ in nil }
    } operation: {
      let image = try #require(try? await MediaReferenceResolver.loadImage(server: Self.server, attachment: attachment, preview: .init(isRequested: false)).get())
      #expect(abs(image.size.width - 64) < 1 && abs(image.size.height - 64) < 1)
      #expect(image.scale < 1)
    }
    #expect(MediaLoadingPlaceholder.title(attachment, .init(waitsForLink: true), size: .medium) == "Load Image")
    #expect(MediaLoadingPlaceholder.title(attachment, .init(waitsForLink: true, hasPreviews: true), size: .medium) == "Load Image, up to \(Int64(64 * 1024).formatted(.byteCount(style: .file)))")
    #expect(MediaLoadingPlaceholder.title(attachment, .init(failure: .needsTap), size: .medium) == "Load Image")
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
    let whole = try await download.bytes(server: fixture.server, hash: Self.hash)
    #expect(whole == Data(blob.utf8))
    let requests = fixture.requests
    #expect(requests[0].headers["Range"] == nil)
    #expect(requests[1].headers["Range"] == "bytes=\(held)-")
    #expect(requests[1].headers["If-Range"] == "\"\(Self.hash)\"")
    #expect(requests.count == (server == .ranges || server == .ignoresRange ? 2 : 3))
  }

  /// Cancelled at any moment, it ends: the next original waits for it.
  @Test(.timeLimit(.minutes(1))) func aCancelAlwaysEndsIt() async {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    for turn in 0..<300 {
      let download = BlobDownload()
      let cut = Task { try? await download.bytes(server: fixture.server, hash: Self.hash) }
      for _ in 0..<(turn % 6) { await Task.yield() }
      cut.cancel()
      #expect(await cut.value == nil)
    }
  }

  @Test(arguments: [[:], ["Content-Length": "2000"]]) func anImageThatIsTooLargeSaysSoAndIsNotKept(headers: [String: String]) async {
    let blob = Self.blob
    let fixture = WireFixture { _ in .json(status: 200, body: blob, headers: headers) }
    defer { fixture.close() }
    let download = BlobDownload(limit: 1000)
    let error = await #expect(throws: OpenCodeClientError.self) { try await download.bytes(server: fixture.server, hash: Self.hash) }
    #expect(error?.message == "The image is too large.")
    #expect(download.held.isEmpty)
    #expect(fixture.requests.count == 1, "it won't be smaller the next time")
  }

  @Test func aResumedResponseWithMaxContentLengthDoesNotOverflow() async throws {
    let blob = Self.blob, held = Self.held, count = LockIsolated(0)
    let fixture = WireFixture { _ in
      count.withValue { $0 += 1 }
      if count.value == 1 { return .open(status: 200, body: String(blob.prefix(held))) }
      return .json(status: 206, body: "", headers: [
        "Content-Range": "bytes \(held)-\(blob.count - 1)/\(blob.count)",
        "Content-Length": "\(Int64.max)",
      ])
    }
    defer { fixture.close() }
    let download = BlobDownload(limit: 2000)
    let cut = Task { try? await download.bytes(server: fixture.server, hash: Self.hash) }
    #expect(await eventually(wallClock: true) { download.held.count == held })
    cut.cancel()
    #expect(await cut.value == nil)
    let error = await #expect(throws: OpenCodeClientError.self) { try await download.bytes(server: fixture.server, hash: Self.hash) }
    #expect(error?.message == "The image is too large.")
    #expect(download.held.isEmpty)
  }

  @Test(arguments: [
    #"{"_tag":"FileNotFoundError","path":"/api/experimental/media/x","message":"Media blob not found"}"#,
    #"{"name":"FileNotFoundError","data":{}}"#,
  ])
  func aServerMissingErrorReturnsNoBytes(body: String) async throws {
    let fixture = WireFixture { _ in .json(status: 404, body: body) }
    defer { fixture.close() }
    let download = BlobDownload()
    #expect(try await download.bytes(server: fixture.server, hash: Self.hash) == nil)
    #expect(fixture.requests.count == 1)
  }

  @Test(arguments: ["", #"{"message":"Not found"}"#, "<html>404</html>"])
  func a404WithoutTheServersErrorFails(body: String) async {
    let fixture = WireFixture { _ in .json(status: 404, body: body) }
    defer { fixture.close() }
    let download = BlobDownload()
    let error = await #expect(throws: OpenCodeClientError.self) {
      try await download.bytes(server: fixture.server, hash: Self.hash)
    }
    #expect(error?.statusCode == 404)
    #expect(fixture.requests.count == 1)
  }

  @Test(arguments: ["memory warning", "gone", "neither"]) func whatACutOriginalHoldsIsLetGo(_ reason: String) async throws {
    let blob = Self.blob, held = Self.held
    let fixture = WireFixture { request in
      request.headers["Range"] == nil ? .open(status: 200, body: String(blob.prefix(held))) : .status(404)
    }
    defer { fixture.close() }
    let loader = MediaReferenceLoader(directory: nil, notificationCenter: NotificationCenter())
    let other = OpenCodeServer(url: "https://other.example", username: "", password: "")
    for turn in 1...2 {
      let cut = Task { await loader.original(server: fixture.server, hash: Self.hash) }
      #expect(await eventually(wallClock: true) { fixture.requests.count == turn })
      try await Task.sleep(for: .milliseconds(100))
      cut.cancel()
      _ = await cut.value
      try await Task.sleep(for: .milliseconds(50))
      switch reason {
      case "gone": await loader.forget(server: other, hash: Self.hash)
      case "neither": break
      default: loader.purgeMemory()
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(fixture.requests[1].headers["Range"] == (reason == "neither" ? "bytes=\(held)-" : nil))
  }
}
