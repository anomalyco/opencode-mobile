import AVFoundation
import Dependencies
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// The bytes AVFoundation asks for: `AVAssetResourceLoadingRequest`, or a
/// stand-in for one in tests (it can't be made outside AVFoundation).
nonisolated protocol StreamingRequest: AnyObject {
  /// Nil when only the file's length and type are wanted.
  var wantedBytes: StreamingFileLoader.WantedBytes? { get }
  /// True when `contentInformationRequest` is present (AVFoundation often
  /// combines it with a 2-byte `0..<2` data request).
  var wantsContentInfo: Bool { get }
  var isCancelled: Bool { get }
  func describe(contentType: String?, length: Int64?)
  func respond(with data: Data)
  func finish(_ error: (any Error)?)
}

nonisolated extension StreamingRequest {
  var wantsContentInfo: Bool { wantedBytes == nil }
}

nonisolated extension AVAssetResourceLoadingRequest: StreamingRequest {
  var wantedBytes: StreamingFileLoader.WantedBytes? {
    dataRequest.map { .init(offset: $0.requestedOffset, length: $0.requestedLength, toEnd: $0.requestsAllDataToEndOfResource) }
  }

  var wantsContentInfo: Bool { contentInformationRequest != nil }

  func describe(contentType: String?, length: Int64?) {
    guard let info = contentInformationRequest else { return }
    info.contentType = contentType
    if let length { info.contentLength = length }
    info.isByteRangeAccessSupported = true
  }

  func respond(with data: Data) { dataRequest?.respond(with: data) }

  func finish(_ error: (any Error)?) {
    if let error { finishLoading(with: error) } else { finishLoading() }
  }
}

