import Dependencies
import Foundation
import Synchronization
import UIKit

/// The smaller copies of an image that a server can make. Never the original instead.
nonisolated enum MediaPreviewSize: String, CaseIterable, Sendable {
  case small = "320w"
  case medium = "640w"
  case large = "1280w"

  /// The most bytes the server sends for it.
  var maxBytes: Int {
    switch self {
    case .small: 16 * 1024
    case .medium: 64 * 1024
    case .large: 192 * 1024
    }
  }

  /// What a tile needs that would decode an original to `maxLongEdge` pixels. A lone tall screenshot is narrow on screen.
  static func fitting(maxLongEdge: Int, aspect: CGFloat?) -> Self {
    if maxLongEdge <= 320 { return .small }
    return maxLongEdge >= 960 && (aspect ?? 1) > 0.6 ? .large : .medium
  }

  /// What a square aspect-fill tile of `side` points needs: variants are sized by width, so a wide photo needs more
  /// width to keep its cropped height sharp.
  static func filling(squarePoints side: CGFloat, scale: CGFloat, aspect: CGFloat?) -> Self {
    let needed = side * max(scale, 1)
    if let aspect, aspect > 1, 640 / aspect < needed * 0.85 { return .large }
    return .medium
  }

  /// This one and those that show at least as much, nearest first.
  var orLarger: [Self] { Array(Self.allCases.drop { $0 != self }) }
}

/// How fast the link brings images, from the images themselves. Between the two limits it stays what it was, so a link
/// near one of them doesn't switch back and forth.
nonisolated struct MediaLinkSpeed: Equatable, Sendable {
  enum Pace: Equatable, Sendable {
    /// Nothing measured yet, or the link just changed: one image at a time until one says.
    case unknown
    case normal
    /// Images wait for a tap.
    case slow
  }

  /// A full 64 KiB `medium` copy takes over a second below this.
  static let slowBelow = 400.0
  static let normalAbove = 800.0
  static let leastBytes = 4 * 1024
  /// Smaller copies finish in a round trip or two, so one packet stall shouldn't mark a fast link slow.
  static let leastSlowBytes = 16 * 1024
  /// A single transfer at least this long can mark an unmeasured link slow on its own.
  static let leastSlowSeconds = 1.0

  private(set) var pace = Pace.unknown
  private var wasSlow = false
  private var poor = 0

  mutating func measured(bytes: Int, seconds: Double) {
    // A few kilobytes can sit in one packet train, whose length says little.
    guard bytes >= Self.leastBytes else { return }
    let kilobits = Double(bytes) * 8 / 1000 / max(seconds, 0.001)
    let countsAsSlow = seconds >= Self.leastSlowSeconds || bytes >= Self.leastSlowBytes
    switch pace {
    case .unknown:
      if wasSlow {
        pace = kilobits < Self.normalAbove ? .slow : .normal
      } else if kilobits >= Self.slowBelow {
        pace = .normal
        poor = 0
      } else if seconds >= Self.leastSlowSeconds {
        pace = .slow
      } else if countsAsSlow {
        poor += 1
        if poor >= 2 { pace = .slow }
      }
    case .normal:
      if kilobits >= Self.slowBelow {
        poor = 0
      } else if countsAsSlow {
        poor += 1
        if poor >= 2 { pace = .slow }
      }
    case .slow:
      // One good one can be luck: the next image, alone, decides.
      if kilobits >= Self.normalAbove { pace = .unknown }
    }
    if pace != .unknown {
      wasSlow = pace == .slow
      if pace == .slow { poor = 0 }
    }
  }

  mutating func linkChanged() { self = Self() }
}

