import CryptoKit
import Dependencies
import Foundation
import Synchronization

nonisolated extension OpenCodeServer {
  func fileReadRequest(_ target: AgentFileReference.Target) -> URLRequest? {
    if let machine = target.machine { return machineFileReadRequest(path: machine.query) }
    return fileReadRequest(location: target.location, relativePath: target.relativePath)
  }
}

nonisolated enum AgentFileError: Error, Equatable, Sendable {
  case unreadable
  case notFound
  case unauthorized
  case exceededLimit(bytes: Int64?)
  case server(Int)
  case network(String)

  static let downloadFailedMessage = "Couldn’t download this file"
  static let playbackFailedMessage = "Couldn’t play this file"

  var title: String {
    switch self {
    case .notFound: "File Not Found"
    case .exceededLimit: "File Too Large"
    default: "Couldn’t Open File"
    }
  }

  var detail: String {
    switch self {
    case .unreadable: "This path can’t be read from the server."
    case .notFound: "It may have been moved or deleted."
    case .unauthorized: "The server didn’t accept this device’s password."
    case let .exceededLimit(bytes):
      if let bytes, bytes > 0 {
        "This file is \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) and exceeds the automatic download limit."
      } else {
        "This file exceeds the automatic download limit."
      }
    case let .server(status): "The server couldn’t read it (HTTP \(status)). It may be a folder."
    case let .network(message): message
    }
  }

  static func from(status: Int) -> Self? {
    switch status {
    case 200..<300, 304: nil
    case 404: .notFound
    case 401, 403: .unauthorized
    default: .server(status)
    }
  }

  /// How much of an error's body is read to tell what it says.
  static let maxErrorBodyBytes = 4 * 1024
  private static let notFoundTags: Set<String> = [
    "FileNotFoundError", "BlobNotFoundError", "LocationNotFoundError", "MachineNotFoundError", "DeviceNotFoundError",
  ]

  /// Whether a 404 is this server saying the file isn't there. A 404 without
  /// its error is somebody else's (a proxy, another device at this address
  /// away from home) and says nothing about the file.
  static func isAuthoritativeNotFound(status: Int, body: Data?) -> Bool {
    struct Tagged: Decodable {
      var _tag: String?
      var name: String?
    }
    guard status == 404, let body, let error = try? JSONDecoder().decode(Tagged.self, from: body) else { return false }
    return [error._tag, error.name].contains { $0.map(notFoundTags.contains) == true }
  }
}

/// The way one media read takes to its server: whichever of the server's
/// addresses answers now, not the one it was saved with. Made per attempt, and
/// told how the attempt went. A request to anywhere else goes as it is.
/// Reference type with immutable storage (and non-inlined async init) to avoid
/// a Swift 6.4.2 Release (-O) IRGen crash (CallEmission::emitToExplosion) when
/// exploding a large struct's async init under NonisolatedNonsendingByDefault.
nonisolated final class MediaRoute: Sendable {
  let request: URLRequest
  private let server: OpenCodeServer?
  private let target: OpenCodeServer?
  private let link: ServerLinkClient
  private let epoch: ServerLinkEpoch
  private let sentAt: ContinuousClock.Instant

  /// `link` is for callers that run outside a task's dependencies.
  @inline(never)
  init(_ request: URLRequest, server: OpenCodeServer?, link: ServerLinkClient? = nil) async {
    @Dependency(\.serverLink) var current
    let link = link ?? current
    self.link = link
    // Read before routing, so a change while the route is found counts.
    epoch = link.epoch()
    if let server, let url = request.url, server.matchesOrigin(of: url) {
      let target = await link.route(server)
      self.server = server
      self.target = target
      self.request = Self.request(request, to: target)
    } else {
      self.server = nil
      target = nil
      self.request = request
    }
    sentAt = .now
  }

  /// `request` at `server`'s address. A `+` in the query is written `%2B`:
  /// left alone, the server reads it as a space and can't find the file.
  static func request(_ request: URLRequest, to server: OpenCodeServer) -> URLRequest {
    guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let base = URLComponents(string: server.url.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return request }
    components.scheme = base.scheme
    components.encodedHost = base.encodedHost
    components.port = base.port
    if let query = components.percentEncodedQuery, query.contains("+") {
      components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
    }
    var request = request
    request.url = components.url ?? url
    server.authorize(&request)
    return request
  }

  /// `work`, given up as soon as the connections it runs on are replaced.
  func run<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    guard let target else { return try await work() }
    return try await OpenCodeClient.untilLinkChanges(since: epoch, server: target, link: link, work)
  }

  func answered(at url: URL? = nil, contact: ServerContact = .shared) {
    guard let server else { return }
    contact.heard(from: server.persistenceID, at: url ?? request.url)
    link.noteAnswer(server.persistenceID)
  }

  func failed(_ error: any Error) {
    guard !(error is OpenCodeClient.LinkChanged), let url = request.url else { return }
    failed(TransportFailure(error, requestURL: url, contact: .shared))
  }

  /// The address didn't answer as this server would: the next read looks for
  /// it again. Nil changes nothing.
  func failed(_ failure: TransportFailure?) {
    guard let failure, let server, let target else { return }
    if failure == .notSent { link.invalidate(server, target.url) } else { link.requestFailed(server, target.url, sentAt) }
  }
}

