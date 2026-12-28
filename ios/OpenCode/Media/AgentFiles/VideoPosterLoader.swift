import AVFoundation
import Dependencies
import Foundation
import Synchronization
import UIKit

/// What a video shows before it plays: a frame, its shape and its length. Any
/// of it may be missing; a video without a frame still plays.
nonisolated struct VideoPosterResult: Sendable {
  var image: UIImage?
  /// As shown, turned the right way up.
  var size: CGSize?
  var duration: TimeInterval?
  /// False for one the phone can't open; nil when that isn't known.
  var isPlayable: Bool?
  /// How much there is to download, once the server has said.
  var byteCount: Int64? = nil
  /// False when it can only be downloaded whole.
  var supportsRanges: Bool? = nil
  /// The server has no such file. Only for a read a tap asked for: whether
  /// any other file is there is `MediaAvailability`'s to say.
  var isMissing = false
}

/// Reads videos' posters (and recordings' lengths) for every surface that
/// shows one: at most two at a time, what's on screen first and the latest to
/// appear before the rest, and nothing for what has scrolled away.
///
/// A video that streams costs its index and the first keyframe near the start.
/// One that doesn't is downloaded only up to `downloadLimit`, to the same file
/// the inline player and the full-screen viewer open.
nonisolated enum VideoPosterLoader {
  /// Long-edge pixels of a card's poster.
  static let cardBucket = 1_280
  /// A video that can't stream is downloaded for its poster only up to this.
  static let downloadLimit: Int64 = 25 * 1024 * 1024
  /// A video slower than this gives its place to the next.
  static let extractionTimeout: Duration = .seconds(12)
  /// A video whose frame couldn't be read isn't asked again for this long, so
  /// scrolling past it doesn't read it each time.
  static let retryDelay: Duration = .seconds(30)
  static let concurrentReads = 2

  private static let queue = PosterQueue()
  private static let facts = Mutex(RecencyMap<String, Facts>())
  private static let failures = Mutex(RecencyMap<String, ContinuousClock.Instant>())
  private static let maxFacts = 4_096
  private static let maxFailures = 256

  /// What's known of a file besides its frame. Kept here as well as with the
  /// shapes, which hold nothing for a file that has no size (a recording).
  private struct Facts: Sendable {
    var duration: TimeInterval?
    var isPlayable: Bool?
    var byteCount: Int64?
    var supportsRanges: Bool?
    var entityTag: String?
    var mime: String?
    var lastModified: String?
    var probedAt: ContinuousClock.Instant?
  }

  // MARK: Memory

  /// What's been read, from memory only: safe in a view's body.
  static func cached(
    _ reference: AgentFileReference, server: OpenCodeServer, directory: String?, bucket: Int = cardBucket
  ) -> VideoPosterResult? {
    let key = key(reference, server: server, directory: directory)
    let known = known(key)
    guard reference.kind == .video else { return known }
    @Dependency(\.transcriptImageCache) var pixels
    guard let image = pixels.image(forKey: pixelKey(key, tag: tag(key), bucket: bucket)) else { return known }
    var result = known ?? VideoPosterResult()
    result.image = image
    result.size = result.size ?? image.size
    return result
  }

  /// `cached` without the frame, for a layout that only needs the shape.
  static func remembered(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> VideoPosterResult? {
    known(key(reference, server: server, directory: directory))
  }

  /// A range-capable probe verified within `maxAge`, so tapping Play right
  /// after a poster loads skips a redundant blocking probe round trip.
  static func freshProbe(
    _ reference: AgentFileReference, server: OpenCodeServer, directory: String?, maxAge: Duration = .seconds(5)
  ) -> AgentFileProbe? {
    let key = key(reference, server: server, directory: directory)
    guard let kept = facts.withLock({ $0.peek(source(key)) }),
          kept.supportsRanges == true, let size = kept.byteCount, size > 0,
          let tag = kept.entityTag, let at = kept.probedAt, at.duration(to: .now) <= maxAge
    else { return nil }
    return AgentFileProbe(size: size, mime: kept.mime, supportsRanges: true, entityTag: tag, lastModified: kept.lastModified)
  }

  private static func rememberProbe(_ probe: AgentFileProbe, for key: AgentImagePreviews.Key) {
    facts.withLock { facts in
      var kept = facts.value(forKey: source(key)) ?? Facts()
      kept.byteCount = probe.size ?? kept.byteCount
      kept.supportsRanges = probe.supportsRanges
      kept.entityTag = probe.entityTag ?? kept.entityTag
      kept.mime = probe.mime ?? kept.mime
      kept.lastModified = probe.lastModified ?? kept.lastModified
      kept.probedAt = .now
      facts.set(kept, forKey: source(key))
      while facts.count > maxFacts { facts.removeOldest() }
    }
  }

  /// Shows `image` as the poster until the app quits: the frame a video was
  /// left on. It isn't written to disk, where the next run would start from
  /// the beginning under a frame from the middle.
  static func storePoster(
    _ image: UIImage, for reference: AgentFileReference, server: OpenCodeServer, directory: String?,
    entityTag: String?, bucket: Int = cardBucket
  ) {
    let key = key(reference, server: server, directory: directory)
    @Dependency(\.transcriptImageCache) var pixels
    pixels.insert(image, forKey: pixelKey(key, tag: entityTag ?? tag(key), bucket: bucket))
  }

  private static func key(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> AgentImagePreviews.Key {
    AgentImagePreviews.Key(server: server.persistenceID, path: reference.target(in: directory)?.absolutePath ?? reference.path)
  }

  private static func source(_ key: AgentImagePreviews.Key) -> String { "video-poster|\(key.server)|\(key.path)" }

  /// Names the version read, so a video written again never shows its old frame.
  private static func pixelKey(_ key: AgentImagePreviews.Key, tag: String?, bucket: Int) -> String {
    "\(source(key))|\(tag ?? "")|\(bucket)"
  }

  private static func tag(_ key: AgentImagePreviews.Key) -> String? {
    facts.withLock { $0.value(forKey: source(key))?.entityTag } ?? AgentImageSizeCache.live.entityTag(for: key)
  }

  private static func known(_ key: AgentImagePreviews.Key) -> VideoPosterResult? {
    let shape = AgentImageSizeCache.live.shape(for: key)
    let facts = facts.withLock { $0.value(forKey: source(key)) }
    guard shape != nil || facts != nil else { return nil }
    return VideoPosterResult(
      size: shape?.size, duration: shape?.duration ?? facts?.duration, isPlayable: shape?.isPlayable ?? facts?.isPlayable,
      byteCount: facts?.byteCount, supportsRanges: facts?.supportsRanges
    )
  }

  /// Whether what's known belongs to the version `tag` names. Without a tag
  /// on either side there's nothing to tell them apart by.
  private static func isCurrent(_ tag: String?, _ key: AgentImagePreviews.Key) -> Bool {
    guard let tag, let old = Self.tag(key) else { return true }
    return tag == old
  }

  /// Keeps what a read learned, over what was known of the same version.
  private static func remember(_ result: VideoPosterResult, tag: String?, for key: AgentImagePreviews.Key) {
    let isCurrent = isCurrent(tag, key)
    facts.withLock { facts in
      var kept = isCurrent ? facts.value(forKey: source(key)) ?? Facts() : Facts()
      kept.duration = result.duration ?? kept.duration
      kept.isPlayable = result.isPlayable ?? kept.isPlayable
      kept.byteCount = result.byteCount ?? kept.byteCount
      kept.supportsRanges = result.supportsRanges ?? kept.supportsRanges
      kept.entityTag = tag ?? kept.entityTag
      facts.set(kept, forKey: source(key))
      while facts.count > maxFacts { facts.removeOldest() }
    }
    guard let size = result.size, size.width > 0, size.height > 0 else { return }
    let sizes = AgentImageSizeCache.live
    let known = isCurrent ? sizes.shape(for: key) : nil
    sizes.store(shape: MediaShape(
      size: size, duration: result.duration ?? known?.duration,
      isPlayable: result.isPlayable ?? known?.isPlayable, entityTag: tag ?? known?.entityTag
    ), for: key)
    @Dependency(\.transcriptImageCache) var pixels
    pixels.insertHeaderSize(size, forKey: source(key))
  }

  // MARK: Reading

  /// Reads a video's poster, or a recording's length. Nil when the file can't
  /// be reached or the caller gave up; a video with no frame to show is a
  /// result without an image. Nothing outside the session's folder is read,
  /// and nothing in Low Data Mode, unless `allowOutside` says a tap asked for it.
  static func load(
    _ reference: AgentFileReference, server: OpenCodeServer, directory: String?, resolved: ResolvedMedia? = nil,
    bucket: Int = cardBucket, isVisible: Bool = true, allowOutside: Bool = false
  ) async -> VideoPosterResult? {
    let file = resolved?.reference ?? reference
    guard file.kind.isTimeBased else { return nil }
    await AgentImageSizeCache.live.waitUntilReady()
    let key = key(file, server: server, directory: directory)
    // A hash names one version for good.
    let version = file.movieBlob?.hash ?? resolved?.entityTag
    if let resolved {
      remember(VideoPosterResult(
        size: resolved.pixelSize, duration: resolved.duration, isPlayable: resolved.isPlayable,
        byteCount: resolved.byteCount, supportsRanges: resolved.supportsRanges
      ), tag: version, for: key)
    }
    let known = cached(file, server: server, directory: directory, bucket: bucket)
    if known?.image != nil || known?.isPlayable == false || file.kind == .audio && known?.duration != nil { return known }
    guard allowOutside || isReadable(file, directory: directory) else { return known }

    @Dependency(\.mediaThumbnailDiskCache) var disk
    let defers = !allowOutside && isDeferred
    // Known to be current, or all there is while nothing may be read.
    if file.kind == .video, version != nil || defers, let tag = version ?? tag(key),
       let image = await disk.load(key: diskKey(key, tag: tag, bucket: bucket)) {
      return keep(image, over: known, tag: tag, key: key, bucket: bucket)
    }
    guard !defers, !Task.isCancelled else { return known }
    let id = "\(source(key))|\(bucket)"
    if let failed = failures.withLock({ $0.peek(id) }), !allowOutside {
      guard failed.duration(to: .now) >= retryDelay else { return known }
      failures.withLock { _ = $0.remove(id) }
    }
    let viewer = ViewerFile(reference: file, directory: directory)
    return await queue.load(id, isVisible: isVisible) {
      await read(viewer, server: server, key: key, resolved: resolved, bucket: bucket, id: id, isVisible: isVisible, isAskedFor: allowOutside)
    }
  }

  /// Low Data Mode, or saving power on a metered link: posters wait for a tap.
  static var isDeferred: Bool { NetworkPathMonitor.shared.shouldDeferLargePrefetch }

  /// Too large to download for its poster, and it can't stream: its shape stays
  /// unknown until someone plays it.
  static func isOutOfReach(byteCount: Int64?, supportsRanges: Bool?) -> Bool {
    supportsRanges == false && (byteCount ?? 0) > downloadLimit
  }

  /// `reference` came on screen while its read was waiting: it goes next.
  static func bringForward(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?, bucket: Int = cardBucket) {
    let id = "\(source(key(reference, server: server, directory: directory)))|\(bucket)"
    Task { await queue.bringForward(id) }
  }

  /// Whether `file` resolves to a readable media location (including
  /// outside-project paths, which callers gate on folder listing and anchor to
  /// a shared server root). Low Data Mode still defers via `isDeferred`.
  static func isReadable(_ file: AgentFileReference, directory: String?) -> Bool {
    file.movieBlob != nil || file.target(in: directory) != nil || file.isTildePath
  }

  private static func diskKey(_ key: AgentImagePreviews.Key, tag: String, bucket: Int) -> String {
    MediaThumbnailDiskCache.cacheKey(source: source(key), entityTag: tag, bucket: bucket)
  }

  private static func keep(
    _ image: UIImage, over known: VideoPosterResult?, tag: String?, key: AgentImagePreviews.Key, bucket: Int
  ) -> VideoPosterResult {
    var result = known ?? VideoPosterResult()
    result.image = image
    result.size = result.size ?? image.size
    remember(result, tag: tag, for: key)
    @Dependency(\.transcriptImageCache) var pixels
    pixels.insert(image, forKey: pixelKey(key, tag: Self.tag(key), bucket: bucket))
    return result
  }

  @concurrent
  private static func read(
    _ viewer: ViewerFile, server: OpenCodeServer, key: AgentImagePreviews.Key, resolved: ResolvedMedia?, bucket: Int, id: String,
    isVisible: Bool, isAskedFor: Bool
  ) async -> VideoPosterResult? {
    @Dependency(\.openCodeClient) var client
    @Dependency(\.mediaThumbnailDiskCache) var disk
    var file: ViewerFile
    var request: URLRequest
    let probe: AgentFileProbe
    var usedPrimaryURL = true
    do {
      (file, request) = try await viewer.resolveRequest(server: server, client: client)
      let initialURL = request.url
      if let resolved, let ranges = resolved.supportsRanges {
        probe = AgentFileProbe(
          size: resolved.byteCount, mime: resolved.mime, supportsRanges: ranges,
          entityTag: resolved.entityTag, lastModified: resolved.lastModified
        )
      } else {
        let probed = try await file.probeWithFallback(request: request, server: server, client: client)
        file = probed.file
        request = probed.request
        probe = probed.probe
        usedPrimaryURL = request.url == initialURL
      }
    } catch AgentFileError.notFound {
      return VideoPosterResult(isMissing: true)
    } catch {
      // Logged where it failed. Whether the file is there isn't decided here.
      return nil
    }
    let tag = file.reference.movieBlob?.hash ?? probe.entityTag
    let isVideo = file.reference.kind == .video
    let size = [file.reference.movieBlob?.byteCount, probe.size].compactMap { $0 }.max()
    if size == 0 { return VideoPosterResult(byteCount: 0, supportsRanges: probe.supportsRanges, isMissing: true) }
    // A video written again since is read afresh.
    var result = isCurrent(tag, key) ? known(key) ?? VideoPosterResult() : VideoPosterResult()
    result.byteCount = size
    result.supportsRanges = probe.supportsRanges
    remember(result, tag: tag, for: key)
    if usedPrimaryURL { rememberProbe(probe, for: key) }
    if isVideo, let tag, let image = await disk.load(key: diskKey(key, tag: tag, bucket: bucket)) {
      return keep(image, over: result, tag: tag, key: key, bucket: bucket)
    }
    guard !Task.isCancelled else { return nil }

    let extraction: PosterExtraction
    if let complete = file.completeStreamURL(server: server, probe: probe) {
      extraction = PosterExtraction(asset: AVURLAsset(url: complete), loader: nil)
    } else if probe.supportsRanges {
      let loader = file.streamingLoader(request: request, server: server, probe: probe, mode: .poster, trustsMetadata: true)
      guard let asset = loader.makeAsset() else {
        loader.invalidate()
        return result
      }
      extraction = PosterExtraction(asset: asset, loader: loader)
    } else if let copy = downloadedCopy(of: file, server: server, size: size) {
      extraction = PosterExtraction(asset: AVURLAsset(url: copy), loader: nil)
    } else {
      guard let size, size <= downloadLimit else { return result }
      do {
        let url = try await file.download(server: server, maxBytes: downloadLimit) { _, _ in }
        extraction = PosterExtraction(asset: AVURLAsset(url: url), loader: nil)
      } catch {
        return Task.isCancelled ? nil : result
      }
    }
    let read = await extraction.run(
      wantsFrame: isVideo, known: result, bucket: bucket, timeout: extractionTimeout
    )
    guard !Task.isCancelled else { return nil }
    guard let image = read.image else {
      remember(read, tag: tag, for: key)
      if isVideo {
        AppLog.app.notice("Video poster: no frame (streaming=\(probe.supportsRanges))")
        failures.withLock { failures in
          failures.set(.now, forKey: id)
          while failures.count > maxFailures { failures.removeOldest() }
        }
      }
      return read
    }
    let kept = keep(image, over: read, tag: tag, key: key, bucket: bucket)
    // Without a tag nothing could tell it from the next version's.
    if let tag { await disk.store(image, key: diskKey(key, tag: tag, bucket: bucket)) }
    // For an actively visible video card on an unmetered link, finish warming
    // the first 2 MiB in VideoStreamCache after a brief dwell so Play is snappy.
    if isVideo, isVisible, bucket == cardBucket, probe.supportsRanges,
       let cacheSource = file.streamCacheSource(server: server) {
      @Dependency(\.videoStreamCache) var streamCache
      if streamCache.isEnabled {
        let warmRequest = request, warmName = file.reference.name
        Task.detached(priority: .utility) {
          await StreamingFileLoader.warmHead(
            request: warmRequest, server: server, source: cacheSource, probe: probe, fileName: warmName, cache: streamCache
          )
        }
      }
    }
    return kept
  }

  /// A copy worth reading without asking the server again: one a hash names,
  /// or one too large to download for a poster that has been played since.
  private static func downloadedCopy(of file: ViewerFile, server: OpenCodeServer, size: Int64?) -> URL? {
    guard let copy = file.downloadedCopy(server: server) else { return nil }
    if file.reference.movieBlob != nil { return copy }
    guard let size, size > downloadLimit else { return nil }
    let bytes = (try? copy.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    return bytes.map(Int64.init) == size ? copy : nil
  }
}

// MARK: - One read

/// One asset's frame, shape and length, given up as soon as it's stopped:
/// AVFoundation's own waits end when its reads fail.
private nonisolated final class PosterExtraction: @unchecked Sendable {
  private let asset: AVURLAsset
  private let loader: StreamingFileLoader?
  private let generator: AVAssetImageGenerator
  private let result = Mutex(VideoPosterResult())

  init(asset: AVURLAsset, loader: StreamingFileLoader?) {
    self.asset = asset
    self.loader = loader
    generator = AVAssetImageGenerator(asset: asset)
  }

  deinit { loader?.invalidate() }

  /// Whatever was read by `timeout`, or before the task was cancelled.
  func run(wantsFrame: Bool, known: VideoPosterResult, bucket: Int, timeout: Duration) async -> VideoPosterResult {
    result.withLock { $0 = known }
    let finish = FirstFinish()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard finish.wait(continuation) else { return }
        finish.hold(Task { [self] in
          await read(wantsFrame: wantsFrame, bucket: bucket)
          finish.signal()
        })
        finish.hold(Task { [self] in
          do { try await ContinuousClock().sleep(for: timeout) } catch { return }
          stop()
          finish.signal()
        })
      }
    } onCancel: {
      stop()
      finish.signal()
    }
    loader?.invalidate()
    return result.withLock { $0 }
  }

  private func stop() {
    generator.cancelAllCGImageGeneration()
    asset.cancelLoading()
    loader?.invalidate()
  }

  private func read(wantsFrame: Bool, bucket: Int) async {
    let known = result.withLock { $0 }
    var seconds = known.duration
    if seconds == nil, let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 {
      seconds = duration.seconds
      result.withLock { $0.duration = duration.seconds }
    }
    guard wantsFrame, !Task.isCancelled else { return }
    if known.size == nil, let size = await uprightSize() { result.withLock { $0.size = size } }
    if known.isPlayable == nil, let isPlayable = try? await asset.load(.isPlayable) {
      result.withLock { $0.isPlayable = isPlayable }
    }
    guard !Task.isCancelled else { return }
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: bucket, height: bucket)
    // The nearest keyframe is one read; an exact frame decodes its way there.
    generator.requestedTimeToleranceBefore = .positiveInfinity
    generator.requestedTimeToleranceAfter = .positiveInfinity
    let time = CMTime(seconds: min(1, (seconds ?? 0) / 10), preferredTimescale: 600)
    guard let frame = await frame(at: time) else { return }
    result.withLock {
      $0.image = frame
      $0.size = $0.size ?? frame.size
    }
  }

  /// Many recordings open on black or a launch screen, so not the first frame
  /// unless that's all there is.
  private func frame(at time: CMTime) async -> UIImage? {
    if let image = try? await generator.image(at: time).image { return UIImage(cgImage: image) }
    guard time > .zero, !Task.isCancelled, let image = try? await generator.image(at: .zero).image else { return nil }
    return UIImage(cgImage: image)
  }

  private func uprightSize() async -> CGSize? {
    guard let track = try? await asset.loadTracks(withMediaType: .video).first,
          let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
    else { return nil }
    let upright = CGRect(origin: .zero, size: size).applying(transform).size
    let shown = CGSize(width: abs(upright.width), height: abs(upright.height))
    guard shown.width.isFinite, shown.height.isFinite, shown.width > 0, shown.height > 0 else { return nil }
    return shown
  }
}