/// Text goes first: which sessions wait for theirs, and which bring a reply now.
nonisolated final class MediaPriority: Sendable {
  fileprivate static let shared = MediaPriority()
  /// A read that takes longer than this is stuck, and nothing is gained by holding images back for it.
  static let longestRead: Duration = .seconds(15)

  private struct State {
    var reading: [ObjectIdentifier: ContinuousClock.Instant] = [:]
    var replying: Set<ObjectIdentifier> = []
    var onChange: @Sendable () -> Void = {}

    func isReading(within limit: Duration) -> Bool { reading.values.contains { $0.duration(to: .now) < limit } }
  }
  private let state = Mutex(State())
  fileprivate let limit: Duration

  init(longestRead: Duration = MediaPriority.longestRead) { limit = longestRead }

  var isReading: Bool { state.withLock { $0.isReading(within: limit) } }
  var isReplying: Bool { state.withLock { !$0.replying.isEmpty } }

  func onChange(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.onChange = action } }

  func set(_ reader: AnyObject, isReading: Bool, isReplying: Bool? = nil) {
    let id = ObjectIdentifier(reader)
    let onChange = state.withLock { state -> (@Sendable () -> Void)? in
      let before = (state.isReading(within: limit), state.replying.isEmpty)
      if !isReading { state.reading[id] = nil } else if state.reading[id] == nil { state.reading[id] = .now }
      if let isReplying { if isReplying { state.replying.insert(id) } else { state.replying.remove(id) } }
      return before == (state.isReading(within: limit), state.replying.isEmpty) ? nil : state.onChange
    }
    onChange?()
  }
}

