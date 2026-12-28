import ComposableArchitecture
import Foundation
import Synchronization

/// Whether a file a session named is there, so Session Media lists only
/// files that exist instead of tiles that open "File Not Found".
nonisolated enum AgentFileCheck: Equatable, Sendable {
  /// There, at `reference`: a bare name found in a subfolder resolves to its path.
  case found(AgentFileReference)
  case missing
}

nonisolated struct AgentFileCheckClient: Sendable {
  /// The file's state from `MediaAvailability`, asked for if it isn't known. A
  /// bare name that isn't at the root is looked up by its exact name and
  /// resolves only when one file has it (none or several: missing). No answer
  /// counts as found, so a slow or offline server never hides a card.
  var check: @Sendable (_ server: OpenCodeServer, _ directory: String, _ reference: AgentFileReference) async -> AgentFileCheck

  /// Anything that gets a card and has a place to look. A file outside the
  /// session's folder is looked for in its folder's listing, never read:
  /// reading one starts a server location for its folder.
  static func checks(_ reference: AgentFileReference, directory: String?) -> Bool {
    reference.kind.showsCard && reference.target(in: directory) != nil
  }

  /// A relative path or bare name the folder's root doesn't have: the one file
  /// matching it, or missing for none or several. Only a 404 hides a file,
  /// so a find that fails keeps it.
  static func found(afterRootMiss reference: AgentFileReference, server: OpenCodeServer, directory: String) async -> AgentFileCheck {
    @Dependency(\.openCodeClient) var client
    let query = AgentFileLookup.normalizedRelative(reference.path)
    guard let files = try? await client.findFiles(server, directory, query, findLimit) else { return .found(reference) }
    guard let target = AgentFileLookup.uniqueFindMatch(for: reference, in: files, directory: directory) else { return .missing }
    return .found(AgentFileReference(path: target.relativePath, line: reference.line))
  }

  /// A machine file is there when its folder's listing names it. Only a 404
  /// (no such folder or machine) hides it; an offline machine (503) keeps it.
  static func found(onMachine file: MachinePath, reference: AgentFileReference, server: OpenCodeServer) async -> AgentFileCheck {
    @Dependency(\.openCodeClient) var client
    guard let folder = file.parent else { return .missing }
    do throws(OpenCodeClientError) {
      let entries = try await client.listMachineFiles(server, folder.query)
      // The listing may spell the folder differently (`~` expanded); the name is enough.
      let caseless = MachinePath.isDrive(file.path)
      let listed = entries.contains { entry in
        guard !entry.isDirectory, let name = entry.path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return false }
        return caseless ? name.lowercased() == file.name.lowercased() : name == file.name
      }
      return listed ? .found(reference) : .missing
    } catch {
      return error.statusCode == 404 ? .missing : .found(reference)
    }
  }

  static let concurrentChecks = 4
  static let findLimit = 50
}

nonisolated extension AgentFileCheckClient: DependencyKey {
  static let liveValue = Self { server, directory, reference in
    @Dependency(\.mediaAvailability) var availability
    switch await availability.resolve(reference, server: server, directory: directory) {
    case .missing, .unready: return .missing
    case let .found(media), let .deferredOutside(media): return .found(media.reference)
    case let .deferredConstrained(media): return .found(media?.reference ?? reference)
    case .pending, .transient: return .found(reference)
    }
  }

  /// Inert: every file is there.
  static let testValue = Self { _, _, reference in .found(reference) }
}

nonisolated extension DependencyValues {
  var agentFileCheck: AgentFileCheckClient {
    get { self[AgentFileCheckClient.self] }
    set { self[AgentFileCheckClient.self] = newValue }
  }
}

// MARK: - Asking the server