/// Streams a file to AVPlayer through authenticated HTTP `Range` requests,
/// backed by `VideoStreamCache` (an APFS sparse-file byte-range cache) when
/// enabled and the server provides an `ETag`.
///
/// Tuning comes from 81 real `AVPlayer` trials on 4K60 10-bit HEVC (60.4 Mbps)
/// and 1080p60 H.264 (16.9 Mbps) across 35–450 Mbps / 75–100 ms RTT profiles:
/// - Default **1×16 MiB** windows (2 MiB for poster extraction) avoid HTTP/1.1
///   stop-and-wait RTT waste and coalesce AVFoundation's small 64 KiB reads.
/// - Fetches are decoupled from individual `AVAssetResourceLoadingRequest`s, so
///   AVFoundation's routine `0..end` cancel-after-`moov` (~98 KiB) reuses the
///   same live socket instead of resetting it and paying a new TLS handshake.
/// - Adaptive **4×4 MiB** kicks in only when a single flow falls below the
///   clip's bitrate and is kept only if aggregate throughput rises by ≥25%
///   (otherwise it steps back down to 1×16 MiB to avoid hurting shared links).
/// - Read-ahead caps at **48 MiB** while playing (**96 MiB** on disk while
///   paused on unconstrained networks so pausing a 4K clip builds a cushion).
/// - Disk-cache hits drain in **256 KiB** slices, at most **1 MiB** per queue
///   turn, yielding so cancellations interleave and RAM never spikes.
nonisolated final class StreamingFileLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
  static let scheme = "opencode-stream"
  /// Default bulk window for playback (16 MiB).
  static let windowBytes: Int64 = 16 * 1024 * 1024
  /// Smaller window for poster extraction (also warms the first 2 MiB head).
  static let posterWindowBytes: Int64 = 2 * 1024 * 1024
  /// Window size and concurrency when a single TCP flow limits throughput.
  static let parallelWindowBytes: Int64 = 4 * 1024 * 1024
  static let parallelConcurrency = 4
  /// Uncached reads up to this length are fetched in one request.
  static let wholeReadBytes: Int64 = 4 * 1024 * 1024
  /// Small disjoint reads (e.g. a tail `moov` atom) run on a priority slot
  /// without tearing down the active head stream.
  static let priorityReadBytes: Int64 = 1 * 1024 * 1024
  /// Speculative read-ahead cap ahead of playback (and while paused).
  static let readAheadBytes: Int64 = 48 * 1024 * 1024
  static let pausedReadAheadBytes: Int64 = 96 * 1024 * 1024
  /// Paced disk-cache drain to `respond(with:)`.
  static let drainSliceBytes = 256 * 1024
  static let drainTurnBudgetBytes = 1 * 1024 * 1024
  /// How far ahead of an active fetch's cursor a demand still joins it.
  private static let joinDistanceBytes: Int64 = 2 * 1024 * 1024
  /// How long an in-flight cached fetch lingers after AVFoundation cancels a
  /// request, bridging its immediate follow-up request at the next offset.
  private static let retainGrace: DispatchTimeInterval = .milliseconds(350)
  /// Waits before a dropped read goes again, from where it stopped.
  static let retryDelays: [DispatchTimeInterval] = [.milliseconds(150), .milliseconds(400)]
  private static let isWarmingHead = Mutex(false)

  enum Mode: Sendable {
    case playback
    case poster
  }

  /// One pool for every player and probe, so requests reuse warm TLS sockets.
  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpMaximumConnectionsPerHost = 6
    P2pURLProtocol.install(on: configuration)
    return URLSession(configuration: configuration)
  }()

  struct WantedBytes: Equatable, Sendable {
    var offset: Int64
    var length: Int
    var toEnd: Bool
  }

  /// One range AVFoundation asked for. Touched only on `queue`.
  private final class Load: @unchecked Sendable {
    let request: any StreamingRequest
    let startOffset: Int64
    /// The next byte to deliver to `request`.
    var offset: Int64
    /// Exclusive stop offset; nil means EOF.
    let end: Int64?
    let isChunked: Bool
    /// Asked for length and type alone: its bytes aren't handed over.
    let isInfoOnly: Bool
    let hasInfo: Bool
    var isDescribed = false
    var isDone = false
    /// Used only on the uncached direct path.
    var directFetchID: Int?

    init(_ request: any StreamingRequest) {
      self.request = request
      let wanted = request.wantedBytes ?? WantedBytes(offset: 0, length: 2, toEnd: false)
      isInfoOnly = request.wantedBytes == nil
      hasInfo = request.wantsContentInfo
      startOffset = wanted.offset
      offset = wanted.offset
      let isOpenEnded = wanted.toEnd || wanted.length <= 0
      end = isOpenEnded ? nil : wanted.offset + Int64(wanted.length)
      isChunked = isOpenEnded || Int64(wanted.length) > StreamingFileLoader.wholeReadBytes
    }
  }

  /// One upstream HTTP `Range` transfer. Touched only on `queue`.
  private final class Fetch: @unchecked Sendable {
    let id: Int
    let range: Range<Int64>
    var cursor: Int64
    /// Early stop used when escalating a 16 MiB flow into 4×4 MiB windows.
    var softStop: Int64?
    let isPriority: Bool
    /// Non-nil only for the uncached direct path.
    weak var directLoad: Load?
    var task: URLSessionDataTask?
    var route: MediaRoute?
    var sentIfRange = false
    var retries = 0
    var isDone = false
    var firstByteAt: ContinuousClock.Instant?
    var bytesReceived: Int64 = 0

    var effectiveEnd: Int64 { softStop.map { min($0, range.upperBound) } ?? range.upperBound }
    var window: ClosedRange<Int64> { cursor...(range.upperBound - 1) }

    init(id: Int, range: Range<Int64>, isPriority: Bool = false, directLoad: Load? = nil) {
      self.id = id
      self.range = range
      self.cursor = range.lowerBound
      self.isPriority = isPriority
      self.directLoad = directLoad
    }
  }

  private let request: URLRequest
  private let server: OpenCodeServer?
  private let link: ServerLinkClient
  private let mime: String?
  private let fileName: String
  private let contentType: String?
  private let cache: VideoStreamCache
  private let cacheSource: String?
  private let mode: Mode
  private let bulkWindowBytes: Int64
  private let trustsMetadata: Bool
  private let lastError = Mutex<AgentFileError?>(nil)
  private let publishedEntry = Mutex<VideoStreamCache.Entry?>(nil)
  private let completedHandler = Mutex<(@Sendable (URL) -> Void)?>(nil)
  private let queue = DispatchQueue(label: "ai.opencode.streaming-file-loader")

  var failureError: AgentFileError? { lastError.withLock { $0 } }

  /// Called once (off the main actor) if streaming fills every byte of the file
  /// in `VideoStreamCache`.
  func setOnCompleted(_ handler: (@Sendable (URL) -> Void)?) {
    let alreadyComplete = publishedEntry.withLock { entry -> URL? in
      guard let entry, entry.isComplete else { return nil }
      return entry.dataURL
    }
    completedHandler.withLock { $0 = handler }
    if let alreadyComplete, let handler { handler(alreadyComplete) }
  }

  /// Contiguous cached end position as a `0...1` fraction starting near
  /// `fraction`, for rendering disk-backed buffering progress on the scrubber.
  func cachedEndFraction(from fraction: Double) -> Double? {
    guard let entry = publishedEntry.withLock({ $0 }), entry.totalLength > 0 else { return nil }
    let clamped = min(max(fraction, 0), 1)
    let offset = min(entry.totalLength - 1, Int64(clamped * Double(entry.totalLength)))
    let avail = entry.availableLength(from: offset)
    guard avail > 0 else { return nil }
    return min(1, Double(offset + avail) / Double(entry.totalLength))
  }

  // Touched only on `queue`.
  private var loads: [ObjectIdentifier: Load] = [:]
  private var fetches: [Int: Fetch] = [:]
  private var fetchByTask: [Int: Fetch] = [:]
  private var nextFetchID = 1
  private var entityTag: String?
  private var totalLength: Int64?
  private var lease: VideoStreamCache.Lease?
  private var didReportComplete = false
  /// The player has bytes of this version: another can't follow them.
  private var hasDelivered = false
  /// Off once a server answers `If-Range` with 200 for an unchanged file.
  private var sendsIfRange = true
  private var isInvalidated = false
  private var isDrainScheduled = false
  private var idleGeneration = 0

  // Playback hints (touched only on `queue`).
  private var hasPlayhead = false
  private var playheadByte: Int64 = 0
  private var isPaused = false
  private var isWaitingForData = false
  private var durationSeconds: TimeInterval?

  // Adaptive 1×16 MiB <-> 4×4 MiB state (touched only on `queue`).
  private enum FlowMode { case single, probing(since: ContinuousClock.Instant, bytes: Int64, baselineBps: Double), parallel }
  private var flowMode: FlowMode = .single
  private var multiFlowRejected = false

  /// `entityTag` and `totalLength` are what an earlier read of the file learned.
  /// `trustsMetadata` allows answering pure info requests and cached head bytes
  /// without waiting on a fresh network round trip.
  init(
    request: URLRequest, server: OpenCodeServer? = nil, mime: String?, fileName: String,
    entityTag: String? = nil, totalLength: Int64? = nil,
    cache: VideoStreamCache = .disabled, cacheSource: String? = nil,
    mode: Mode = .playback, trustsMetadata: Bool = false,
    durationHint: TimeInterval? = nil, windowBytes: Int64? = nil
  ) {
    @Dependency(\.serverLink) var link
    self.link = link
    self.request = AgentFileLoader.authorizedRequest(request, server: server)
    self.server = server
    self.mime = mime
    self.fileName = fileName
    self.entityTag = entityTag
    self.totalLength = totalLength.flatMap { $0 > 0 ? $0 : nil }
    self.cache = cache
    self.cacheSource = cacheSource
    self.mode = mode
    self.trustsMetadata = trustsMetadata
    self.durationSeconds = durationHint.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    self.bulkWindowBytes = windowBytes ?? (mode == .poster ? Self.posterWindowBytes : Self.windowBytes)
    contentType = (mime.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: AttachmentFileType.fileExtension(fileName)))?.identifier
    super.init()
  }

  func makeAsset() -> AVURLAsset? {
    guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    components.scheme = Self.scheme
    guard let streamURL = components.url else { return nil }
    let asset = AVURLAsset(url: streamURL)
    asset.resourceLoader.setDelegate(self, queue: queue)
    return asset
  }

  /// Updates the loader's playback position and stall/pause state so the
  /// 48 MiB read-ahead window advances, paused 4K clips keep buffering up to
  /// 96 MiB on disk, and VBR stalls can never deadlock behind a byte estimate.
  func updatePlayback(fraction: Double?, isPaused: Bool, isWaiting: Bool, duration: TimeInterval?) {
    queue.async { [weak self] in
      guard let self, !isInvalidated else { return }
      if let duration, duration.isFinite, duration > 0 { durationSeconds = duration }
      let wasPaused = self.isPaused
      let wasWaiting = self.isWaitingForData
      let oldByte = playheadByte
      self.isPaused = isPaused
      self.isWaitingForData = isWaiting
      if let fraction, fraction.isFinite, let total = totalLength {
        hasPlayhead = true
        playheadByte = Int64(min(max(fraction, 0), 1) * Double(total))
      }
      if playheadByte != oldByte || isPaused != wasPaused || (isWaiting && !wasWaiting) {
        if lease != nil {
          scheduleDrain()
          scheduleCachedFetches()
        }
      }
    }
  }

  /// Stops every read and flushes/releases the cache lease.
  func invalidate() {
    queue.async { [self] in
      guard !isInvalidated else { return }
      isInvalidated = true
      for fetch in Array(fetches.values) { cancelFetch(fetch) }
      for load in Array(loads.values) {
        load.isDone = true
        load.request.finish(URLError(.cancelled))
      }
      loads.removeAll()
      publishedEntry.withLock { $0 = nil }
      lease?.release()
      lease = nil
    }
  }

  /// The Range header for one AVFoundation request.
  static func rangeHeader(offset: Int64, length: Int, toEnd: Bool) -> String {
    if toEnd || length <= 0 { return "bytes=\(offset)-" }
    return "bytes=\(offset)-\(offset + Int64(length) - 1)"
  }

  /// The next bytes to read, or nil once there are none: `end` is where the
  /// range stops (nil at the file's end), `total` the file's length if known.
  static func window(
    offset: Int64, end: Int64?, total: Int64?, isChunked: Bool, windowBytes: Int64 = StreamingFileLoader.windowBytes
  ) -> ClosedRange<Int64>? {
    let limit = [end, total].compactMap { $0 }.min()
    if let limit, offset >= limit { return nil }
    let stop = isChunked ? min(limit ?? .max, offset + windowBytes) : limit ?? offset + windowBytes
    return offset...(stop - 1)
  }

  // MARK: AVAssetResourceLoaderDelegate

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    begin(Load(loadingRequest))
    return true
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
    guard let load = loads.removeValue(forKey: ObjectIdentifier(loadingRequest)) else { return }
    load.isDone = true
    if let id = load.directFetchID, let fetch = fetches[id] {
      cancelFetch(fetch)
      return
    }
    if loads.isEmpty { scheduleIdleCheck() } else { scheduleCachedFetches() }
  }

  /// Serves `request`, as AVFoundation's own arrive.
  func serve(_ request: any StreamingRequest) {
    let load = Load(request)
    queue.async { self.begin(load) }
  }

  // MARK: Dispatching

  private func openLeaseIfPossible() {
    guard lease == nil, cache.isEnabled, let source = cacheSource,
          let total = totalLength, let tag = VideoStreamCache.normalizedTag(entityTag)
    else { return }
    let serverID = server?.persistenceID ?? request.url?.host ?? "local"
    let key = VideoStreamCache.cacheKey(serverID: serverID, source: source, entityTag: tag)
    guard let opened = cache.open(key: key, totalLength: total, entityTag: tag, mime: mime, fileName: fileName) else { return }
    lease = opened
    publishedEntry.withLock { $0 = opened.entry }
  }

  private func begin(_ load: Load) {
    guard !isInvalidated else { return load.request.finish(URLError(.cancelled)) }
    guard !load.request.isCancelled else { return }
    idleGeneration &+= 1
    if trustsMetadata { openLeaseIfPossible() }
    if trustsMetadata, load.isInfoOnly, let total = totalLength, contentType != nil {
      load.request.describe(contentType: contentType, length: total)
      load.isDone = true
      load.request.finish(nil)
      return
    }
    loads[ObjectIdentifier(load.request)] = load
    if lease != nil {
      drain()
      scheduleCachedFetches()
    } else {
      readNextDirect(load)
    }
  }

  private func scheduleIdleCheck() {
    idleGeneration &+= 1
    let gen = idleGeneration
    queue.asyncAfter(deadline: .now() + Self.retainGrace) { [weak self] in
      guard let self, !isInvalidated, idleGeneration == gen, loads.isEmpty else { return }
      // Keep buffering ahead while paused on an unconstrained link; otherwise
      // stop idle upstream transfers (bytes already written stay on disk).
      guard !shouldBufferWhilePaused else { return }
      for fetch in Array(fetches.values) where fetch.directLoad == nil { cancelFetch(fetch) }
    }
  }

  private var isConstrained: Bool { NetworkPathMonitor.shared.shouldDeferLargePrefetch }

  private var shouldBufferWhilePaused: Bool {
    mode == .playback && isPaused && !isConstrained && lease != nil && hasPlayhead
  }

  private var effectiveReadAhead: Int64 {
    if mode == .poster { return Self.posterWindowBytes }
    return shouldBufferWhilePaused ? Self.pausedReadAheadBytes : Self.readAheadBytes
  }

  private func loadLimit(_ load: Load) -> Int64? {
    [load.end, totalLength].compactMap { $0 }.min()
  }

  /// Upper bound on bytes delivered to `load.request.respond(with:)` right now.
  /// Always lets bounded small reads and stalled/waiting players proceed so a
  /// VBR playhead estimate can never deadlock playback.
  private func deliveryCap(for load: Load) -> Int64 {
    guard hasPlayhead, mode == .playback, let total = totalLength else { return .max }
    if let end = load.end, end - load.startOffset <= Self.wholeReadBytes { return total }
    if isWaitingForData { return min(total, max(load.offset, playheadByte) + Self.readAheadBytes) }
    let anchor = max(load.startOffset, playheadByte)
    return min(total, anchor + Self.readAheadBytes)
  }

  // MARK: Paced disk drain (cached path)

  private func scheduleDrain() {
    guard !isDrainScheduled, !isInvalidated else { return }
    isDrainScheduled = true
    queue.async { [weak self] in
      guard let self else { return }
      isDrainScheduled = false
      drain()
    }
  }

  private func drain() {
    guard !isInvalidated, let entry = lease?.entry else { return }
    var budget = Self.drainTurnBudgetBytes
    var wantsMore = false
    for load in Array(loads.values) where load.directFetchID == nil {
      guard isWanted(load) else { continue }
      let limit = loadLimit(load) ?? entry.totalLength
      if load.isInfoOnly {
        describeIfNeeded(load)
        finishLoad(load)
        continue
      }
      if load.offset >= limit {
        describeIfNeeded(load)
        finishLoad(load)
        continue
      }
      let cap = min(limit, deliveryCap(for: load))
      while load.offset < cap, budget > 0 {
        guard !load.request.isCancelled else {
          removeLoad(load)
          break
        }
        let want = Int(min(Int64(min(Self.drainSliceBytes, budget)), cap - load.offset))
        guard want > 0, let chunk = entry.read(at: load.offset, maxLength: want), !chunk.isEmpty else { break }
        describeIfNeeded(load)
        hasDelivered = true
        load.offset += Int64(chunk.count)
        budget -= chunk.count
        load.request.respond(with: chunk)
      }
      if !load.isDone {
        if load.offset >= limit {
          finishLoad(load)
        } else if load.offset < cap, entry.availableLength(from: load.offset) > 0 {
          wantsMore = true
        }
      }
    }
    if wantsMore { scheduleDrain() }
  }

  private func describeIfNeeded(_ load: Load) {
    guard !load.isDescribed else { return }
    load.isDescribed = true
    load.request.describe(contentType: contentType, length: totalLength)
  }

  // MARK: Decoupled cached fetcher & adaptive concurrency

  private func scheduleCachedFetches() {
    guard !isInvalidated, let entry = lease?.entry else { return }
    let total = entry.totalLength
    if entry.isComplete {
      reportCompleteIfNeeded(entry)
      return
    }
    let activeLoads = loads.values.filter { !$0.isDone && !$0.request.isCancelled && $0.directFetchID == nil && !$0.isInfoOnly }
    guard !activeLoads.isEmpty || shouldBufferWhilePaused else { return }

    // 1. Identify loads currently blocked on uncached bytes.
    var urgent: [Load] = []
    for load in activeLoads {
      let limit = loadLimit(load) ?? total
      let cap = min(limit, deliveryCap(for: load))
      if load.offset < cap, entry.availableLength(from: load.offset) == 0 {
        urgent.append(load)
      }
    }

    // 2. Serve small disjoint reads (e.g. tail `moov`) on a priority slot ONLY
    //    while a distant bulk stream is already active, so sequential 64 KiB
    //    reads still coalesce into a single 16 MiB bulk window.
    let activeBulk = fetches.values.filter { !$0.isDone && !$0.isPriority && $0.directLoad == nil }
    var priorityCount = fetches.values.count { !$0.isDone && $0.isPriority }
    if !activeBulk.isEmpty {
      for load in urgent where priorityCount < 2 {
        let limit = loadLimit(load) ?? total
        let remaining = limit - load.offset
        guard load.offset > 0, remaining > 0, remaining <= Self.priorityReadBytes else { continue }
        let isDisjoint = activeBulk.allSatisfy { abs($0.cursor - load.offset) > bulkWindowBytes }
        guard isDisjoint, !isCovered(load.offset, within: Self.joinDistanceBytes) else { continue }
        guard let gap = entry.missing(in: load.offset..<limit).first else { continue }
        startFetch(range: gap, isPriority: true)
        priorityCount += 1
      }
    }

    // 3. Determine bulk anchor & search horizon (strictly capped to
    //    `playheadByte + effectiveReadAhead`, exempting active demand/seeks).
    let isParallel: Bool = switch flowMode {
    case .single: false
    case .probing, .parallel: !isConstrained && mode == .playback
    }
    let maxBulk = isParallel ? Self.parallelConcurrency : 1
    let winSize = isParallel ? Self.parallelWindowBytes : bulkWindowBytes

    let bulkUrgent = urgent.filter { load in
      !fetches.values.contains { !$0.isDone && $0.isPriority && covers($0, offset: load.offset, within: Self.joinDistanceBytes) }
    }
    let anchor: Int64
    let capBase: Int64
    let isDemand: Bool
    if let first = bulkUrgent.min(by: { $0.offset < $1.offset }) {
      anchor = first.offset
      capBase = (hasPlayhead && !isWaitingForData) ? max(playheadByte, first.startOffset) : first.offset
      isDemand = true
    } else if let primary = activeLoads.min(by: { $0.offset < $1.offset }) {
      anchor = max(playheadByte, primary.startOffset)
      capBase = anchor
      isDemand = false
    } else if shouldBufferWhilePaused {
      anchor = playheadByte
      capBase = playheadByte
      isDemand = false
    } else {
      return
    }
    let horizon = min(total, capBase + effectiveReadAhead)
    let searchEnd = (isDemand && anchor >= horizon) ? min(total, anchor + winSize) : horizon
    guard anchor < searchEnd else { return }

    // 4. Cancel distant bulk fetches on a seek so the new position gets the pipe.

    if isDemand, !isCovered(anchor, within: Self.joinDistanceBytes) {
      let bulk = fetches.values.filter { !$0.isDone && !$0.isPriority && $0.directLoad == nil }
      for fetch in bulk where !covers(fetch, offset: anchor, within: Self.joinDistanceBytes) {
        let usefulToAnother = activeLoads.contains { covers(fetch, offset: $0.offset, within: Self.joinDistanceBytes) }
        let keepEnd = max(searchEnd, anchor + Self.pausedReadAheadBytes)
        if !usefulToAnother && (maxBulk == 1 || fetch.cursor < anchor || fetch.cursor >= keepEnd) {
          cancelFetch(fetch)
        }
      }
    }

    // 5. Fill missing spans up to `maxBulk` concurrent windows.
    var bulkCount = fetches.values.count { !$0.isDone && !$0.isPriority && $0.directLoad == nil }
    while bulkCount < maxBulk {
      guard let gap = nextUncoveredGap(in: anchor..<searchEnd, entry: entry) else { break }
      let end = min(gap.upperBound, gap.lowerBound + winSize)
      guard end > gap.lowerBound else { break }
      startFetch(range: gap.lowerBound..<end, isPriority: false)
      bulkCount += 1
    }
  }

  private func covers(_ fetch: Fetch, offset: Int64, within distance: Int64) -> Bool {
    guard !fetch.isDone else { return false }
    return fetch.cursor <= offset && offset < fetch.effectiveEnd && (offset - fetch.cursor) <= distance
  }

  private func isCovered(_ offset: Int64, within distance: Int64) -> Bool {
    fetches.values.contains { $0.directLoad == nil && covers($0, offset: offset, within: distance) }
  }

  private func nextUncoveredGap(in range: Range<Int64>, entry: VideoStreamCache.Entry) -> Range<Int64>? {
    var covered = entry.spans
    for fetch in fetches.values where !fetch.isDone && fetch.directLoad == nil && fetch.cursor < fetch.effectiveEnd {
      _ = VideoStreamCache.Spans.insert(.init(start: fetch.cursor, end: fetch.effectiveEnd), into: &covered)
    }
    return VideoStreamCache.Spans.missing(in: range, from: covered).first
  }

  private func startFetch(range: Range<Int64>, isPriority: Bool, directLoad: Load? = nil) {
    let id = nextFetchID
    nextFetchID &+= 1
    let fetch = Fetch(id: id, range: range, isPriority: isPriority, directLoad: directLoad)
    fetches[id] = fetch
    directLoad?.directFetchID = id
    dispatch(fetch)
  }

  private func dispatch(_ fetch: Fetch) {
    guard !isInvalidated, !fetch.isDone, fetch.cursor < fetch.range.upperBound else { return }
    // Choose the server address per request so leaving home mid-video switches cleanly.
    Task { [weak self, request, server, link] in
      let route = await MediaRoute(request, server: server, link: link)
      guard let self else { return }
      queue.async { self.send(fetch, route) }
    }
  }

  private func send(_ fetch: Fetch, _ route: MediaRoute) {
    guard !isInvalidated, !fetch.isDone, fetch.cursor < fetch.range.upperBound else { return }
    if let load = fetch.directLoad, !isWanted(load) {
      cancelFetch(fetch)
      return
    }
    var ranged = route.request
    let win = fetch.window
    ranged.setValue("bytes=\(win.lowerBound)-\(win.upperBound)", forHTTPHeaderField: "Range")
    let tag = sendsIfRange ? entityTag : nil
    if let tag { ranged.setValue(tag, forHTTPHeaderField: "If-Range") }
    let task = Self.session.dataTask(with: ranged)
    task.delegate = self
    fetch.route = route
    fetch.sentIfRange = tag != nil
    fetch.task = task
    fetchByTask[task.taskIdentifier] = fetch
    task.resume()
  }

  private func noteThroughput(_ bytes: Int, on fetch: Fetch) {
    guard mode == .playback, !fetch.isPriority, fetch.directLoad == nil, !isConstrained,
          let total = totalLength, total >= Self.windowBytes,
          let duration = durationSeconds, duration > 0
    else { return }
    let now = ContinuousClock.now
    if fetch.firstByteAt == nil { fetch.firstByteAt = now }
    switch flowMode {
    case .single:
      guard !multiFlowRejected, let start = fetch.firstByteAt, fetch.bytesReceived >= 2 * 1024 * 1024 else { return }
      let elapsed = seconds(start.duration(to: now))
      guard elapsed >= 0.8 else { return }
      let bps = Double(fetch.bytesReceived) / elapsed
      let neededBps = Double(total) / duration
      guard bps < neededBps * 1.15 else { return }
      // Single TCP flow is below the clip's bitrate: split ahead and probe 4×4 MiB.
      if fetch.range.upperBound - fetch.cursor > Self.parallelWindowBytes {
        fetch.softStop = fetch.cursor + Self.parallelWindowBytes
      }
      flowMode = .probing(since: now, bytes: 0, baselineBps: bps)
      scheduleCachedFetches()
    case let .probing(since, seen, baselineBps):
      let next = seen + Int64(bytes)
      let elapsed = seconds(since.duration(to: now))
      guard elapsed >= 1.5, next >= 4 * 1024 * 1024 else {
        flowMode = .probing(since: since, bytes: next, baselineBps: baselineBps)
        return
      }
      let aggregateBps = Double(next) / elapsed
      if aggregateBps >= baselineBps * 1.25 {
        flowMode = .parallel
      } else {
        // Shared bottleneck: drop back to 1×16 MiB so the head gets full bandwidth.
        flowMode = .single
        multiFlowRejected = true
      }
    case .parallel:
      break
    }
  }

  private func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
  }

  // MARK: Direct uncached path

  private func readNextDirect(_ load: Load) {
    guard isWanted(load) else { return }
    guard let win = Self.window(
      offset: load.offset, end: load.end, total: totalLength, isChunked: load.isChunked, windowBytes: bulkWindowBytes
    ) else {
      return finishLoad(load)
    }
    startFetch(range: win.lowerBound..<(win.upperBound + 1), isPriority: false, directLoad: load)
  }

  // MARK: Lifecycle helpers

  private func isWanted(_ load: Load) -> Bool {
    guard !load.isDone else { return false }
    guard !load.request.isCancelled else {
      removeLoad(load)
      return false
    }
    return true
  }

  private func removeLoad(_ load: Load) {
    load.isDone = true
    loads.removeValue(forKey: ObjectIdentifier(load.request))
    if let id = load.directFetchID, let fetch = fetches[id] { cancelFetch(fetch) }
  }

  private func finishLoad(_ load: Load, error: (any Error)? = nil) {
    guard !load.isDone else { return }
    removeLoad(load)
    load.request.finish(error)
    if loads.isEmpty, lease != nil { scheduleIdleCheck() }
  }

  private func stopTask(_ fetch: Fetch) {
    guard let task = fetch.task else { return }
    fetch.task = nil
    fetchByTask.removeValue(forKey: task.taskIdentifier)
    task.cancel()
  }

  private func cancelFetch(_ fetch: Fetch) {
    fetch.isDone = true
    stopTask(fetch)
    fetches.removeValue(forKey: fetch.id)
    if let load = fetch.directLoad, load.directFetchID == fetch.id { load.directFetchID = nil }
  }

  private func failAllLoads(_ error: any Error) {
    if let failure = error as? AgentFileError { lastError.withLock { $0 = failure } }
    for fetch in Array(fetches.values) { cancelFetch(fetch) }
    for load in Array(loads.values) { finishLoad(load, error: error) }
  }

  private func retry(_ fetch: Fetch, after error: any Error) {
    stopTask(fetch)
    guard !isInvalidated, !fetch.isDone else { return }
    guard fetch.retries < Self.retryDelays.count else {
      if let failure = error as? AgentFileError { lastError.withLock { $0 = failure } }
      AppLog.network.notice("File stream failed after \(fetch.retries) retries: \(OpenCodeClient.logDescription(error))")
      if let load = fetch.directLoad {
        cancelFetch(fetch)
        finishLoad(load, error: error)
      } else {
        let failedOffset = fetch.cursor
        cancelFetch(fetch)
        // Fail only loads blocked on this range (speculative prefetch retries on demand).
        let blocked = loads.values.filter { $0.directFetchID == nil && $0.offset >= failedOffset && $0.offset < fetch.range.upperBound }
        for load in blocked { finishLoad(load, error: error) }
      }
      return
    }
    let delay = Self.retryDelays[fetch.retries]
    fetch.retries += 1
    queue.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, !isInvalidated, !fetch.isDone else { return }
      if let load = fetch.directLoad, !isWanted(load) { return cancelFetch(fetch) }
      dispatch(fetch)
    }
  }

  private func reportCompleteIfNeeded(_ entry: VideoStreamCache.Entry) {
    guard !didReportComplete, entry.isComplete else { return }
    didReportComplete = true
    entry.flush()
    if let handler = completedHandler.withLock({ $0 }) { handler(entry.dataURL) }
  }

  // MARK: Answers

  enum Verdict: Equatable, Sendable {
    case accept
    /// Read the same bytes again without naming a version: nothing has been
    /// delivered from the old one, or the server doesn't compare these tags.
    case readAgain(keepsTag: Bool)
    /// A different file is there now.
    case changed
    case retry(AgentFileError)
    case reject(AgentFileError)
  }

  /// What a response to a ranged read means.
  static func verdict(
    status: Int, responseTag: String?, knownTag: String?, sentIfRange: Bool, hasDelivered: Bool
  ) -> Verdict {
    let isSameVersion = responseTag.flatMap { tag in knownTag.map { opaque(tag) == opaque($0) } }
    switch status {
    case 206:
      return isSameVersion == false && hasDelivered ? .changed : .accept
    case 200 where sentIfRange:
      if isSameVersion == true { return .readAgain(keepsTag: true) }
      return hasDelivered ? .changed : .readAgain(keepsTag: false)
    case 408, 429, 500, 502, 503, 504:
      return .retry(.server(status))
    default:
      return .reject(AgentFileError.from(status: status) ?? .server(status))
    }
  }

  /// A tag without its weak mark: the server compares them so.
  private static func opaque(_ tag: String) -> Substring {
    let tag = tag.trimmingCharacters(in: .whitespaces)
    return tag.lowercased().hasPrefix("w/") ? tag.dropFirst(2) : tag[...]
  }

  private func received(_ response: URLResponse, task: Int) -> URLSession.ResponseDisposition {
    guard let fetch = fetchByTask[task], !fetch.isDone, !isInvalidated else { return .cancel }
    if let load = fetch.directLoad, !isWanted(load) {
      cancelFetch(fetch)
      return .cancel
    }
    guard let http = response as? HTTPURLResponse else {
      retry(fetch, after: URLError(.badServerResponse))
      return .cancel
    }
    let tag = http.value(forHTTPHeaderField: "ETag")
    switch Self.verdict(
      status: http.statusCode, responseTag: tag, knownTag: entityTag, sentIfRange: fetch.sentIfRange, hasDelivered: hasDelivered
    ) {
    case .accept:
      let probe = AgentFileProbe(response: http)
      if let size = probe.size, let totalLength, size != totalLength, hasDelivered { return stopChanged() }
      let versionChanged = !hasDelivered && (
        (tag != nil && entityTag != nil && Self.opaque(tag!) != Self.opaque(entityTag!))
        || (probe.size != nil && totalLength != nil && probe.size != totalLength)
      )
      if let size = probe.size { totalLength = size }
      if let tag { entityTag = tag }
      if versionChanged, let old = lease {
        publishedEntry.withLock { $0 = nil }
        old.release()
        lease = nil
      }
      openLeaseIfPossible()
      fetch.route?.answered(at: http.url)
      if let load = fetch.directLoad {
        describeIfNeeded(load)
      } else {
        for load in loads.values where load.directFetchID == nil { describeIfNeeded(load) }
      }
      return .allow
    case let .readAgain(keepsTag):
      stopTask(fetch)
      if keepsTag {
        sendsIfRange = false
      } else {
        entityTag = nil
        totalLength = nil
        if let old = lease {
          publishedEntry.withLock { $0 = nil }
          old.release()
          lease = nil
        }
      }
      dispatch(fetch)
      return .cancel
    case .changed:
      return stopChanged()
    case let .retry(error):
      retry(fetch, after: error)
      return .cancel
    case let .reject(error):
      lastError.withLock { $0 = error }
      AppLog.network.notice("File stream range rejected: status=\(http.statusCode)")
      if let load = fetch.directLoad {
        cancelFetch(fetch)
        finishLoad(load, error: error)
      } else {
        failAllLoads(error)
      }
      return .cancel
    }
  }

  private func stopChanged() -> URLSession.ResponseDisposition {
    let error = AgentFileError.network(AgentFileError.playbackFailedMessage)
    AppLog.network.notice("File stream stopped: the file changed while it played")
    failAllLoads(error)
    return .cancel
  }

  private func received(_ data: Data, task: Int) {
    guard let fetch = fetchByTask[task], !fetch.isDone, !isInvalidated else { return }
    let room = fetch.range.upperBound - fetch.cursor
    let chunk = Int64(data.count) > room ? Data(data.prefix(Int(room))) : data
    guard !chunk.isEmpty else { return }
    let writeOffset = fetch.cursor
    fetch.cursor += Int64(chunk.count)
    fetch.bytesReceived += Int64(chunk.count)
    fetch.retries = 0

    if let entry = lease?.entry {
      let complete = entry.write(chunk, at: writeOffset)
      if complete { reportCompleteIfNeeded(entry) }
    }

    if let load = fetch.directLoad {
      guard isWanted(load), !load.isInfoOnly else { return }
      load.offset += Int64(chunk.count)
      hasDelivered = true
      load.request.respond(with: chunk)
      return
    }

    // Stream live head bytes straight to any waiting reader with zero `pread`.
    var needsDrain = false
    let chunkEnd = writeOffset + Int64(chunk.count)
    for load in Array(loads.values) where load.directFetchID == nil {
      guard isWanted(load) else { continue }
      if load.isInfoOnly {
        describeIfNeeded(load)
        finishLoad(load)
        continue
      }
      guard load.offset >= writeOffset, load.offset < chunkEnd else { continue }
      let limit = loadLimit(load) ?? .max
      let cap = min(limit, deliveryCap(for: load))
      guard load.offset < cap else { continue }
      let start = Int(load.offset - writeOffset)
      let take = Int(min(chunkEnd, cap) - load.offset)
      guard take > 0 else { continue }
      describeIfNeeded(load)
      hasDelivered = true
      load.offset += Int64(take)
      let slice = (start == 0 && take == chunk.count) ? chunk : Data(chunk.dropFirst(start).prefix(take))
      load.request.respond(with: slice)
      if load.offset >= limit {
        finishLoad(load)
      } else if let entry = lease?.entry, entry.availableLength(from: load.offset) > 0 {
        needsDrain = true
      }
    }
    if needsDrain { scheduleDrain() }
    noteThroughput(chunk.count, on: fetch)

    if let stop = fetch.softStop, fetch.cursor >= stop {
      cancelFetch(fetch)
      scheduleCachedFetches()
    }
  }

  private func completed(task: Int, error: (any Error)?) {
    guard let fetch = fetchByTask.removeValue(forKey: task) else { return }
    fetch.task = nil
    guard !fetch.isDone, !isInvalidated else { return }
    if let error {
      fetch.route?.failed(error)
      return retry(fetch, after: error)
    }
    if let load = fetch.directLoad {
      cancelFetch(fetch)
      guard isWanted(load) else { return }
      if load.isInfoOnly { return finishLoad(load) }
      let reachedEnd = fetch.cursor >= fetch.range.upperBound || (totalLength.map { fetch.cursor >= $0 } ?? false)
      if reachedEnd {
        // If the first response opened a cache lease, upgrade subsequent reads to it.
        if lease != nil {
          drain()
          scheduleCachedFetches()
        } else {
          readNextDirect(load)
        }
        return
      }
      if totalLength == nil, fetch.cursor > fetch.range.lowerBound { return finishLoad(load) }
      // Short read: retry from `fetch.cursor`.
      let resume = Fetch(id: nextFetchID, range: fetch.cursor..<fetch.range.upperBound, directLoad: load)
      nextFetchID &+= 1
      resume.retries = fetch.retries
      fetches[resume.id] = resume
      load.directFetchID = resume.id
      retry(resume, after: URLError(.networkConnectionLost))
      return
    }

    let targetEnd = min(fetch.effectiveEnd, totalLength ?? fetch.effectiveEnd)
    if fetch.cursor >= targetEnd {
      cancelFetch(fetch)
      if lease != nil {
        drain()
        scheduleCachedFetches()
      } else {
        for load in Array(loads.values) where load.directFetchID == nil { readNextDirect(load) }
      }
      return
    }
    retry(fetch, after: URLError(.networkConnectionLost))
  }

  // MARK: Gap-only materialization (Save to Photos / Share)

  /// Fills only the missing byte ranges of `probe`'s version in `cache` and
  /// installs a complete, properly named copy at `destination`. Returns `nil`
  /// when caching doesn't apply (or the file changed mid-fill), so callers
  /// fall back to `AgentFileLoader.download`.
  @concurrent
  static func materialize(
    request: URLRequest, server: OpenCodeServer, source: String, probe: AgentFileProbe,
    fileName: String, to destination: URL, cache: VideoStreamCache,
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> URL? {
    guard cache.isEnabled, probe.supportsRanges, let total = probe.size, total > 0,
          let rawTag = probe.entityTag, let tag = VideoStreamCache.normalizedTag(rawTag)
    else { return nil }
    let key = VideoStreamCache.cacheKey(serverID: server.persistenceID, source: source, entityTag: tag)
    guard let lease = cache.open(key: key, totalLength: total, entityTag: tag, mime: probe.mime, fileName: fileName) else { return nil }
    defer { lease.release() }
    let entry = lease.entry
    let chunkSize: Int64 = 8 * 1024 * 1024
    let base = AgentFileLoader.authorizedRequest(request, server: server)
    progress(entry.cachedBytes, total)
    while let gap = entry.missing(in: 0..<total).first {
      try Task.checkCancellation()
      let end = min(gap.upperBound, gap.lowerBound + chunkSize)
      let route = await MediaRoute(base, server: server)
      var ranged = route.request
      ranged.setValue("bytes=\(gap.lowerBound)-\(end - 1)", forHTTPHeaderField: "Range")
      ranged.setValue(rawTag, forHTTPHeaderField: "If-Range")
      let expected = Int(end - gap.lowerBound)
      guard let (data, http) = try await BoundedRangeFetch.load(ranged, maxBytes: expected, expectedTag: tag),
            data.count == expected
      else { return nil }
      route.answered(at: http.url)
      let before = entry.cachedBytes
      _ = entry.write(data, at: gap.lowerBound)
      // If disk write failed (e.g. ENOSPC), bail out instead of looping forever.
      guard entry.cachedBytes > before || entry.availableLength(from: gap.lowerBound) >= end - gap.lowerBound else { return nil }
      progress(entry.cachedBytes, total)
    }
    guard entry.isComplete else { return nil }
    entry.flush()
    let validators = AgentFileLoader.Validators(entityTag: probe.entityTag, lastModified: probe.lastModified)
    return try AgentFileLoader.installCachedCopy(from: entry.dataURL, to: destination, validators: validators)
  }

  /// Pre-warms up to `posterWindowBytes` (2 MiB) at offset 0 for a visible
  /// video card so tapping Play opens `moov` and the first frames from disk.
  @concurrent
  static func warmHead(
    request: URLRequest, server: OpenCodeServer, source: String, probe: AgentFileProbe,
    fileName: String, cache: VideoStreamCache
  ) async {
    guard cache.isEnabled, probe.supportsRanges, let total = probe.size, total > 0,
          let rawTag = probe.entityTag, let tag = VideoStreamCache.normalizedTag(rawTag),
          !NetworkPathMonitor.shared.isExpensive, !NetworkPathMonitor.shared.shouldDeferLargePrefetch
    else { return }
    let acquired = isWarmingHead.withLock { flag -> Bool in
      guard !flag else { return false }
      flag = true
      return true
    }
    guard acquired else { return }
    defer { isWarmingHead.withLock { $0 = false } }
    let key = VideoStreamCache.cacheKey(serverID: server.persistenceID, source: source, entityTag: tag)
    let want = min(total, posterWindowBytes)
    guard let lease = cache.open(key: key, totalLength: total, entityTag: tag, mime: probe.mime, fileName: fileName) else { return }
    defer { lease.release() }
    let entry = lease.entry
    guard let gap = entry.missing(in: 0..<want).first else { return }
    let base = AgentFileLoader.authorizedRequest(request, server: server)
    let route = await MediaRoute(base, server: server)
    var ranged = route.request
    ranged.setValue("bytes=\(gap.lowerBound)-\(want - 1)", forHTTPHeaderField: "Range")
    ranged.setValue(rawTag, forHTTPHeaderField: "If-Range")
    ranged.allowsConstrainedNetworkAccess = false
    ranged.allowsExpensiveNetworkAccess = false
    let expected = Int(want - gap.lowerBound)
    guard !Task.isCancelled,
          let (data, http) = try? await BoundedRangeFetch.load(ranged, maxBytes: expected, expectedTag: tag),
          !data.isEmpty
    else { return }
    route.answered(at: http.url)
    entry.write(data, at: gap.lowerBound)
    entry.flush()
  }

  // MARK: URLSessionDataDelegate

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let task = dataTask.taskIdentifier
    queue.async { completionHandler(self.received(response, task: task)) }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let task = dataTask.taskIdentifier
    queue.async { self.received(data, task: task) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let task = task.taskIdentifier
    queue.async { self.completed(task: task, error: error) }
  }
}