/// Loads the smaller copies: only what some view waits for, a few at a time, after the text, and on a slow link only
/// what was tapped.
actor MediaPreviewLoader {
  nonisolated enum Answer: Equatable, Sendable {
    case loaded(Data)
    /// The original is already as small as the requested copy (`original_smaller`).
    case original
    /// This server makes no copies (older server, unsupported, or `media_blob` off).
    case noPreviews
    /// There is only the original for this image, and it can be of any size.
    case onlyOriginal
    /// No message shows this image any more.
    case gone
    case failed
  }

  nonisolated enum Event: Equatable, Sendable {
    /// Waits for a tap, or for a faster link. `hasPreviews` is true once the server is known to serve copies.
    case held(Bool, hasPreviews: Bool = false)
    /// A smaller copy than asked for, loaded to see whether the link has recovered.
    case interim(Data)
  }

  nonisolated struct Reply: Sendable {
    var status: Int
    var body = Data()
    var isImage = true
    var retryAfter: TimeInterval?
    /// From the first byte of the body to the last, if the system said.
    var seconds: Double?
  }

  typealias Fetch = @Sendable (_ server: OpenCodeServer, _ hash: String, _ size: MediaPreviewSize) async throws -> Reply

  private struct Job {
    let server: OpenCodeServer
    let hash: String
    let size: MediaPreviewSize
    var waiters: [UUID: (continuation: CheckedContinuation<Answer, Never>, isRequested: Bool, onEvent: @Sendable (Event) -> Void)] = [:]
    var isRequested = false
    /// Nil before its first turn.
    var isHeld: Bool?
    var task: Task<Void, Never>?
  }

  fileprivate static let shared = MediaPreviewLoader(
    directory: URL.cachesDirectory.appending(component: "media-previews", directoryHint: .isDirectory)
  )
  static let maxDiskBytes = 64 * 1024 * 1024
  /// At once, on a link that isn't slow.
  static let maxActive = 3
  static let probeInterval: Duration = .seconds(20)
  /// How often a busy or failing server is asked again before the original is what's left.
  static let maxWaits = 2
  /// How often one that was cut off is asked for again.
  static let maxCuts = 4
  /// The flag can be turned on while the app runs.
  static let withoutPreviewsLifetime: Duration = .seconds(300)
  /// A slow verdict expires after this so a brief stall never holds images indefinitely.
  static let slowLifetime: Duration = .seconds(300)

  private struct ServerSpeed {
    var speed = MediaLinkSpeed()
    var slowSince: ContinuousClock.Instant?
  }

  private let directory: URL?
  private let fetch: Fetch
  private let priority: MediaPriority
  private let isConstrained: @Sendable () -> Bool
  private let clock: any Clock<Duration>
  private var speeds: [String: ServerSpeed] = [:]
  private var linkGeneration = 0
  private var jobs: [String: Job] = [:]
  private var order: [String] = []
  private var withPreviews: Set<String> = []
  private var withoutPreviews: [String: ContinuousClock.Instant] = [:]
  private var probe: Task<Void, Never>?
  /// Requests that share the link now.
  private var transfers = 0
  private var diskBytes: Int?
  private var isWatching = false

  init(
    directory: URL?,
    priority: MediaPriority = .shared,
    clock: any Clock<Duration> = ContinuousClock(),
    isConstrained: @escaping @Sendable () -> Bool = { NetworkPathMonitor.shared.isConstrained },
    fetch: @escaping Fetch = { try await MediaPreviewLoader.liveFetch(server: $0, hash: $1, size: $2) }
  ) {
    self.directory = directory
    self.priority = priority
    self.clock = clock
    self.isConstrained = isConstrained
    self.fetch = fetch
  }

  /// Measured pace for `server`, resetting a `.slow` verdict once `slowLifetime` has passed.
  func speed(for server: OpenCodeServer) -> MediaLinkSpeed {
    guard let entry = speeds[server.persistenceID] else { return MediaLinkSpeed() }
    if entry.speed.pace == .slow, let since = entry.slowSince, since.duration(to: .now) >= Self.slowLifetime {
      speeds[server.persistenceID] = nil
      return MediaLinkSpeed()
    }
    return entry.speed
  }

  /// Low Data Mode, or too slow on `server` to load images nobody asked for.
  func holdsImages(for server: OpenCodeServer) -> Bool { isConstrained() || speed(for: server).pace == .slow }

  /// The copy, once it's this image's turn. Cancelling the last waiter stops its download.
  func load(
    server: OpenCodeServer, hash: String, size: MediaPreviewSize, isRequested: Bool = false,
    onEvent: @escaping @Sendable (Event) -> Void = { _ in }
  ) async -> Answer {
    if let data = stored(hash, size) { return .loaded(data) }
    if isWithoutPreviews(server) { return .noPreviews }
    watch()
    let key = "\(server.persistenceID)|\(hash)|\(size.rawValue)", waiter = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else { return continuation.resume(returning: .failed) }
        if jobs[key] == nil {
          jobs[key] = Job(server: server, hash: hash, size: size)
          order.append(key)
        }
        jobs[key]?.waiters[waiter] = (continuation, isRequested, onEvent)
        if isRequested { jobs[key]?.isRequested = true }
        if jobs[key]?.isHeld == true, !isRequested {
          onEvent(.held(true, hasPreviews: withPreviews.contains(server.persistenceID)))
        }
        pump()
      }
    } onCancel: {
      Task { await self.leave(key, waiter) }
    }
  }

  func linkChanged() {
    linkGeneration += 1
    probe?.cancel()
    probe = nil
    speeds.removeAll()
    pump()
  }

  private func isWithoutPreviews(_ server: OpenCodeServer) -> Bool {
    guard let since = withoutPreviews[server.persistenceID] else { return false }
    return since.duration(to: .now) < Self.withoutPreviewsLifetime
  }

  /// This size or a larger one, if the phone has it.
  func stored(_ hash: String, _ size: MediaPreviewSize) -> Data? {
    guard let directory else { return nil }
    for size in size.orLarger {
      let file = directory.appending(component: Self.fileName(hash, size))
      guard let data = try? Data(contentsOf: file) else { continue }
      try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
      return data
    }
    return nil
  }

  // MARK: Turns

  private func watch() {
    guard !isWatching else { return }
    isWatching = true
    if self === Self.shared { Self.startWatchingLink }
    priority.onChange { [weak self] in Task { await self?.pump() } }
  }

  private func leave(_ key: String, _ waiter: UUID) {
    guard let gone = jobs[key]?.waiters.removeValue(forKey: waiter) else { return }
    gone.continuation.resume(returning: .failed)
    guard jobs[key]?.waiters.isEmpty == true else {
      let requested = jobs[key]?.waiters.values.contains { $0.isRequested } == true
      if jobs[key]?.isRequested != requested {
        jobs[key]?.isRequested = requested
        pump()
      }
      return
    }
    jobs[key]?.task?.cancel()
    remove(key)
    pump()
  }

  private func remove(_ key: String) {
    jobs[key] = nil
    order.removeAll { $0 == key }
  }

  private func pump() {
    let waits = priority.isReading, constrained = isConstrained()
    var active = jobs.values.count { $0.task != nil }
    // What was tapped goes first, also before text that is still on its way.
    for key in order.filter({ jobs[$0]?.isRequested == true }) + order.filter({ jobs[$0]?.isRequested == false }) {
      guard let job = jobs[key], job.task == nil else { continue }
      let pace = speed(for: job.server).pace
      let isHeld = (constrained || pace == .slow) && !job.isRequested
      if isHeld != job.isHeld {
        jobs[key]?.isHeld = isHeld
        let hasPreviews = withPreviews.contains(job.server.persistenceID)
        job.waiters.values.forEach { $0.onEvent(.held(isHeld, hasPreviews: hasPreviews)) }
      }
      let limit = pace == .normal && !priority.isReplying ? Self.maxActive : 1
      guard !isHeld, active < limit, job.isRequested || !waits else { continue }
      active += 1
      jobs[key]?.task = Task { await self.run(key) }
    }
    if waits { recheckAfterStuckRead() }
    if !constrained, jobs.values.contains(where: { $0.isHeld == true && speed(for: $0.server).pace == .slow }) {
      startProbing()
    }
  }

  private var recheck: Task<Void, Never>?
  private func recheckAfterStuckRead() {
    guard recheck == nil, !jobs.isEmpty else { return }
    recheck = Task {
      try? await clock.sleep(for: priority.limit)
      recheck = nil
      pump()
    }
  }

  /// One try, how many shared the link with it at its end (itself included), and which link it started on.
  private func ask(_ job: Job, _ size: MediaPreviewSize) async throws -> (reply: Reply, sharing: Int, generation: Int) {
    let generation = linkGeneration
    transfers += 1
    defer { transfers -= 1 }
    let reply = try await NetworkRetry.$policy.withValue(.once) { try await fetch(job.server, job.hash, size) }
    return (reply, transfers, generation)
  }

  private func run(_ key: String) async {
    guard !Task.isCancelled, let job = jobs[key] else { return }
    if let data = stored(job.hash, job.size) { return finish(key, .loaded(data)) }
    var cuts = 0, waits = 0
    while !Task.isCancelled {
      if holdsImages(for: job.server), jobs[key]?.isRequested == false {
        jobs[key]?.task = nil
        pump()
        return
      }
      let reply: Reply, sharing: Int, generation: Int
      do {
        (reply, sharing, generation) = try await ask(job, job.size)
      } catch {
        guard !Task.isCancelled else { return }
        cuts += 1
        guard cuts <= Self.maxCuts, Self.mayPass(error) else { return finish(key, .failed) }
        // Cut off: it goes on by itself once the server answers something again.
        await waitForServer(job.server, atMost: .seconds(min(15, 1 << cuts)))
        continue
      }
      guard !Task.isCancelled else { return }
      switch reply.status {
      case 200..<300 where reply.isImage && !reply.body.isEmpty:
        // No copy is this large.
        guard reply.body.count <= job.size.maxBytes else { return finish(key, .onlyOriginal) }
        noteServerHasPreviews(job.server)
        measure(reply, for: job.server, sharing: sharing, generation: generation)
        store(reply.body, job.hash, job.size)
        return finish(key, .loaded(reply.body))
      case 200..<300:
        // Some other server's page for a route it doesn't know.
        return serverHasNone(job.server)
      case 422:
        let reason = Self.field("reason", in: reply.body)
        if reason == "unsupported" { return serverHasNone(job.server) }
        if Self.field("_tag", in: reply.body) == "MediaVariantUnavailableError" {
          noteServerHasPreviews(job.server)
        }
        return finish(key, reason == "original_smaller" ? .original : .onlyOriginal)
      case 404:
        if Self.field("_tag", in: reply.body) == "FileNotFoundError" {
          forget(job.hash)
          return finish(key, .gone)
        }
        return serverHasNone(job.server)
      case 503 where Self.isOff(reply):
        return serverHasNone(job.server)
      case let status where Self.mayPass(OpenCodeClientError(message: "", statusCode: status)):
        waits += 1
        guard waits <= Self.maxWaits else { return finish(key, .onlyOriginal) }
        try? await clock.sleep(for: .seconds(min(max(reply.retryAfter ?? 1, 1), 10)))
      case 500...:
        return finish(key, .onlyOriginal)
      default:
        return finish(key, .failed)
      }
    }
  }

  private func measure(_ reply: Reply, for server: OpenCodeServer, sharing: Int = 1, generation: Int) {
    // A small one says little, however many it shared the link with; one from a previous link says nothing about this one.
    guard generation == linkGeneration, let seconds = reply.seconds, reply.body.count >= MediaLinkSpeed.leastBytes else { return }
    var current = speed(for: server)
    current.measured(bytes: reply.body.count * sharing, seconds: seconds)
    speeds[server.persistenceID] = ServerSpeed(speed: current, slowSince: current.pace == .slow ? .now : nil)
  }

  private func noteServerHasPreviews(_ server: OpenCodeServer) {
    guard withPreviews.insert(server.persistenceID).inserted else { return }
    for job in jobs.values where job.server.persistenceID == server.persistenceID && job.isHeld == true {
      job.waiters.values.forEach { $0.onEvent(.held(true, hasPreviews: true)) }
    }
  }

  /// Whether asking again can help (`OpenCodeClientError.retryVerdict`).
  private static func mayPass(_ error: any Error) -> Bool {
    let error = error as? OpenCodeClientError ?? TransportFailure(error).map(OpenCodeClientError.unreachable)
    if case .transient? = error?.retryVerdict(.idempotent) { return true }
    return false
  }

  private func finish(_ key: String, _ answer: Answer) {
    guard let job = jobs[key] else { return }
    remove(key)
    job.waiters.values.forEach { $0.continuation.resume(returning: answer) }
    pump()
  }

  private func serverHasNone(_ server: OpenCodeServer) {
    withPreviews.remove(server.persistenceID)
    withoutPreviews[server.persistenceID] = .now
    for (key, job) in jobs where job.server.persistenceID == server.persistenceID {
      job.task?.cancel()
      remove(key)
      job.waiters.values.forEach { $0.continuation.resume(returning: .noPreviews) }
    }
    pump()
  }

  private func waitForServer(_ server: OpenCodeServer, atMost limit: Duration) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await ServerContact.shared.next(from: server.persistenceID) }
      group.addTask { [clock] in try? await clock.sleep(for: limit) }
      await group.next()
      group.cancelAll()
    }
  }

  /// While images are held, the smallest copy of one says now and then whether the link has recovered.
  private func startProbing() {
    guard probe == nil else { return }
    probe = Task {
      try? await clock.sleep(for: Self.probeInterval)
      // One that is too small (or has no copy) is followed by the next, within a small bound.
      var skipped = 0
      for key in heldJobKeys() {
        guard !Task.isCancelled, !priority.isReading, !isConstrained(), transfers == 0 else { break }
        guard let job = jobs[key], job.isHeld == true, speed(for: job.server).pace == .slow,
              !isWithoutPreviews(job.server) else { continue }
        guard let (reply, sharing, generation) = try? await ask(job, .small), !Task.isCancelled else { break }
        if reply.status == 503 && Self.isOff(reply)
            || reply.status == 422 && Self.field("reason", in: reply.body) == "unsupported"
            || reply.status == 404 && Self.field("_tag", in: reply.body) != "FileNotFoundError" {
          serverHasNone(job.server)
          break
        }
        if reply.status == 422 || reply.status == 404 {
          skipped += 1
          if skipped >= 3 { break }
          continue
        }
        guard reply.status == 200 else { break }
        guard reply.isImage, !reply.body.isEmpty else {
          serverHasNone(job.server)
          break
        }
        guard reply.body.count <= MediaPreviewSize.small.maxBytes else { break }
        noteServerHasPreviews(job.server)
        measure(reply, for: job.server, sharing: sharing, generation: generation)
        store(reply.body, job.hash, .small)
        for waiting in jobs.values where waiting.hash == job.hash { waiting.waiters.values.forEach { $0.onEvent(.interim(reply.body)) } }
        if reply.body.count >= MediaLinkSpeed.leastBytes { break }
      }
      guard !Task.isCancelled else { return }
      probe = nil
      pump()
    }
  }

  /// First those whose smallest copy isn't here.
  private func heldJobKeys() -> [String] {
    let held = order.filter { jobs[$0]?.isHeld == true }
    let new = held.filter { key in jobs[key].map { stored($0.hash, .small) == nil } == true }
    return new.isEmpty ? held : new
  }

  // MARK: Disk

  private static func fileName(_ hash: String, _ size: MediaPreviewSize) -> String { "\(hash)-\(size.rawValue).blob" }

  private func store(_ data: Data, _ hash: String, _ size: MediaPreviewSize) {
    guard let directory else { return }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: directory.appending(component: Self.fileName(hash, size)), options: .atomic)
    } catch {
      AppLog.network.error("Image preview: couldn’t write disk cache (\((error as NSError).code))")
      return
    }
    let total = diskBytes.map { $0 + data.count } ?? MediaReferenceLoader.trim(directory, to: .max, keeping: "")
    diskBytes = total > Self.maxDiskBytes ? MediaReferenceLoader.trim(directory, to: Self.maxDiskBytes / 4 * 3, keeping: "") : total
  }

  private func forget(_ hash: String) {
    guard let directory else { return }
    for size in MediaPreviewSize.allCases {
      MediaReferenceLoader.remove(directory.appending(component: Self.fileName(hash, size)))
    }
    diskBytes = nil
  }

  // MARK: Network

  /// The server says so itself. Any other 503 is busy, or comes from a proxy while the server is away.
  private static func isOff(_ reply: Reply) -> Bool {
    reply.retryAfter == nil && field("_tag", in: reply.body) == "ServiceUnavailableError" && field("service", in: reply.body) == "media_blob"
  }

  private static func field(_ name: String, in body: Data) -> String? {
    (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?[name] as? String
  }

  private final class Timing: NSObject, URLSessionTaskDelegate {
    let seconds = Mutex<Double?>(nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
      guard let last = metrics.transactionMetrics.last, let start = last.responseStartDate, let end = last.responseEndDate else { return }
      seconds.withLock { $0 = end.timeIntervalSince(start) }
    }
  }

  static func liveFetch(server: OpenCodeServer, hash: String, size: MediaPreviewSize) async throws -> Reply {
    @Dependency(\.serverLink) var link
    @Dependency(\.openCodeTransport) var sessions
    let target = await link.route(server), sentAt = ContinuousClock.now
    guard var request = MediaReferenceResolver.originalRequest(server: target, hash: hash),
          let url = request.url?.appending(component: size.rawValue) else { throw URLError(.badURL) }
    request.url = url
    let timing = Timing(), body: Data, response: URLResponse
    do {
      (body, response) = try await sessions.media.data(for: request, delegate: timing)
    } catch {
      throw link.unanswered(error, by: target, for: server, at: url, sentAt: sentAt)
    }
    guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    if (200..<300).contains(response.statusCode) { ServerContact.shared.heard(from: server.persistenceID, at: response.url) }
    AppLog.network.info("Image preview \(MediaReferenceLoader.shortHash(hash))/\(size.rawValue): HTTP \(response.statusCode) (\(body.count) bytes)")
    return Reply(
      status: response.statusCode, body: body, isImage: response.mimeType?.hasPrefix("image/") == true,
      retryAfter: OpenCodeClientError.retryAfter(response.value(forHTTPHeaderField: "Retry-After")),
      seconds: timing.seconds.withLock { $0 }
    )
  }
}