/// The questions `MediaAvailability` asks. Tests answer them without a network.
nonisolated struct MediaChecker: Sendable {
  struct Read: Equatable, Sendable {
    /// The file at `target`, under the name it'll be known by.
    var reference: AgentFileReference
    /// Nil for a video sent as a `media:` blob, which has no path.
    var target: AgentFileReference.Target?
    var server: OpenCodeServer
    /// What an earlier run learned, to revalidate instead of reading again.
    var known: MediaShape?
    /// Low Data Mode: only whether it's there, not what it looks like.
    var existenceOnly = false
  }

  enum Answer: Equatable, Sendable {
    case found(ResolvedMedia)
    case missing
    case unready(tag: String?)
    /// No answer, or none that says anything about the file.
    case unavailable(canRetry: Bool)
    /// Low Data Mode refused the read.
    case constrained
  }

  var read: @Sendable (Read) async -> Answer
  /// A file outside the session's folder, from its folder's listing.
  var presence: @Sendable (AgentFileReference.Target, OpenCodeServer) async -> FolderListingScanner.Presence = { _, _ in .indeterminate }
  /// Files in the project whose path matches; nil when it couldn't be asked.
  var find: @Sendable (_ server: OpenCodeServer, _ directory: String, _ query: String) async -> [OpenCodeAutocompleteFile]? = { _, _, _ in nil }
  var home: @Sendable (OpenCodeServer) async -> String? = { _ in nil }
  var forgetFolders: @Sendable (_ serverID: String) async -> Void = { _ in }

  /// `reference` known only from an earlier run, or by name.
  static func remembered(_ reference: AgentFileReference, _ known: MediaShape?) -> ResolvedMedia {
    let type: String? = switch AttachmentFileType.fileExtension(reference.name) {
    case "png": "public.png"
    case "gif": "com.compuserve.gif"
    case "bmp": "com.microsoft.bmp"
    case "tif", "tiff": "public.tiff"
    default: nil
    }
    let isTooLarge = reference.kind == .image && known.map { !ImageDownsampling.isSafeToDecode(size: $0.size, type: type) } == true
    return ResolvedMedia(
      reference: reference, kind: reference.kind, pixelSize: known?.size, duration: known?.duration,
      isPlayable: reference.isNonPlayableVideoContainer ? false : known?.isPlayable, entityTag: known?.entityTag,
      mime: reference.mime, isOverDecodeLimit: isTooLarge
    )
  }
}

