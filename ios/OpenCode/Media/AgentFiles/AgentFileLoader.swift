import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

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

  private static func noteContact(_ contact: ServerContact, server: OpenCodeServer?, requestURL: URL?, responseURL: URL?) {
    guard let server, let requestURL, server.matchesOrigin(of: requestURL) else { return }
    contact.heard(from: server.persistenceID, at: responseURL ?? requestURL)
  }

  static func probe(
    _ request: URLRequest,
    server: OpenCodeServer? = nil,
    contact: ServerContact = .shared,
    fetch: @Sendable (URLRequest) async throws -> (HTTPURLResponse, @Sendable () -> Void) = { request in
      let (bytes, response) = try await URLSession.shared.bytes(for: request)
      guard let http = response as? HTTPURLResponse else {
        bytes.task.cancel()
        throw AgentFileError.network("The server sent an unexpected response.")
      }
      return (http, { bytes.task.cancel() })
    }
  ) async throws -> AgentFileProbe {
    var request = authorizedRequest(request, server: server)
    request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    do {
      let (http, cancel) = try await NetworkRetry.$policy.withValue(.once) {
        try await fetch(request)
      }
      // Headers are all the probe needs; an old server is already sending
      // the whole file.
      cancel()
      if http.statusCode != 416, let error = AgentFileError.from(status: http.statusCode) {
        AppLog.network.notice("File probe failed: status=\(http.statusCode)")
        throw error
      }
      noteContact(contact, server: server, requestURL: request.url, responseURL: http.url)
      return AgentFileProbe(response: http)
    } catch let error as AgentFileError {
      throw error
    } catch {
      if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) { throw CancellationError() }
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
      let requestForAttempt = attemptRequest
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
          noteContact(contact, server: server, requestURL: requestForAttempt.url, responseURL: http.url)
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
      noteContact(contact, server: server, requestURL: requestForAttempt.url, responseURL: http.url)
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
      let cacheRoot = cacheDirectory
      if protectedKey.hasPrefix(folderKey(cacheRoot) + "/") {
        let keptFolder = folder.lastPathComponent
        let trimProtection = acquireFolderProtection(folder)
        Task.detached(priority: .background) {
          defer { Self.releaseFolderProtection(trimProtection) }
          Self.trimIfNeeded(cacheRoot, above: Self.maxDiskBytes, to: Self.maxDiskBytes / 4 * 3, keeping: keptFolder)
        }
      }
      return destination
    }
    throw AgentFileError.server(304)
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

/// One download on its own session: the async `download(for:delegate:)`
/// doesn't deliver write progress to a task delegate, a session delegate does.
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
    let delegate = DownloadProgressDelegate(maxBytes: maxBytes, report: progress)
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.downloadTask(with: request)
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

/// Streams a file to AVPlayer through authenticated range requests. AVPlayer
/// can't attach the server password itself, so the asset uses a private
/// scheme and this delegate fetches each byte range it asks for.
nonisolated final class StreamingFileLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
  static let scheme = "opencode-stream"

  private let request: URLRequest
  private let serverPersistenceID: String?
  private let contentType: String?
  private let lastError = Mutex<AgentFileError?>(nil)
  private let queue = DispatchQueue(label: "ai.opencode.streaming-file-loader")

  var failureError: AgentFileError? { lastError.withLock { $0 } }
  /// Touched only on `queue`.
  private var loads: [Int: AVAssetResourceLoadingRequest] = [:]
  private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]
  private var session: URLSession!

  init(request: URLRequest, server: OpenCodeServer? = nil, mime: String?, fileName: String) {
    self.request = AgentFileLoader.authorizedRequest(request, server: server)
    if let server, let url = request.url, server.matchesOrigin(of: url) {
      self.serverPersistenceID = server.persistenceID
    } else {
      self.serverPersistenceID = nil
    }
    contentType = (mime.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: AttachmentFileType.fileExtension(fileName)))?.identifier
    super.init()
    let operations = OperationQueue()
    operations.underlyingQueue = queue
    operations.maxConcurrentOperationCount = 1
    session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: operations)
  }

  func makeAsset() -> AVURLAsset? {
    guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    components.scheme = Self.scheme
    guard let streamURL = components.url else { return nil }
    let asset = AVURLAsset(url: streamURL)
    asset.resourceLoader.setDelegate(self, queue: queue)
    return asset
  }

  /// Breaks the session's strong reference to this delegate.
  func invalidate() {
    session.invalidateAndCancel()
  }

  /// The Range header for one AVFoundation request.
  static func rangeHeader(offset: Int64, length: Int, toEnd: Bool) -> String {
    if toEnd || length <= 0 { return "bytes=\(offset)-" }
    return "bytes=\(offset)-\(offset + Int64(length) - 1)"
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    var ranged = request
    if let data = loadingRequest.dataRequest {
      ranged.setValue(
        Self.rangeHeader(offset: data.requestedOffset, length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource),
        forHTTPHeaderField: "Range"
      )
    } else {
      ranged.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    }
    let task = session.dataTask(with: ranged)
    loads[task.taskIdentifier] = loadingRequest
    tasks[ObjectIdentifier(loadingRequest)] = task
    task.resume()
    return true
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
    guard let task = tasks.removeValue(forKey: ObjectIdentifier(loadingRequest)) else { return }
    loads[task.taskIdentifier] = nil
    task.cancel()
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let loading = loads[dataTask.taskIdentifier] else {
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      finish(dataTask, error: URLError(.badServerResponse))
      completionHandler(.cancel)
      return
    }
    guard http.statusCode == 206 else {
      let failure = AgentFileError.from(status: http.statusCode) ?? AgentFileError.server(http.statusCode)
      lastError.withLock { $0 = failure }
      AppLog.network.notice("File stream range rejected: status=\(http.statusCode)")
      finish(dataTask, error: failure)
      completionHandler(.cancel)
      return
    }
    if let serverPersistenceID {
      ServerContact.shared.heard(from: serverPersistenceID, at: http.url ?? request.url)
    }
    if let info = loading.contentInformationRequest {
      let probe = AgentFileProbe(response: http)
      info.contentType = contentType
      if let size = probe.size { info.contentLength = size }
      info.isByteRangeAccessSupported = true
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    loads[dataTask.taskIdentifier]?.dataRequest?.respond(with: data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if (error as? URLError)?.code == .cancelled {
      forget(task)
      return
    }
    finish(task, error: error)
  }

  private func finish(_ task: URLSessionTask, error: Error?) {
    guard let loading = forget(task) else { return }
    if let error { loading.finishLoading(with: error) } else { loading.finishLoading() }
  }

  @discardableResult
  private func forget(_ task: URLSessionTask) -> AVAssetResourceLoadingRequest? {
    guard let loading = loads.removeValue(forKey: task.taskIdentifier) else { return nil }
    tasks[ObjectIdentifier(loading)] = nil
    return loading
  }
}
