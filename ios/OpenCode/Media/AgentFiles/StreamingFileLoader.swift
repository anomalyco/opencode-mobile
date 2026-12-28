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
  var isCancelled: Bool { get }
  func describe(contentType: String?, length: Int64?)
  func respond(with data: Data)
  func finish(_ error: (any Error)?)
}

nonisolated extension AVAssetResourceLoadingRequest: StreamingRequest {
  var wantedBytes: StreamingFileLoader.WantedBytes? {
    dataRequest.map { .init(offset: $0.requestedOffset, length: $0.requestedLength, toEnd: $0.requestsAllDataToEndOfResource) }
  }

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

/// Streams a file to AVPlayer through authenticated range requests. AVPlayer
/// can't attach the server password itself, so the asset uses a private
/// scheme and this delegate fetches each byte range it asks for.
///
/// A long range is read 2 MB at a time, one after another, so a large file on
/// a fast network never piles up in memory ahead of the player. Every read
/// after the first names the version it continues: a file overwritten while it
/// plays fails cleanly instead of splicing two together.
nonisolated final class StreamingFileLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
  static let scheme = "opencode-stream"
  /// A long range is read this much at a time…
  static let windowBytes: Int64 = 2 * 1024 * 1024
  /// …and one up to this long is read whole.
  static let wholeReadBytes: Int64 = 4 * 1024 * 1024
  /// Waits before a dropped read goes again, from where it stopped.
  static let retryDelays: [DispatchTimeInterval] = [.milliseconds(150), .milliseconds(400)]

  /// One pool for every player, so a seek reuses a connection.
  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpMaximumConnectionsPerHost = 6
    return URLSession(configuration: configuration)
  }()

  struct WantedBytes: Equatable, Sendable {
    var offset: Int64
    var length: Int
    var toEnd: Bool
  }

  /// One range AVFoundation asked for, read in windows. Touched only on `queue`.
  private final class Load: @unchecked Sendable {
    let request: any StreamingRequest
    /// The next byte to read.
    var offset: Int64
    /// Where the range stops; nil at the end of the file.
    let end: Int64?
    let isChunked: Bool
    /// Asked for length and type alone: its bytes aren't handed over.
    let isInfoOnly: Bool
    var window: ClosedRange<Int64> = 0...0
    var task: URLSessionDataTask?
    var route: MediaRoute?
    var sentIfRange = false
    var retries = 0
    var isDone = false

    init(_ request: any StreamingRequest) {
      self.request = request
      let wanted = request.wantedBytes ?? WantedBytes(offset: 0, length: 2, toEnd: false)
      isInfoOnly = request.wantedBytes == nil
      offset = wanted.offset
      let isOpenEnded = wanted.toEnd || wanted.length <= 0
      end = isOpenEnded ? nil : wanted.offset + Int64(wanted.length)
      isChunked = isOpenEnded || Int64(wanted.length) > StreamingFileLoader.wholeReadBytes
    }
  }

  private let request: URLRequest
  private let server: OpenCodeServer?
  private let link: ServerLinkClient
  private let contentType: String?
  private let lastError = Mutex<AgentFileError?>(nil)
  private let queue = DispatchQueue(label: "ai.opencode.streaming-file-loader")

  var failureError: AgentFileError? { lastError.withLock { $0 } }

  // Touched only on `queue`.
  private var loads: [ObjectIdentifier: Load] = [:]
  private var loadsByTask: [Int: Load] = [:]
  private var entityTag: String?
  private var totalLength: Int64?
  /// The player has bytes of this version: another can't follow them.
  private var hasDelivered = false
  /// Off once a server answers it with the whole of an unchanged file.
  private var sendsIfRange = true
  private var isInvalidated = false

  /// `entityTag` and `totalLength` are what an earlier read of the file learned.
  init(
    request: URLRequest, server: OpenCodeServer? = nil, mime: String?, fileName: String,
    entityTag: String? = nil, totalLength: Int64? = nil
  ) {
    @Dependency(\.serverLink) var link
    self.link = link
    self.request = AgentFileLoader.authorizedRequest(request, server: server)
    self.server = server
    self.entityTag = entityTag
    self.totalLength = totalLength.flatMap { $0 > 0 ? $0 : nil }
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

  /// Stops every read; a task under way is what keeps this alive.
  func invalidate() {
    queue.async { [self] in
      isInvalidated = true
      for load in Array(loads.values) {
        drop(load)
        load.request.finish(URLError(.cancelled))
      }
    }
  }

  /// The Range header for one AVFoundation request.
  static func rangeHeader(offset: Int64, length: Int, toEnd: Bool) -> String {
    if toEnd || length <= 0 { return "bytes=\(offset)-" }
    return "bytes=\(offset)-\(offset + Int64(length) - 1)"
  }

  /// The next bytes to read, or nil once there are none: `end` is where the
  /// range stops (nil at the file's end), `total` the file's length if known.
  static func window(offset: Int64, end: Int64?, total: Int64?, isChunked: Bool) -> ClosedRange<Int64>? {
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
    if let load = loads[ObjectIdentifier(loadingRequest)] { drop(load) }
  }

  /// Serves `request`, as AVFoundation's own arrive.
  func serve(_ request: any StreamingRequest) {
    let load = Load(request)
    queue.async { self.begin(load) }
  }

  // MARK: One range, window by window

  private func begin(_ load: Load) {
    guard !isInvalidated else { return load.request.finish(URLError(.cancelled)) }
    loads[ObjectIdentifier(load.request)] = load
    readNext(load)
  }

  private func readNext(_ load: Load) {
    guard isWanted(load) else { return }
    guard let window = Self.window(offset: load.offset, end: load.end, total: totalLength, isChunked: load.isChunked) else {
      return finish(load)
    }
    load.window = window
    // The address is chosen for each read: a phone that left home mid-film
    // goes on at the server's other one.
    Task { [weak self, request, server, link] in
      let route = await MediaRoute(request, server: server, link: link)
      guard let self else { return }
      queue.async { self.send(load, route) }
    }
  }

  private func send(_ load: Load, _ route: MediaRoute) {
    guard isWanted(load) else { return }
    var ranged = route.request
    ranged.setValue("bytes=\(load.window.lowerBound)-\(load.window.upperBound)", forHTTPHeaderField: "Range")
    let tag = sendsIfRange ? entityTag : nil
    if let tag { ranged.setValue(tag, forHTTPHeaderField: "If-Range") }
    let task = Self.session.dataTask(with: ranged)
    task.delegate = self
    load.route = route
    load.sentIfRange = tag != nil
    load.task = task
    loadsByTask[task.taskIdentifier] = load
    task.resume()
  }

  private func isWanted(_ load: Load) -> Bool {
    guard !load.isDone else { return false }
    guard !load.request.isCancelled else {
      drop(load)
      return false
    }
    return true
  }

  private func stopTask(_ load: Load) {
    guard let task = load.task else { return }
    load.task = nil
    loadsByTask[task.taskIdentifier] = nil
    task.cancel()
  }

  private func drop(_ load: Load) {
    load.isDone = true
    stopTask(load)
    loads[ObjectIdentifier(load.request)] = nil
  }

  private func finish(_ load: Load, error: (any Error)? = nil) {
    guard !load.isDone else { return }
    drop(load)
    load.request.finish(error)
  }

  private func retry(_ load: Load, after error: any Error) {
    stopTask(load)
    guard load.retries < Self.retryDelays.count else {
      if let failure = error as? AgentFileError { lastError.withLock { $0 = failure } }
      AppLog.network.notice("File stream failed after \(load.retries) retries: \(OpenCodeClient.logDescription(error))")
      return finish(load, error: error)
    }
    let delay = Self.retryDelays[load.retries]
    load.retries += 1
    queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.readNext(load) }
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
    guard let load = loadsByTask[task], isWanted(load) else { return .cancel }
    guard let http = response as? HTTPURLResponse else {
      retry(load, after: URLError(.badServerResponse))
      return .cancel
    }
    let tag = http.value(forHTTPHeaderField: "ETag")
    switch Self.verdict(
      status: http.statusCode, responseTag: tag, knownTag: entityTag, sentIfRange: load.sentIfRange, hasDelivered: hasDelivered
    ) {
    case .accept:
      let probe = AgentFileProbe(response: http)
      // Without tags, a new length is what tells another file.
      if let size = probe.size, let totalLength, size != totalLength, hasDelivered { return stopChanged(load) }
      if let size = probe.size { totalLength = size }
      if let tag { entityTag = tag }
      load.route?.answered(at: http.url)
      load.request.describe(contentType: contentType, length: totalLength)
      return .allow
    case let .readAgain(keepsTag):
      stopTask(load)
      if keepsTag {
        sendsIfRange = false
      } else {
        entityTag = nil
        totalLength = nil
      }
      readNext(load)
      return .cancel
    case .changed:
      return stopChanged(load)
    case let .retry(error):
      retry(load, after: error)
      return .cancel
    case let .reject(error):
      lastError.withLock { $0 = error }
      AppLog.network.notice("File stream range rejected: status=\(http.statusCode)")
      finish(load, error: error)
      return .cancel
    }
  }

  private func stopChanged(_ load: Load) -> URLSession.ResponseDisposition {
    let error = AgentFileError.network(AgentFileError.playbackFailedMessage)
    lastError.withLock { $0 = error }
    AppLog.network.notice("File stream stopped: the file changed while it played")
    finish(load, error: error)
    return .cancel
  }

  private func received(_ data: Data, task: Int) {
    guard let load = loadsByTask[task], isWanted(load), !load.isInfoOnly else { return }
    let room = load.window.upperBound + 1 - load.offset
    let data = Int64(data.count) > room ? data.prefix(Int(room)) : data
    guard !data.isEmpty else { return }
    load.offset += Int64(data.count)
    load.retries = 0
    hasDelivered = true
    load.request.respond(with: data)
  }

  private func completed(task: Int, error: (any Error)?) {
    guard let load = loadsByTask[task] else { return }
    load.task = nil
    loadsByTask[task] = nil
    guard isWanted(load) else { return }
    if let error {
      load.route?.failed(error)
      return retry(load, after: error)
    }
    if load.isInfoOnly { return finish(load) }
    if load.offset > load.window.upperBound { return readNext(load) }
    // It ended early. With no length to go by, that was the end of the file.
    if totalLength == nil, load.offset > load.window.lowerBound { return finish(load) }
    retry(load, after: URLError(.networkConnectionLost))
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
