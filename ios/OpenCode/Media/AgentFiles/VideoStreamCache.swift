import CryptoKit
import Darwin
import Dependencies
import Foundation
import Synchronization

/// Persistent, APFS sparse-file byte-range cache for streamed videos and audio
/// in `Library/Caches/VideoStreams`, keyed by server, path, and normalized ETag.
///
/// Every streamed byte (including `ftyp`/`moov` and the first keyframe fetched
/// for a video's poster) is persisted with `pwrite` before its `[start, end)`
/// interval is recorded, so scrubbing backward, replaying, opening full screen,
/// and saving/sharing never re-download bytes already on disk. Once
/// `0..<totalLength` is present, `completeFileURL` returns the contiguous file
/// directly for zero-IPC `AVPlayer(url:)` playback and instant export.
///
/// Uses a fixed LRU byte budget (tracked from recorded interval bytes, never
/// volume-capacity APIs, matching `PrivacyInfo.xcprivacy`); iOS may also purge
/// `Caches` under storage pressure.
nonisolated final class VideoStreamCache: Sendable {
  /// Default cap across all cached streams (holds several ~300 MB 4K renders).
  static let maxBytes: Int64 = 1_536 * 1_024 * 1_024
  /// Sidecar metadata flushes at most once per this many newly written bytes
  /// (and always on `flush` / completion / handle close).
  static let flushThresholdBytes: Int64 = 4 * 1_024 * 1_024
  private static let metaExtension = "meta"

  fileprivate static let shared = VideoStreamCache(
    directory: LabTranscriptDiskCache.isDisabled ? nil
      : URL.cachesDirectory.appending(component: "VideoStreams", directoryHint: .isDirectory)
  )

  /// A cache that keeps nothing (used when disabled or in isolated unit tests).
  static var disabled: VideoStreamCache { VideoStreamCache(directory: nil) }

  /// Half-open byte interval `[start, end)`.
  struct Span: Codable, Equatable, Sendable {
    var start: Int64
    var end: Int64
    var count: Int64 { max(0, end - start) }
  }

  /// Metadata persisted beside each sparse data file.
  struct Manifest: Codable, Equatable, Sendable {
    var totalLength: Int64
    var entityTag: String
    var mime: String?
    var fileExtension: String
    var spans: [Span]
    var lastUsed: TimeInterval

    var cachedBytes: Int64 { spans.reduce(0) { $0 + $1.count } }
    var isComplete: Bool {
      totalLength > 0 && spans.count == 1 && spans[0].start == 0 && spans[0].end == totalLength
    }
  }

  /// Sorted, disjoint, non-adjacent half-open interval operations.
  enum Spans {
    static func insert(_ new: Span, into spans: inout [Span]) -> Int64 {
      guard new.end > new.start else { return 0 }
      var start = new.start
      var end = new.end
      var removed: Int64 = 0
      var out: [Span] = []
      out.reserveCapacity(spans.count + 1)
      var inserted = false
      for span in spans {
        if span.end < start {
          out.append(span)
        } else if span.start > end {
          if !inserted {
            out.append(Span(start: start, end: end))
            inserted = true
          }
          out.append(span)
        } else {
          removed += span.count
          start = min(start, span.start)
          end = max(end, span.end)
        }
      }
      if !inserted { out.append(Span(start: start, end: end)) }
      spans = out
      return (end - start) - removed
    }

    /// How many contiguous cached bytes start at `offset`.
    static func availableLength(from offset: Int64, in spans: [Span]) -> Int64 {
      var lo = 0, hi = spans.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if spans[mid].end <= offset { lo = mid + 1 } else { hi = mid }
      }
      guard lo < spans.count, spans[lo].start <= offset else { return 0 }
      return spans[lo].end - offset
    }

    /// The uncached sub-ranges inside `[start, end)`.
    static func missing(in range: Range<Int64>, from spans: [Span]) -> [Range<Int64>] {
      guard range.lowerBound < range.upperBound else { return [] }
      var cursor = range.lowerBound
      var gaps: [Range<Int64>] = []
      for span in spans {
        if span.end <= cursor { continue }
        if span.start >= range.upperBound { break }
        if span.start > cursor { gaps.append(cursor..<span.start) }
        cursor = max(cursor, span.end)
        if cursor >= range.upperBound { break }
      }
      if cursor < range.upperBound { gaps.append(cursor..<range.upperBound) }
      return gaps
    }
  }

  /// An open, thread-safe entry pinned against LRU eviction until closed/freed.
  final class Entry: @unchecked Sendable {
    let key: String
    let dataURL: URL
    let metaURL: URL
    let totalLength: Int64
    let entityTag: String

    private weak var owner: VideoStreamCache?
    private let lock: Mutex<EntryState>

    private struct EntryState {
      var fd: Int32 = -1
      var activeIO = 0
      var manifest: Manifest
      var dirtyBytes: Int64 = 0
      var isDirty = false
      var isClosed = false
    }

    private func endIO() {
      let fdToClose: Int32 = lock.withLock { state in
        state.activeIO -= 1
        if state.isClosed, state.activeIO == 0, state.fd >= 0 {
          let fd = state.fd
          state.fd = -1
          return fd
        }
        return -1
      }
      if fdToClose >= 0 { Darwin.close(fdToClose) }
    }

    fileprivate init(
      key: String, dataURL: URL, metaURL: URL, fd: Int32, manifest: Manifest, owner: VideoStreamCache
    ) {
      self.key = key
      self.dataURL = dataURL
      self.metaURL = metaURL
      self.totalLength = manifest.totalLength
      self.entityTag = manifest.entityTag
      self.owner = owner
      self.lock = Mutex(EntryState(fd: fd, manifest: manifest))
    }

    deinit { close() }

    var isComplete: Bool { lock.withLock { $0.manifest.isComplete } }
    var cachedBytes: Int64 { lock.withLock { $0.manifest.cachedBytes } }
    var spans: [Span] { lock.withLock { $0.manifest.spans } }

    func availableLength(from offset: Int64) -> Int64 {
      lock.withLock { Spans.availableLength(from: offset, in: $0.manifest.spans) }
    }

    func missing(in range: Range<Int64>) -> [Range<Int64>] {
      let clamped = max(0, range.lowerBound)..<min(totalLength, range.upperBound)
      return lock.withLock { Spans.missing(in: clamped, from: $0.manifest.spans) }
    }

    /// Reads up to `maxLength` contiguous cached bytes starting at `offset`.
    /// Returns nil when `offset` isn't cached yet or reading fails.
    func read(at offset: Int64, maxLength: Int) -> Data? {
      guard offset >= 0, maxLength > 0 else { return nil }
      let (fd, length): (Int32, Int) = lock.withLock { state in
        guard !state.isClosed, state.fd >= 0 else { return (-1, 0) }
        let avail = Spans.availableLength(from: offset, in: state.manifest.spans)
        let len = Int(min(avail, Int64(maxLength)))
        guard len > 0 else { return (-1, 0) }
        state.activeIO += 1
        return (state.fd, len)
      }
      guard fd >= 0, length > 0 else { return nil }
      defer { endIO() }
      var buffer = Data(count: length)
      var total = 0
      let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        while total < length {
          let n = Darwin.pread(fd, base.advanced(by: total), length - total, off_t(offset + Int64(total)))
          if n < 0 {
            if errno == EINTR { continue }
            return false
          }
          if n == 0 { return false }
          total += n
        }
        return true
      }
      guard ok else { return nil }
      return buffer
    }

    /// Writes `data` at `offset` via `pwrite` and records the interval only
    /// after every byte lands on disk. Returns whether the entry just became
    /// (or is now) complete.
    @discardableResult
    func write(_ data: Data, at offset: Int64) -> Bool {
      guard !data.isEmpty, offset >= 0, offset < totalLength else { return isComplete }
      let count = Int(min(Int64(data.count), totalLength - offset))
      let fd = lock.withLock { state -> Int32 in
        guard !state.isClosed, state.fd >= 0 else { return -1 }
        state.activeIO += 1
        return state.fd
      }
      guard fd >= 0 else { return false }
      defer { endIO() }
      var written = 0
      let ok = data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        while written < count {
          let n = Darwin.pwrite(fd, base.advanced(by: written), count - written, off_t(offset + Int64(written)))
          if n < 0 {
            if errno == EINTR { continue }
            return false
          }
          if n == 0 { return false }
          written += n
        }
        return true
      }
      guard ok else {
        let code = errno
        AppLog.network.notice("Video stream cache: pwrite failed (errno=\(code))")
        if code == ENOSPC { owner?.trim(to: 0) }
        return false
      }
      let (added, shouldFlush, snapshot, totalCached, complete): (Int64, Bool, Manifest?, Int64, Bool) = lock.withLock { state in
        guard !state.isClosed else { return (0, false, nil, 0, false) }
        let added = Spans.insert(Span(start: offset, end: offset + Int64(count)), into: &state.manifest.spans)
        state.manifest.lastUsed = Date.timeIntervalSinceReferenceDate
        state.dirtyBytes += added
        if added > 0 { state.isDirty = true }
        let complete = state.manifest.isComplete
        let flush = state.isDirty && (complete || state.dirtyBytes >= VideoStreamCache.flushThresholdBytes)
        if flush {
          state.dirtyBytes = 0
          state.isDirty = false
        }
        return (added, flush, flush ? state.manifest : nil, state.manifest.cachedBytes, complete)
      }
      if shouldFlush, let snapshot {
        VideoStreamCache.writeManifest(snapshot, to: metaURL)
      }
      if added > 0 {
        owner?.noteBytes(totalCached, for: key, trim: shouldFlush)
      }
      return complete
    }

    /// Persists any pending interval updates to the sidecar.
    func flush() {
      let snapshot: Manifest? = lock.withLock { state in
        guard state.isDirty else { return nil }
        state.isDirty = false
        state.dirtyBytes = 0
        return state.manifest
      }
      if let snapshot {
        VideoStreamCache.writeManifest(snapshot, to: metaURL)
        owner?.noteBytes(snapshot.cachedBytes, for: key, trim: true)
      }
    }

    /// Flushes metadata, closes the descriptor, and releases the eviction pin.
    func close() {
      let (fd, snapshot, didClose): (Int32, Manifest?, Bool) = lock.withLock { state in
        guard !state.isClosed else { return (-1, nil, false) }
        state.isClosed = true
        let fd: Int32
        if state.activeIO == 0 {
          fd = state.fd
          state.fd = -1
        } else {
          fd = -1
        }
        let snap = state.isDirty ? state.manifest : nil
        state.isDirty = false
        state.dirtyBytes = 0
        return (fd, snap, true)
      }
      if let snapshot { VideoStreamCache.writeManifest(snapshot, to: metaURL) }
      if fd >= 0 { Darwin.close(fd) }
      if didClose { owner?.release(key: key, bytes: snapshot?.cachedBytes) }
    }
  }

  private struct LedgerItem: Sendable {
    var bytes: Int64
    var fileExtension: String
    var used: TimeInterval
  }

  private struct State {
    var loaded = false
    var items = RecencyMap<String, LedgerItem>()
    var totalBytes: Int64 = 0
    var active: [String: Entry] = [:]
    var pins: [String: Int] = [:]
  }

  private let directory: URL?
  private let limit: Int64
  private let state = Mutex(State())
  private let openLock = Mutex(())

  init(directory: URL?, maxBytes: Int64 = maxBytes) {
    self.directory = directory
    self.limit = max(0, maxBytes)
  }

  var isEnabled: Bool { directory != nil && limit > 0 }

  /// Canonical opaque ETag (strips a leading `W/` so weak and strong match).
  static func normalizedTag(_ tag: String?) -> String? {
    guard let raw = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let stripped = raw.lowercased().hasPrefix("w/") ? String(raw.dropFirst(2)) : raw
    return stripped.isEmpty ? nil : stripped
  }

  /// Stable cache key for one version of a file on one server.
  static func cacheKey(serverID: String, source: String, entityTag: String) -> String {
    let digest = SHA256.hash(data: Data("\(serverID)\u{0}\(source)\u{0}\(entityTag)".utf8))
    return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// Bytes currently tracked across cached entries.
  var retainedBytes: Int64 {
    guard let directory else { return 0 }
    return state.withLock { state in
      loadLedgerIfNeeded(&state, in: directory)
      return state.totalBytes
    }
  }

  /// Returns a complete, contiguous local file URL when every byte of this
  /// version is already cached on disk.
  func completeFileURL(key: String, expectedLength: Int64? = nil) -> URL? {
    guard let directory, limit > 0 else { return nil }
    let metaURL = directory.appending(component: "\(key).\(Self.metaExtension)")
    let activeEntry = state.withLock { $0.active[key] }
    if let activeEntry {
      guard activeEntry.isComplete, expectedLength == nil || activeEntry.totalLength == expectedLength else { return nil }
      return FileManager.default.fileExists(atPath: activeEntry.dataURL.path) ? activeEntry.dataURL : nil
    }
    guard let data = try? Data(contentsOf: metaURL),
          let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
          manifest.isComplete,
          expectedLength == nil || manifest.totalLength == expectedLength
    else { return nil }
    let dataURL = directory.appending(component: "\(key).\(manifest.fileExtension)")
    let size = (try? dataURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    guard size.map(Int64.init) == manifest.totalLength else {
      remove(key: key, fileExtension: manifest.fileExtension, in: directory)
      return nil
    }
    touch(key: key, bytes: manifest.cachedBytes, fileExtension: manifest.fileExtension, in: directory)
    return dataURL
  }

  /// Opens (or shares) a pinned `Entry` for `key`. Call `close()` or let the
  /// returned `Lease` drop when done. Returns nil when disabled or when the
  /// single file exceeds `limit`.
  func open(
    key: String, totalLength: Int64, entityTag: String, mime: String?, fileName: String
  ) -> Lease? {
    guard let directory, limit > 0, totalLength > 0, totalLength <= limit else { return nil }
    // Serialize open/create/unlink so two callers opening the same new key
    // never unlink each other's sparse file before the first manifest flush.
    return openLock.withLock { _ in
      openSerialized(key: key, totalLength: totalLength, entityTag: entityTag, mime: mime, fileName: fileName, in: directory)
    }
  }

  private func openSerialized(
    key: String, totalLength: Int64, entityTag: String, mime: String?, fileName: String, in directory: URL
  ) -> Lease? {
    let ext = Self.sanitizedExtension(fileName)
    let fm = FileManager.default
    if !fm.fileExists(atPath: directory.path) {
      do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var mutable = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
      } catch {
        AppLog.network.notice("Video stream cache: couldn’t create folder (\((error as NSError).code))")
        return nil
      }
    }
    let metaURL = directory.appending(component: "\(key).\(Self.metaExtension)")
    let dataURL = directory.appending(component: "\(key).\(ext)")

    // Reuse an already-open entry so poster, player, and export share one fd & span map.
    if let existing = state.withLock({ state -> Entry? in
      loadLedgerIfNeeded(&state, in: directory)
      guard let entry = state.active[key], entry.totalLength == totalLength, entry.entityTag == entityTag else { return nil }
      state.pins[key, default: 0] += 1
      return entry
    }) {
      return Lease(entry: existing, cache: self)
    }

    var manifest = Manifest(
      totalLength: totalLength, entityTag: entityTag, mime: mime, fileExtension: ext,
      spans: [], lastUsed: Date.timeIntervalSinceReferenceDate
    )
    if let raw = try? Data(contentsOf: metaURL),
       let saved = try? JSONDecoder().decode(Manifest.self, from: raw),
       saved.totalLength == totalLength, saved.entityTag == entityTag, saved.fileExtension == ext,
       fm.fileExists(atPath: dataURL.path) {
      let actual = (try? dataURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
      if (saved.spans.last?.end ?? 0) <= actual {
        manifest = saved
        manifest.lastUsed = Date.timeIntervalSinceReferenceDate
      } else {
        Self.removeFile(dataURL)
      }
    } else if fm.fileExists(atPath: dataURL.path) {
      Self.removeFile(dataURL)
    }

    let fd = dataURL.path.withCString { Darwin.open($0, O_RDWR | O_CREAT, 0o600) }
    guard fd >= 0 else {
      AppLog.network.notice("Video stream cache: couldn’t open entry (errno=\(errno))")
      return nil
    }
    let entry = Entry(key: key, dataURL: dataURL, metaURL: metaURL, fd: fd, manifest: manifest, owner: self)
    state.withLock { state in
      state.active[key] = entry
      state.pins[key, default: 0] += 1
      let old = state.items.remove(key)?.bytes ?? 0
      let cached = manifest.cachedBytes
      state.items.set(LedgerItem(bytes: cached, fileExtension: ext, used: manifest.lastUsed), forKey: key)
      state.totalBytes += cached - old
    }
    return Lease(entry: entry, cache: self)
  }

  /// RAII pin on an open `Entry`; multiple callers (e.g. player + Save to
  /// Photos) can hold leases on the same `Entry` safely.
  final class Lease: Sendable {
    let entry: Entry
    private let cache: VideoStreamCache
    private let released = Mutex(false)

    fileprivate init(entry: Entry, cache: VideoStreamCache) {
      self.entry = entry
      self.cache = cache
    }

    deinit { release() }

    func release() {
      let shouldRelease = released.withLock { flag -> Bool in
        guard !flag else { return false }
        flag = true
        return true
      }
      if shouldRelease { cache.unpin(key: entry.key, entry: entry) }
    }
  }

  /// Evicts least-recently-used unpinned entries until tracked bytes <= `target`.
  @discardableResult
  func trim(to target: Int64? = nil) -> Int64 {
    guard let directory else { return 0 }
    return openLock.withLock { _ in trimSerialized(to: target ?? limit, in: directory) }
  }

  private func trimSerialized(to cap: Int64, in directory: URL) -> Int64 {
    let victims: [(String, String)] = state.withLock { state in
      loadLedgerIfNeeded(&state, in: directory)
      guard state.totalBytes > cap else { return [] }
      var removed: [(String, String)] = []
      for key in state.items.keysOldestFirst where state.totalBytes > cap {
        guard (state.pins[key] ?? 0) == 0, let item = state.items.remove(key) else { continue }
        state.totalBytes = max(0, state.totalBytes - item.bytes)
        removed.append((key, item.fileExtension))
      }
      return removed
    }
    for (key, ext) in victims {
      Self.removeFile(directory.appending(component: "\(key).\(ext)"))
      Self.removeFile(directory.appending(component: "\(key).\(Self.metaExtension)"))
    }
    return state.withLock { $0.totalBytes }
  }

  private func unpin(key: String, entry: Entry) {
    // Hold `openLock` across detach + close/flush so a concurrent `open` never
    // reads a stale manifest before the last writer flushes its spans.
    let shouldFlushOnly: Bool = openLock.withLock { _ in
      let shouldClose: Bool = state.withLock { state in
        let next = (state.pins[key] ?? 1) - 1
        if next <= 0 {
          state.pins[key] = nil
          if state.active[key] === entry { state.active[key] = nil }
          return true
        }
        state.pins[key] = next
        return false
      }
      if shouldClose {
        entry.close()
        if let directory { _ = trimSerialized(to: limit, in: directory) }
        return false
      }
      return true
    }
    if shouldFlushOnly { entry.flush() }
  }

  fileprivate func release(key: String, bytes: Int64?) {
    guard let bytes else { return }
    noteBytes(bytes, for: key, trim: false)
  }

  fileprivate func noteBytes(_ bytes: Int64, for key: String, trim shouldTrim: Bool) {
    let overLimit = state.withLock { state -> Bool in
      let old = state.items.remove(key)
      let ext = old?.fileExtension ?? "mp4"
      state.items.set(LedgerItem(bytes: bytes, fileExtension: ext, used: Date.timeIntervalSinceReferenceDate), forKey: key)
      state.totalBytes = max(0, state.totalBytes + bytes - (old?.bytes ?? 0))
      return state.totalBytes > limit
    }
    if shouldTrim, overLimit { trim(to: limit / 4 * 3) }
  }

  private func touch(key: String, bytes: Int64, fileExtension: String, in directory: URL) {
    state.withLock { state in
      loadLedgerIfNeeded(&state, in: directory)
      let old = state.items.remove(key)?.bytes ?? 0
      state.items.set(LedgerItem(bytes: bytes, fileExtension: fileExtension, used: Date.timeIntervalSinceReferenceDate), forKey: key)
      state.totalBytes = max(0, state.totalBytes + bytes - old)
    }
  }

  private func remove(key: String, fileExtension: String, in directory: URL) {
    state.withLock { state in
      if let old = state.items.remove(key) { state.totalBytes = max(0, state.totalBytes - old.bytes) }
    }
    Self.removeFile(directory.appending(component: "\(key).\(fileExtension)"))
    Self.removeFile(directory.appending(component: "\(key).\(Self.metaExtension)"))
  }

  private func loadLedgerIfNeeded(_ state: inout State, in directory: URL) {
    guard !state.loaded else { return }
    state.loaded = true
    let fm = FileManager.default
    guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
    var found: [(String, LedgerItem)] = []
    var knownData = Set<String>()
    for url in urls where url.pathExtension == Self.metaExtension {
      let key = url.deletingPathExtension().lastPathComponent
      guard let raw = try? Data(contentsOf: url),
            let manifest = try? JSONDecoder().decode(Manifest.self, from: raw)
      else {
        Self.removeFile(url)
        continue
      }
      let dataName = "\(key).\(manifest.fileExtension)"
      guard fm.fileExists(atPath: directory.appending(component: dataName).path) else {
        Self.removeFile(url)
        continue
      }
      knownData.insert(dataName)
      found.append((key, LedgerItem(bytes: manifest.cachedBytes, fileExtension: manifest.fileExtension, used: manifest.lastUsed)))
    }
    // Remove orphaned sparse files left behind by a crash before the first flush.
    for url in urls where url.pathExtension != Self.metaExtension && !knownData.contains(url.lastPathComponent) {
      Self.removeFile(url)
    }
    found.sort { $0.1.used < $1.1.used }
    for (key, item) in found {
      state.items.set(item, forKey: key)
      state.totalBytes += item.bytes
    }
  }

  private static func writeManifest(_ manifest: Manifest, to url: URL) {
    do {
      let data = try JSONEncoder().encode(manifest)
      try data.write(to: url, options: .atomic)
    } catch {
      AppLog.network.notice("Video stream cache: couldn’t write manifest (\((error as NSError).code))")
    }
  }

  private static func removeFile(_ url: URL) {
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
      return
    } catch {
      AppLog.network.notice("Video stream cache: couldn’t remove file (\((error as NSError).code))")
    }
  }

  private static func sanitizedExtension(_ fileName: String) -> String {
    let raw = AttachmentFileType.fileExtension(fileName).lowercased()
    let clean = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    return clean.isEmpty || clean == metaExtension ? "bin" : String(clean.prefix(8))
  }
}