/// What the server says about a file before the phone commits to it.
nonisolated struct AgentFileProbe: Equatable, Sendable {
  var size: Int64?
  var mime: String?
  /// The server answered a byte range with 206, so media can stream.
  var supportsRanges: Bool
  var entityTag: String?
  var lastModified: String?

  /// Reads the response to `Range: bytes=0-1`. A server without range
  /// support answers 200 with the whole file (the caller cancels it).
  init(response: HTTPURLResponse) {
    let contentRange = response.value(forHTTPHeaderField: "Content-Range")
    supportsRanges = response.statusCode == 206
    if supportsRanges {
      size = contentRange.flatMap(Self.totalLength(contentRange:))
    } else if response.statusCode == 416 {
      size = contentRange.flatMap(Self.totalLength(contentRange:)) ?? 0
    } else {
      size = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
    }
    mime = response.mimeType
    entityTag = response.value(forHTTPHeaderField: "ETag")
    lastModified = response.value(forHTTPHeaderField: "Last-Modified")
  }

  init(size: Int64?, mime: String?, supportsRanges: Bool, entityTag: String? = nil, lastModified: String? = nil) {
    self.size = size
    self.mime = mime
    self.supportsRanges = supportsRanges
    self.entityTag = entityTag
    self.lastModified = lastModified
  }

  /// `bytes 0-1/48213` → 48213; `bytes */48213` → 48213; `*` totals are unknown.
  static func totalLength(contentRange: String) -> Int64? {
    guard let slash = contentRange.lastIndex(of: "/") else { return nil }
    return Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
  }
}