nonisolated extension MediaChecker {
  static let live: MediaChecker = {
    let folders = FolderListingScanner()
    return MediaChecker(
      read: { await liveRead($0) },
      presence: { target, server in await folders.presence(of: target, server: server) },
      find: { server, directory, query in await liveFind(server, directory, query) },
      home: { server in await liveHome(server) },
      forgetFolders: { serverID in await folders.forget(server: serverID) }
    )
  }()

  private static func liveFind(_ server: OpenCodeServer, _ directory: String, _ query: String) async -> [OpenCodeAutocompleteFile]? {
    @Dependency(\.openCodeClient) var client
    return try? await NetworkRetry.$policy.withValue(.once) {
      try await client.findFiles(server, directory, query, AgentFileCheckClient.findLimit)
    }
  }

  private static func liveHome(_ server: OpenCodeServer) async -> String? {
    @Dependency(\.openCodeClient) var client
    return AgentFileReference.home(from: await client.defaultDirectory(server))
  }

  /// Enough for almost every picture's header and a video's index at its front.
  static let headBytes = 64 * 1024
  /// A photo's own thumbnail and notes can push its size this far in.
  static let imageHeaderBytes = 256 * 1024

  /// One small read says whether the file is there, how big it is, and for a
  /// picture or a video what shape. A server that ignores ranges sends all of
  /// it: that's cut off as soon as the header has been seen.
  static func liveRead(_ read: Read) async -> Answer {
    let reference = read.reference
    let kind = reference.kind
    let looksInside = !read.existenceOnly && (kind == .image && !reference.isVectorImage || reference.isISOBaseMediaVideo)
    guard let request = urlRequest(for: read) else { return .unavailable(canRetry: false) }

    let limit = kind == .image ? imageHeaderBytes : MP4HeaderParser.maxProbeBytes
    let result = await MediaHead.load(
      request, server: read.server, range: 0..<UInt64(looksInside ? headBytes : 2),
      limit: looksInside ? limit : 0, isEnough: headerIsEnough(for: kind)
    )
    let head: MediaHead
    switch result {
    case let .answered(answered): head = answered
    case .unchanged: return .found(remembered(reference, read.known))
    case .missing: return .missing
    case let .empty(tag): return .unready(tag: tag)
    case let .failed(canRetry): return .unavailable(canRetry: canRetry)
    case .constrained: return .constrained
    }

    var media = ResolvedMedia(
      reference: reference, kind: kind, byteCount: head.probe.size ?? reference.movieBlob?.byteCount,
      supportsRanges: head.probe.supportsRanges, entityTag: head.probe.entityTag, lastModified: head.probe.lastModified,
      mime: head.probe.mime ?? reference.mime
    )
    if reference.isVectorImage || reference.isNonPlayableVideoContainer { media.isPlayable = false }
    guard looksInside, reference.movieBlob == nil else { return .found(media) }
    return kind == .image
      ? await image(head, media, request: request, server: read.server)
      : await video(head, media, request: request, server: read.server)
  }

  private static func urlRequest(for read: Read) -> URLRequest? {
    var request: URLRequest?
    var tag = read.known?.entityTag
    if let blob = read.reference.movieBlob {
      request = MediaReferenceResolver.originalRequest(server: read.server, hash: blob.hash)
      // A blob never changes, and its tag is its hash: 304 says it's there.
      tag = "\"\(blob.hash)\""
    } else if let target = read.target {
      request = read.server.fileReadRequest(target)
    }
    if let tag { request?.setValue(tag, forHTTPHeaderField: "If-None-Match") }
    request?.timeoutInterval = 20
    request?.cachePolicy = .reloadIgnoringLocalCacheData
    // Two bytes to learn a file is there are worth Low Data Mode; its header isn't.
    request?.allowsConstrainedNetworkAccess = read.existenceOnly
    return request
  }

  private static func headerIsEnough(for kind: AgentFileReference.Kind) -> @Sendable (_ data: Data, _ total: Int64?) -> Bool {
    if kind == .image { return { data, _ in AgentImageHeader.size(of: data) != nil } }
    return { data, total in
      switch MP4HeaderParser.parse(chunks: [.init(offset: 0, data: data)], totalSize: total.map { UInt64($0) }) {
      // Past what this read will ever hold: no use reading on.
      case let .needRange(offset, _): offset >= UInt64(MP4HeaderParser.maxProbeBytes)
      default: true
      }
    }
  }

  /// The same file from `range` on, for what the first read didn't reach. Nil
  /// when it changed meanwhile or couldn't be read.
  private static func more(_ range: Range<UInt64>, of head: MediaHead, request: URLRequest, server: OpenCodeServer) async -> Data? {
    var request = request
    request.setValue(nil, forHTTPHeaderField: "If-None-Match")
    if let tag = head.probe.entityTag { request.setValue(tag, forHTTPHeaderField: "If-Range") }
    let result = await MediaHead.load(request, server: server, range: range, limit: range.count, isEnough: { _, _ in false })
    guard case let .answered(more) = result, more.probe.supportsRanges, more.probe.entityTag == head.probe.entityTag else { return nil }
    return more.data
  }

  private static func image(_ head: MediaHead, _ media: ResolvedMedia, request: URLRequest, server: OpenCodeServer) async -> Answer {
    var media = media
    var data = head.data
    var isWhole = head.isWhole
    media.pixelSize = AgentImageHeader.size(of: data, final: isWhole)
    if media.pixelSize == nil, !isWhole, head.probe.supportsRanges, data.count < imageHeaderBytes,
       let rest = await more(UInt64(data.count)..<UInt64(imageHeaderBytes), of: head, request: request, server: server) {
      data.append(rest)
      isWhole = head.probe.size == Int64(data.count)
      media.pixelSize = AgentImageHeader.size(of: data, final: isWhole)
    }
    guard let size = media.pixelSize else {
      // All of it was read and it's no picture. With more to come (a TIFF
      // keeps its header at the end), reading the pixels decides.
      return isWhole ? .unready(tag: media.entityTag) : .found(media)
    }
    media.isOverDecodeLimit = !ImageDownsampling.isSafeToDecode(size: size, type: AgentImageHeader.typeIdentifier(of: data))
    return .found(media)
  }

  private static func video(_ head: MediaHead, _ media: ResolvedMedia, request: URLRequest, server: OpenCodeServer) async -> Answer {
    struct Interrupted: Error {}
    var media = media
    let total = head.probe.size ?? (head.isWhole ? Int64(head.data.count) : nil)
    let supportsRanges = head.probe.supportsRanges
    let result: MP4HeaderParser.Result
    do {
      result = try await MP4HeaderParser.probe(initial: head.data, totalSize: total.map { UInt64($0) }) { offset, length in
        guard supportsRanges else { return nil }
        guard let data = await more(offset..<(offset + UInt64(length)), of: head, request: request, server: server) else { throw Interrupted() }
        return data
      }
    } catch {
      return .unavailable(canRetry: true)
    }
    switch result {
    case let .parsed(header):
      media.pixelSize = header.size
      media.duration = header.duration
      media.isPlayable = header.isPlayable
      return .found(media)
    case .incomplete, .notISOBMFF: return .unready(tag: media.entityTag)
    case .needsAVFoundation, .needRange: return .found(media)
    }
  }
}