nonisolated extension MediaPreviewLoader: DependencyKey {
  static var liveValue: MediaPreviewLoader { shared }
  static var testValue: MediaPreviewLoader {
    MediaPreviewLoader(directory: nil, priority: MediaPriority(), isConstrained: { false }) { _, _, _ in Reply(status: 404) }
  }

  /// Another network is another speed, and Low Data Mode belongs to one.
  private static let startWatchingLink: Void = {
    Task {
      var last: NetworkPathMonitor.Snapshot?
      for await path in NetworkPathMonitor.shared.updates() {
        if let last, last.routeSignature != path.routeSignature || last.isConstrained != path.isConstrained { await shared.linkChanged() }
        last = path
      }
    }
  }()
}

nonisolated extension MediaPriority: DependencyKey {
  static var liveValue: MediaPriority { shared }
  static var testValue: MediaPriority { MediaPriority() }

  static func note(_ reader: AnyObject, isReading: Bool, isReplying: Bool) {
    @Dependency(\.mediaPriority) var priority
    priority.set(reader, isReading: isReading, isReplying: isReplying)
  }
}

nonisolated extension DependencyValues {
  var mediaPriority: MediaPriority {
    get { self[MediaPriority.self] }
    set { self[MediaPriority.self] = newValue }
  }
  var mediaPreviews: MediaPreviewLoader {
    get { self[MediaPreviewLoader.self] }
    set { self[MediaPreviewLoader.self] = newValue }
  }
}