/// Downloads into Caches with progress, revalidating with the server's
/// validators when it sends them. One instance per open viewer.
nonisolated enum AgentFileLoader {
  /// Above this, a file that can't stream asks before downloading.
  static let confirmationBytes: Int64 = 100 * 1024 * 1024
  /// Text above this skips per-line highlighting in the code viewer.
  static let maxHighlightedBytes = 2 * 1024 * 1024
  /// Text above this opens in Quick Look rather than the lazy text viewer.
  static let maxTextBytes = 16 * 1024 * 1024
  /// Disk cache cap across downloaded agent files and `.validators` sidecars.
  static let maxDiskBytes: Int64 = 512 * 1024 * 1024

  private struct CacheState {
    var protectedFolders: [String: Int] = [:]
  }

  private static let cacheWriteLock = Mutex(CacheState())
  private static let defaultDirectories = DefaultDirectoryCache()

  /// An anchored read request plus the direct-parent fallback when `primary`
  /// widened `location[directory]` (used once on 404 for symlinked folders
  /// whose realpath leaves the wider root, such as `~/content -> /Volumes/…`).
  struct ReadRequests: Sendable {
    var primary: URLRequest
    var fallback: URLRequest?
  }

  static func rememberDefaultDirectory(_ directory: String, for server: OpenCodeServer) {
    guard !directory.isEmpty else { return }
    defaultDirectories.remember(directory, for: server.persistenceID)
  }

  static func defaultDirectory(for server: OpenCodeServer) async -> String? {
    if let cached = defaultDirectories.cached(for: server.persistenceID) { return cached }
    @Dependency(\.openCodeClient) var client
    let fetch = client.defaultDirectory
    return await defaultDirectories.load(for: server.persistenceID) { await fetch(server) }
  }

  /// Authenticated `/api/fs/read` request anchored to avoid booting a new
  /// server location per outside-project subfolder. In-project and paired
  /// machine targets skip the default-directory lookup completely.
  static func readRequests(
    for target: AgentFileReference.Target, in sessionDirectory: String?, server: OpenCodeServer
  ) async -> ReadRequests? {
    if target.machine != nil || AgentImagePlan.isInside(target, directory: sessionDirectory) {
      return server.fileReadRequest(target).map { ReadRequests(primary: $0, fallback: nil) }
    }
    let defaultDir = await defaultDirectory(for: server)
    let anchored = target.anchored(in: sessionDirectory, defaultDirectory: defaultDir)
    guard let primary = server.fileReadRequest(anchored) else { return nil }
    let fallback = anchored.location != target.location ? server.fileReadRequest(target) : nil
    return ReadRequests(primary: primary, fallback: fallback)
  }

  static var cacheDirectory: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appending(path: "AgentFiles", directoryHint: .isDirectory)
  }

  static func authorizedRequest(_ request: URLRequest, server: OpenCodeServer?) -> URLRequest {
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    if let server, let url = request.url, server.matchesOrigin(of: url) {
      server.authorize(&request)
    }
    return request
  }

  static func probe(
    _ request: URLRequest,
    server: OpenCodeServer? = nil,
    contact: ServerContact = .shared,
    fetch: @Sendable (URLRequest) async throws -> (HTTPURLResponse, @Sendable () -> Void) = { request in
      let (bytes, response) = try await StreamingFileLoader.session.bytes(for: request)
      guard let http = response as? HTTPURLResponse else {
        bytes.task.cancel()
        throw AgentFileError.network("The server sent an unexpected response.")
      }
      // Drain a tiny 206/304/416 body so HTTP/1.1 keep-alive (e.g. OpenTunnel)
      // keeps the warm TLS connection instead of tearing it down on cancel.
      if (http.statusCode == 206 || http.statusCode == 304 || http.statusCode == 416),
         http.expectedContentLength >= 0, http.expectedContentLength <= 64 {
        var count = 0
        for try await _ in bytes {
          count += 1
          if count > 64 { bytes.task.cancel(); break }
        }
        return (http, {})
      }
      return (http, { bytes.task.cancel() })
    }
  ) async throws -> AgentFileProbe {
    let route = await MediaRoute(authorizedRequest(request, server: server), server: server)
    var ranged = route.request
    ranged.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    do {
      let (http, cancel) = try await NetworkRetry.$policy.withValue(.once) { [ranged] in
        try await fetch(ranged)
      }
      // Headers are all the probe needs; an old server is already sending
      // the whole file.
      cancel()
      if http.statusCode != 416, let error = AgentFileError.from(status: http.statusCode) {
        AppLog.network.notice("File probe failed: status=\(http.statusCode)")
        throw error
      }
      route.answered(at: http.url, contact: contact)
      return AgentFileProbe(response: http)
    } catch let error as AgentFileError {
      throw error
    } catch {
      if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) { throw CancellationError() }
      route.failed(error)
      AppLog.network.error("File probe failed: \(OpenCodeClient.logDescription(error))")
      throw AgentFileError.network(AgentFileError.downloadFailedMessage)
    }
  }

  struct Validators: Codable, Equatable, Sendable {
    var entityTag: String?
    var lastModified: String?
  }

  /// Caches/AgentFiles/<hash of server + path>/<name>.
  static func cacheURL(server: OpenCodeServer, absolutePath: String, name: String) -> URL {
    let digest = SHA256.hash(data: Data("\(server.persistenceID)|\(absolutePath)".utf8))
    let key = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    return cacheDirectory
      .appending(path: key, directoryHint: .isDirectory)
      .appending(path: AttachmentFileType.sanitizedName(name), directoryHint: .notDirectory)
  }

  /// Canonicalizes a path even when its trailing folder does not exist yet so
  /// `/var/...` and `/private/var/...` share the same protection key.
  private static func folderKey(_ url: URL) -> String {
    var current = url.standardizedFileURL
    var tail: [String] = []
    let fm = FileManager.default
    while !fm.fileExists(atPath: current.path) {
      let parent = current.deletingLastPathComponent()
      guard parent.path != current.path else { break }
      tail.append(current.lastPathComponent)
      current = parent
    }
    var resolved = current.resolvingSymlinksInPath()
    for component in tail.reversed() {
      resolved.append(path: component)
    }
    return resolved.standardizedFileURL.path
  }

  private static func acquireFolderProtection(_ folder: URL) -> String {
    let key = folderKey(folder)
    cacheWriteLock.withLock { $0.protectedFolders[key, default: 0] += 1 }
    return key
  }

  private static func releaseFolderProtection(_ key: String) {
    cacheWriteLock.withLock { state in
      guard let count = state.protectedFolders[key] else { return }
      if count <= 1 {
        state.protectedFolders.removeValue(forKey: key)
      } else {
        state.protectedFolders[key] = count - 1
      }
    }
  }

  /// Removes the oldest `<key>` subdirectories (by newest member access or modification
  /// date) until regular-file bytes across `directory` are at most `limit`, skipping
  /// `keptFolder` and any currently protected in-flight folders. Returns the bytes left.
  @discardableResult
  static func trim(_ directory: URL = cacheDirectory, to limit: Int64 = maxDiskBytes, keeping keptFolder: String? = nil) -> Int64 {
    cacheWriteLock.withLock { state in
      trimLocked(directory, above: limit, to: limit, keeping: keptFolder, protectedFolders: state.protectedFolders)
    }
  }

  @discardableResult
  static func trimIfNeeded(
    _ directory: URL = cacheDirectory,
    above trigger: Int64 = maxDiskBytes,
    to target: Int64 = maxDiskBytes / 4 * 3,
    keeping keptFolder: String? = nil
  ) -> Int64 {
    cacheWriteLock.withLock { state in
      trimLocked(directory, above: trigger, to: target, keeping: keptFolder, protectedFolders: state.protectedFolders)
    }
  }

  private static func trimLocked(
    _ directory: URL,
    above trigger: Int64,
    to target: Int64,
    keeping keptFolder: String?,
    protectedFolders: [String: Int]
  ) -> Int64 {
    let folderKeys: Set<URLResourceKey> = [.isDirectoryKey]
    let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
    let fm = FileManager.default
    let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(folderKeys))) ?? []
    var folders: [(url: URL, bytes: Int64, used: Date)] = []
    for entry in entries {
      guard (try? entry.resourceValues(forKeys: folderKeys))?.isDirectory == true else { continue }
      let members = (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: Array(fileKeys))) ?? []
      var bytes: Int64 = 0
      var newest: Date = .distantPast
      for member in members {
        guard let values = try? member.resourceValues(forKeys: fileKeys), values.isRegularFile == true else { continue }
        bytes += Int64(values.fileSize ?? 0)
        if let date = values.contentAccessDate ?? values.contentModificationDate, date > newest {
          newest = date
        }
      }
      folders.append((entry, bytes, newest))
    }
    let initialTotal = folders.reduce(Int64(0)) { $0 + $1.bytes }
    guard initialTotal > trigger else { return initialTotal }
    var total = initialTotal
    for folder in folders.sorted(by: { $0.used < $1.used }) where total > target {
      guard folder.url.lastPathComponent != keptFolder,
            (protectedFolders[folderKey(folder.url)] ?? 0) == 0
      else { continue }
      do {
        try fm.removeItem(at: folder.url)
        total -= folder.bytes
      } catch {
        AppLog.network.error("Agent files: couldn’t trim cache folder (\((error as NSError).code))")
      }
    }
    if total < initialTotal {
      AppLog.network.info("Agent files: trimmed disk cache to \(total) bytes")
    }
    return total
  }

  /// Downloads `request` to `destination`, reporting `(received, expected)`.
  /// A cached copy with validators is reused when the server answers 304.
  static func download(
    _ request: URLRequest,
    to destination: URL,
    server: OpenCodeServer? = nil,
    maxBytes: Int64? = nil,
    contact: ServerContact = .shared,
    transfer: (@Sendable (URLRequest, @escaping @Sendable (Int64, Int64?) -> Void) async throws -> (URL, URLResponse))? = nil,
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> URL {
    let folder = destination.deletingLastPathComponent()
    let sidecar = destination.appendingPathExtension("validators")
    let baseRequest = authorizedRequest(request, server: server)
    let protectedKey = acquireFolderProtection(folder)
    defer { releaseFolderProtection(protectedKey) }

    for attempt in 0..<2 {
      var attemptRequest = baseRequest
      if attempt == 0 {
        let validators: Validators? = cacheWriteLock.withLock { _ -> Validators? in
          guard FileManager.default.fileExists(atPath: destination.path),
                let data = try? Data(contentsOf: sidecar)
          else { return nil }
          return try? JSONDecoder().decode(Validators.self, from: data)
        }
        if let tag = validators?.entityTag { attemptRequest.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        if let date = validators?.lastModified { attemptRequest.setValue(date, forHTTPHeaderField: "If-Modified-Since") }
      } else {
        attemptRequest.setValue(nil, forHTTPHeaderField: "If-None-Match")
        attemptRequest.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
      }
      let sentValidators = attemptRequest.value(forHTTPHeaderField: "If-None-Match") != nil
        || attemptRequest.value(forHTTPHeaderField: "If-Modified-Since") != nil
      let route = await MediaRoute(attemptRequest, server: server)
      let requestForAttempt = route.request
      let temporary: URL
      let response: URLResponse
      do {
        (temporary, response) = try await NetworkRetry.$policy.withValue(.once) {
          if let transfer {
            return try await transfer(requestForAttempt, progress)
          }
          return try await DownloadProgressDelegate.download(requestForAttempt, maxBytes: maxBytes, progress: progress)
        }
      } catch let error as AgentFileError {
        throw error
      } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
        let bytes = (error.userInfo[DownloadProgressDelegate.exceededBytesUserInfoKey] as? NSNumber)?.int64Value
        AppLog.network.notice("File download exceeded limit: bytes=\(bytes ?? -1) max=\(maxBytes ?? -1)")
        throw AgentFileError.exceededLimit(bytes: bytes)
      } catch {
        if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) { throw CancellationError() }
        route.failed(error)
        AppLog.network.error("File download failed: \(OpenCodeClient.logDescription(error))")
        throw AgentFileError.network(AgentFileError.downloadFailedMessage)
      }
      // Moved into the cache on success; removed on every other path.
      defer { try? FileManager.default.removeItem(at: temporary) }
      guard let http = response as? HTTPURLResponse else { throw AgentFileError.network("The server sent an unexpected response.") }
      if http.statusCode == 304 {
        let reused = cacheWriteLock.withLock { _ -> Bool in
          guard FileManager.default.fileExists(atPath: destination.path) else { return false }
          var refreshed = destination
          var values = URLResourceValues()
          values.contentAccessDate = Date()
          do {
            try refreshed.setResourceValues(values)
          } catch {
            AppLog.network.error("Agent files: couldn’t update access date (\((error as NSError).code))")
          }
          return true
        }
        if reused {
          route.answered(at: http.url, contact: contact)
          return destination
        }
        if attempt == 0 && sentValidators {
          AppLog.network.notice("File download got 304 after cached copy disappeared; retrying unconditionally")
          continue
        }
        AppLog.network.notice("File download got 304 without a cached copy")
        throw AgentFileError.server(304)
      }
      if let error = AgentFileError.from(status: http.statusCode) {
        AppLog.network.notice("File download failed: status=\(http.statusCode)")
        throw error
      }
      if let maxBytes,
         let fileSize = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
         Int64(fileSize) > maxBytes {
        AppLog.network.notice("File download exceeded limit: bytes=\(fileSize) max=\(maxBytes)")
        throw AgentFileError.exceededLimit(bytes: Int64(fileSize))
      }
      route.answered(at: http.url, contact: contact)
      let probe = AgentFileProbe(response: http)
      let validators = Validators(entityTag: probe.entityTag, lastModified: probe.lastModified)
      try cacheWriteLock.withLock { _ in
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
          _ = try fm.replaceItemAt(destination, withItemAt: temporary, backupItemName: nil, options: [])
        } else {
          try fm.moveItem(at: temporary, to: destination)
        }
        if validators.entityTag != nil || validators.lastModified != nil, let data = try? JSONEncoder().encode(validators) {
          try? data.write(to: sidecar, options: .atomic)
        } else {
          try? fm.removeItem(at: sidecar)
        }
      }
      scheduleTrim(keeping: folder, protectedKey: protectedKey)
      return destination
    }
    throw AgentFileError.server(304)
  }

  /// Installs an already-complete cached file (e.g. from `VideoStreamCache`)
  /// at `destination` under its real filename using an APFS copy-on-write
  /// clone (`copyItem`) and writes its `.validators` sidecar.
  static func installCachedCopy(from source: URL, to destination: URL, validators: Validators) throws -> URL {
    let folder = destination.deletingLastPathComponent()
    let sidecar = destination.appendingPathExtension("validators")
    let protectedKey = acquireFolderProtection(folder)
    defer { releaseFolderProtection(protectedKey) }
    try cacheWriteLock.withLock { _ in
      let fm = FileManager.default
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let staged = folder.appending(path: ".stage-\(UUID().uuidString)")
      try fm.copyItem(at: source, to: staged)
      do {
        if fm.fileExists(atPath: destination.path) {
          _ = try fm.replaceItemAt(destination, withItemAt: staged, backupItemName: nil, options: [])
        } else {
          try fm.moveItem(at: staged, to: destination)
        }
      } catch {
        do { try fm.removeItem(at: staged) } catch {
          AppLog.network.notice("Agent files: couldn’t clean staged copy (\((error as NSError).code))")
        }
        throw error
      }
      if validators.entityTag != nil || validators.lastModified != nil {
        do {
          let data = try JSONEncoder().encode(validators)
          try data.write(to: sidecar, options: .atomic)
        } catch {
          AppLog.network.notice("Agent files: couldn’t write validators (\((error as NSError).code))")
        }
      }
    }
    scheduleTrim(keeping: folder, protectedKey: protectedKey)
    return destination
  }

  /// Keeps bytes an image preview already read under the viewer's copy name,
  /// with the server's validators, so the viewer's conditional read gets a
  /// 304 (or reuses the copy as it is). Refuses more than `maxBytes` and
  /// never replaces a copy written after this read started.
  static func store(_ data: Data, at destination: URL, validators: Validators, maxBytes: Int64, readAt: Date) {
    guard Int64(data.count) <= maxBytes else {
      AppLog.network.notice("Agent files: skipped preview copy over limit (bytes=\(data.count) max=\(maxBytes))")
      return
    }
    let folder = destination.deletingLastPathComponent()
    let sidecar = destination.appendingPathExtension("validators")
    let protectedKey = acquireFolderProtection(folder)
    defer { releaseFolderProtection(protectedKey) }
    let wrote = cacheWriteLock.withLock { _ -> Bool in
      let fm = FileManager.default
      if let modified = try? destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
         modified >= readAt {
        return false
      }
      do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        if validators.entityTag != nil || validators.lastModified != nil {
          try JSONEncoder().encode(validators).write(to: sidecar, options: .atomic)
        } else if fm.fileExists(atPath: sidecar.path) {
          try fm.removeItem(at: sidecar)
        }
        return true
      } catch {
        AppLog.network.notice("Agent files: couldn’t keep preview copy (\((error as NSError).code))")
        return false
      }
    }
    if wrote { scheduleTrim(keeping: folder, protectedKey: protectedKey) }
  }

  private static func scheduleTrim(keeping folder: URL, protectedKey: String) {
    let cacheRoot = cacheDirectory
    guard protectedKey.hasPrefix(folderKey(cacheRoot) + "/") else { return }
    let keptFolder = folder.lastPathComponent
    let trimProtection = acquireFolderProtection(folder)
    Task.detached(priority: .background) {
      defer { Self.releaseFolderProtection(trimProtection) }
      Self.trimIfNeeded(cacheRoot, above: Self.maxDiskBytes, to: Self.maxDiskBytes / 4 * 3, keeping: keptFolder)
    }
  }

  /// UTF-8 text for the viewer, or nil for binary or oversized files.
  static func readText(at url: URL) -> String? {
    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxTextBytes,
          let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.prefix(8192).contains(0)
    else { return nil }
    guard var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
    text.makeContiguousUTF8()
    return text
  }
}