/// Resumes its waiter at the first `signal`, and cancels what it holds. What's
/// late, even forever, holds nobody up.
private nonisolated final class FirstFinish: Sendable {
  private struct State: Sendable {
    var isDone = false
    var waiter: CheckedContinuation<Void, Never>?
    var tasks: [Task<Void, Never>] = []
  }
  private let state = Mutex(State())

  /// False when it's already over, and the waiter has been resumed.
  func wait(_ waiter: CheckedContinuation<Void, Never>) -> Bool {
    let isWaiting = state.withLock { state -> Bool in
      guard !state.isDone else { return false }
      state.waiter = waiter
      return true
    }
    if !isWaiting { waiter.resume() }
    return isWaiting
  }

  func hold(_ task: Task<Void, Never>) {
    let isLate = state.withLock { state -> Bool in
      if !state.isDone { state.tasks.append(task) }
      return state.isDone
    }
    if isLate { task.cancel() }
  }

  func signal() {
    let (waiter, tasks) = state.withLock { state -> (CheckedContinuation<Void, Never>?, [Task<Void, Never>]) in
      defer {
        state.isDone = true
        state.waiter = nil
        state.tasks = []
      }
      return (state.waiter, state.tasks)
    }
    for task in tasks { task.cancel() }
    waiter?.resume()
  }
}