/// A file's status, length and first bytes from one read.
nonisolated struct MediaHead: Equatable, Sendable {
  var probe: AgentFileProbe
  var data: Data
  /// `data` is the whole file.
  var isWhole: Bool

  enum Result: Equatable, Sendable {
    case answered(MediaHead)
    /// 304: what was known still holds.
    case unchanged
    case missing
    case empty(tag: String?)
    case failed(canRetry: Bool)
    case constrained
  }

  /// Reads `range` of `request`'s file. When the server sends all of it
  /// instead, at most `limit` bytes are kept, or fewer once `isEnough`.
  static func load(
    _ request: URLRequest, server: OpenCodeServer, range: Range<UInt64>, limit: Int,
    isEnough: @escaping @Sendable (_ data: Data, _ total: Int64?) -> Bool
  ) async -> Result {
    @Dependency(\.openCodeTransport) var sessions
    var request = request
    request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
    let route = await MediaRoute(request, server: server)
    let reader = MediaHeadReader(limit: limit, isEnough: isEnough)
    do {
      let result = try await route.run {
        try await reader.gate.run(sessions.media.dataTask(with: route.request), delegate: reader)
      }
      // A 404 without the server's own error came from something else at its address.
      if reader.isFromElsewhere { route.failed(.interrupted) } else { route.answered() }
      return result
    } catch {
      if TransportFailure.isConstrainedNetworkRefusal(error) { return .constrained }
      if !Task.isCancelled {
        route.failed(error)
        AppLog.network.notice("File check: no answer (\(OpenCodeClient.logDescription(error)))")
      }
      return .failed(canRetry: true)
    }
  }
}

private nonisolated final class MediaHeadReader: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var probe: AgentFileProbe?
    var status = 0
    var data = Data()
    var isFromElsewhere = false
  }

  let gate = CancellableTaskGate<MediaHead.Result>()
  private let state = Mutex(State())
  private let limit: Int
  private let isEnough: @Sendable (Data, Int64?) -> Bool

  init(limit: Int, isEnough: @escaping @Sendable (Data, Int64?) -> Bool) {
    self.limit = limit
    self.isEnough = isEnough
  }

  var isFromElsewhere: Bool { state.withLock { $0.isFromElsewhere } }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      return gate.finish(.success(.failed(canRetry: true)))
    }
    let probe = AgentFileProbe(response: http)
    state.withLock {
      $0.probe = probe
      $0.status = http.statusCode
    }
    let result: MediaHead.Result? = switch http.statusCode {
    case 304: .unchanged
    // Its body says what's missing: the file, or the server.
    case 404: nil
    case 416: probe.size == 0 ? .empty(tag: probe.entityTag) : .failed(canRetry: true)
    case 206 where probe.size == 0, 200 where probe.size == 0: .empty(tag: probe.entityTag)
    case 206: nil
    // The whole file is coming: with no need to look inside, it's enough that it's there.
    case 200..<300: limit == 0 ? .answered(MediaHead(probe: probe, data: Data(), isWhole: false)) : nil
    case 408, 429, 500...: .failed(canRetry: true)
    default: .failed(canRetry: false)
    }
    completionHandler(result == nil ? .allow : .cancel)
    if let result {
      if case .failed = result { AppLog.network.notice("File check: HTTP \(http.statusCode)") }
      gate.finish(.success(result))
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let (state, isFull) = state.withLock { state -> (State, Bool) in
      let limit = state.status == 404 ? AgentFileError.maxErrorBodyBytes : state.status == 206 ? Int.max : self.limit
      state.data.append(data.prefix(limit - state.data.count))
      return (state, state.data.count >= limit)
    }
    if state.status == 404 {
      if isFull { finishNotFound() }
    } else if state.status != 206, let probe = state.probe, isFull || isEnough(state.data, probe.size) {
      let isWhole = probe.size == Int64(state.data.count)
      gate.finish(.success(.answered(MediaHead(probe: probe, data: state.data, isWhole: isWhole))))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let state = state.withLock { $0 }
    if state.status == 404 { return finishNotFound() }
    if let error { return gate.finish(.failure(error)) }
    guard let probe = state.probe else { return gate.finish(.success(.failed(canRetry: true))) }
    guard !state.data.isEmpty else { return gate.finish(.success(.empty(tag: probe.entityTag))) }
    let isWhole = state.status != 206 || probe.size == Int64(state.data.count)
    gate.finish(.success(.answered(MediaHead(probe: probe, data: state.data, isWhole: isWhole))))
  }

  private func finishNotFound() {
    let isAuthoritative = state.withLock { state -> Bool in
      let isAuthoritative = AgentFileError.isAuthoritativeNotFound(status: 404, body: state.data)
      state.isFromElsewhere = !isAuthoritative
      return isAuthoritative
    }
    if !isAuthoritative { AppLog.network.notice("File check: HTTP 404 without the server’s own error") }
    gate.finish(.success(isAuthoritative ? .missing : .failed(canRetry: true)))
  }
}