/// One download's delegate on the shared media session: the async
/// `download(for:delegate:)` doesn't deliver write progress to a task
/// delegate, so the task gets this one.
nonisolated final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
  static let exceededBytesUserInfoKey = "AgentFileExceededBytes"

  private let maxBytes: Int64?
  private let report: @Sendable (Int64, Int64?) -> Void
  private let lastReported = Mutex<Int64>(-1)
  private let continuation = Mutex<CheckedContinuation<(URL, URLResponse), Error>?>(nil)

  init(maxBytes: Int64? = nil, report: @escaping @Sendable (Int64, Int64?) -> Void) {
    self.maxBytes = maxBytes
    self.report = report
  }

  static func download(
    _ request: URLRequest,
    maxBytes: Int64? = nil,
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> (URL, URLResponse) {
    @Dependency(\.openCodeTransport) var transport
    var request = request
    request.timeoutInterval = min(request.timeoutInterval, 20)
    let delegate = DownloadProgressDelegate(maxBytes: maxBytes, report: progress)
    let task = transport.media.downloadTask(with: request)
    task.delegate = delegate
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.continuation.withLock { $0 = continuation }
        if Task.isCancelled {
          delegate.resume(with: .failure(CancellationError()))
        } else {
          task.resume()
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  private static func exceededLimitError(bytes: Int64?) -> URLError {
    let userInfo: [String: Any] = bytes.map { [exceededBytesUserInfoKey: NSNumber(value: $0)] } ?? [:]
    return URLError(.dataLengthExceedsMaximum, userInfo: userInfo)
  }

  private func resume(with result: Result<(URL, URLResponse), Error>) {
    continuation.withLock { continuation in
      continuation?.resume(with: result)
      continuation = nil
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    // Success already resumed from didFinishDownloadingTo.
    if let error { resume(with: .failure(error)) }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    if let maxBytes, totalBytesExpectedToWrite > maxBytes || totalBytesWritten > maxBytes {
      let knownBytes = totalBytesExpectedToWrite > maxBytes ? totalBytesExpectedToWrite : nil
      resume(with: .failure(Self.exceededLimitError(bytes: knownBytes)))
      downloadTask.cancel()
      return
    }
    let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
    let step = max((expected ?? 0) / 200, 128 * 1024)
    let shouldReport = lastReported.withLock { last in
      guard totalBytesWritten == expected || totalBytesWritten - last >= step else { return false }
      last = totalBytesWritten
      return true
    }
    if shouldReport { report(totalBytesWritten, expected) }
  }

  /// The file at `location` is deleted when this returns, so it moves first.
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let response = downloadTask.response else {
      resume(with: .failure(URLError(.badServerResponse)))
      return
    }
    if let maxBytes,
       let fileSize = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
       Int64(fileSize) > maxBytes {
      resume(with: .failure(Self.exceededLimitError(bytes: Int64(fileSize))))
      return
    }
    let kept = FileManager.default.temporaryDirectory.appending(path: "agent-file-\(UUID().uuidString)")
    do {
      try FileManager.default.moveItem(at: location, to: kept)
      resume(with: .success((kept, response)))
    } catch {
      resume(with: .failure(error))
    }
  }
}

/// Coalesces one `GET /api/location` lookup per server so concurrent reads of
/// outside-project media share the server's already-booted default directory.
private nonisolated final class DefaultDirectoryCache: Sendable {
  private struct State {
    var values = RecencyMap<String, String>()
    var inFlight: [String: Task<String?, Never>] = [:]
  }

  private static let maxServers = 32
  private let state = Mutex(State())

  func cached(for serverID: String) -> String? {
    state.withLock { $0.values.value(forKey: serverID) }
  }

  func remember(_ directory: String, for serverID: String) {
    state.withLock { state in
      state.values.set(directory, forKey: serverID)
      while state.values.count > Self.maxServers { state.values.removeOldest() }
    }
  }

  func load(for serverID: String, fetch: @escaping @Sendable () async -> String?) async -> String? {
    let task: Task<String?, Never> = state.withLock { state in
      if let hit = state.values.value(forKey: serverID) { return Task { hit } }
      if let running = state.inFlight[serverID] { return running }
      let created = Task { await fetch() }
      state.inFlight[serverID] = created
      return created
    }
    let value = await task.value
    state.withLock { state in
      state.inFlight[serverID] = nil
      if let value, !value.isEmpty {
        state.values.set(value, forKey: serverID)
        while state.values.count > Self.maxServers { state.values.removeOldest() }
      }
    }
    return value
  }
}