// MARK: - The queue

/// One read per poster, whoever asks for it, `concurrentReads` at a time. A
/// read nobody waits for any more is dropped, or stopped if it has begun.
private actor PosterQueue {
  typealias Work = @Sendable () async -> VideoPosterResult?

  private struct Waiter {
    var isVisible: Bool
    var continuation: CheckedContinuation<VideoPosterResult?, Never>
  }

  private struct Read {
    let id = UUID()
    /// When it was last asked for: the latest goes first.
    var order: Int
    var waiters: [UUID: Waiter]
    let work: Work
    var task: Task<Void, Never>?
    var isVisible: Bool { waiters.values.contains(where: \.isVisible) }
  }

  private var reads: [String: Read] = [:]
  private var active = 0
  private var nextOrder = 0

  func load(_ key: String, isVisible: Bool, work: @escaping Work) async -> VideoPosterResult? {
    let waiter = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else { return continuation.resume(returning: nil) }
        nextOrder += 1
        var read = reads[key] ?? Read(order: nextOrder, waiters: [:], work: work)
        read.order = nextOrder
        read.waiters[waiter] = Waiter(isVisible: isVisible, continuation: continuation)
        reads[key] = read
        pump()
      }
    } onCancel: {
      Task { await self.leave(key, waiter: waiter) }
    }
  }

  func bringForward(_ key: String) {
    guard reads[key]?.task == nil, let waiters = reads[key]?.waiters.keys else { return }
    nextOrder += 1
    reads[key]?.order = nextOrder
    for waiter in Array(waiters) { reads[key]?.waiters[waiter]?.isVisible = true }
  }

  private func leave(_ key: String, waiter: UUID) {
    guard let left = reads[key]?.waiters.removeValue(forKey: waiter) else { return }
    left.continuation.resume(returning: nil)
    guard let read = reads[key], read.waiters.isEmpty else { return }
    // Its place is given up when its task ends, so no more than the limit run.
    read.task?.cancel()
    reads[key] = nil
  }

  private var limit: Int {
    guard let path = NetworkPathMonitor.shared.current else { return VideoPosterLoader.concurrentReads }
    return path.isConstrained || path.isExpensive ? 1 : VideoPosterLoader.concurrentReads
  }

  private func pump() {
    while active < limit, let key = next() {
      guard var read = reads[key] else { return }
      active += 1
      let id = read.id, work = read.work
      read.task = Task {
        let result = await work()
        finished(key, id: id, result)
      }
      reads[key] = read
    }
  }

  private func next() -> String? {
    reads.filter { $0.value.task == nil }
      .max { ($0.value.isVisible ? 1 : 0, $0.value.order) < ($1.value.isVisible ? 1 : 0, $1.value.order) }?
      .key
  }

  private func finished(_ key: String, id: UUID, _ result: VideoPosterResult?) {
    active -= 1
    if let read = reads[key], read.id == id {
      reads[key] = nil
      for waiter in read.waiters.values { waiter.continuation.resume(returning: result) }
    }
    pump()
  }
}