nonisolated extension VideoStreamCache: DependencyKey {
  static var liveValue: VideoStreamCache { .shared }
  static var testValue: VideoStreamCache { .disabled }
}

nonisolated extension DependencyValues {
  var videoStreamCache: VideoStreamCache {
    get { self[VideoStreamCache.self] }
    set { self[VideoStreamCache.self] = newValue }
  }
}

/// Fetches one strict `206 Partial Content` slice, cancelling immediately at
/// response headers if a server answers `200` (ignoring `If-Range`) so a
/// multi-hundred-megabyte file is never buffered into RAM.
nonisolated final class BoundedRangeFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let maxBytes: Int
  private let expectedTag: String
  private let gate = CancellableTaskGate<(Data, HTTPURLResponse)?>()
  private let state = Mutex<(http: HTTPURLResponse?, data: Data)>((nil, Data()))

  private init(maxBytes: Int, expectedTag: String) {
    self.maxBytes = maxBytes
    self.expectedTag = expectedTag
  }

  static func load(_ request: URLRequest, maxBytes: Int, expectedTag: String) async throws -> (Data, HTTPURLResponse)? {
    let fetcher = BoundedRangeFetch(maxBytes: maxBytes, expectedTag: expectedTag)
    return try await fetcher.gate.run(StreamingFileLoader.session.dataTask(with: request), delegate: fetcher)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse, http.statusCode == 206,
          http.expectedContentLength <= Int64(maxBytes),
          (VideoStreamCache.normalizedTag(http.value(forHTTPHeaderField: "ETag")) ?? expectedTag) == expectedTag
    else {
      completionHandler(.cancel)
      gate.finish(.success(nil))
      return
    }
    state.withLock { $0.http = http }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let overflow = state.withLock { state -> Bool in
      guard state.data.count + data.count <= maxBytes else { return true }
      state.data.append(data)
      return false
    }
    if overflow {
      dataTask.cancel()
      gate.finish(.success(nil))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if let error {
      gate.finish(.failure(error))
      return
    }
    let snapshot = state.withLock { $0 }
    gate.finish(.success(snapshot.http.map { (snapshot.data, $0) }))
  }
}
