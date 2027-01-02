import Dependencies
import Foundation
import ImageIO
import Synchronization
import UIKit

/// The pixel size an image will show at, read from its first bytes: PNG,
/// JPEG, HEIC, GIF and WebP headers through ImageIO's incremental source,
/// with EXIF orientation applied, so a preview can hold its final shape
/// before its pixels arrive.
nonisolated enum AgentImageHeader {
  static func size(of data: Data, final: Bool = false) -> CGSize? {
    guard !data.isEmpty else { return nil }
    let source = CGImageSourceCreateIncremental(nil)
    CGImageSourceUpdateData(source, data as CFData, final)
    return size(of: source) ?? pngSize(data) ?? jpegSize(data)
  }

  static func size(of source: CGImageSource) -> CGSize? {
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          width > 0, height > 0
    else { return nil }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    // 5–8 are the quarter turns: the picture shows rotated.
    return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
  }

  /// The format its first bytes name, as a uniform type identifier; nil for
  /// one not listed here, which may still be an image.
  static func typeIdentifier(of data: Data) -> String? {
    let bytes = [UInt8](data.prefix(12))
    if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "public.png" }
    if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "public.jpeg" }
    if bytes.starts(with: Array("GIF8".utf8)) { return "com.compuserve.gif" }
    if bytes.starts(with: Array("BM".utf8)) { return "com.microsoft.bmp" }
    if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return "public.tiff" }
    if bytes.starts(with: Array("RIFF".utf8)), bytes.dropFirst(8).elementsEqual("WEBP".utf8) { return "org.webmproject.webp" }
    return nil
  }

  /// `IHDR` follows the 8-byte signature: width and height, big-endian.
  static func pngSize(_ data: Data) -> CGSize? {
    let bytes = [UInt8](data.prefix(24))
    guard bytes.count == 24, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
          bytes[12...15] == [0x49, 0x48, 0x44, 0x52] else { return nil }
    func word(_ at: Int) -> Int { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
    let width = word(16), height = word(20)
    return width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
  }

  /// The first start-of-frame marker's height and width. Orientation is left
  /// to ImageIO; this only answers when it couldn't.
  static func jpegSize(_ data: Data) -> CGSize? {
    let bytes = [UInt8](data.prefix(256 * 1024))
    guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
    var index = 2
    while index + 9 < bytes.count {
      guard bytes[index] == 0xFF else { return nil }
      let marker = bytes[index + 1]
      if marker == 0xFF { index += 1; continue }
      let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
      // Baseline, extended, progressive and lossless frames; not DHT (C4), JPG (C8) or DAC (CC).
      if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
        let height = Int(bytes[index + 5]) << 8 | Int(bytes[index + 6])
        let width = Int(bytes[index + 7]) << 8 | Int(bytes[index + 8])
        return width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
      }
      guard length >= 2 else { return nil }
      index += 2 + length
    }
    return nil
  }
}

/// What a read answered: the file, or that the copy already shown is current.
nonisolated enum AgentImageResponse: Equatable, Sendable {
  case file(Data, AgentImageValidators)
  case notModified
}

/// The server's validators for a file, sent back to recheck it cheaply.
nonisolated struct AgentImageValidators: Equatable, Sendable {
  var entityTag: String?
  var lastModified: String?

  var isEmpty: Bool { entityTag == nil && lastModified == nil }

  func apply(to request: inout URLRequest) {
    if let entityTag { request.setValue(entityTag, forHTTPHeaderField: "If-None-Match") }
    if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
  }
}

/// Where a remote image may be read from, the first address and every one it
/// redirects to. Private addresses are fine (previews are served on a
/// tailnet); a link that pairs a server, or carries a password, isn't.
nonisolated enum RemoteImagePolicy {
  static let maxRedirects = 3

  static func allows(_ url: URL) -> Bool {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
          ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
          components.host?.isEmpty == false, components.user == nil, components.password == nil
    else { return false }
    return !OpenCodePairingLink.shouldHandleOpenURL(url)
  }
}

/// One image's read: its size as soon as the header arrives, then the bytes.
/// One request, so the shape is known about as early as the first byte. Server
/// reads reuse the shared rotating media pool (ephemeral, no URL cache, reload
/// ignoring local cache, 20 s timeout), so nothing is kept on disk and a render
/// overwritten in place is never served stale.
///
/// A read from the OpenCode server and one from the web answer differently:
/// only the server's own error means a file is missing there, while any 404 or
/// 410 on the web does (`isExternal`).
nonisolated final class AgentImageDownload: NSObject, URLSessionDataDelegate, Sendable {
  enum Failure: Error, Equatable {
    case notFound
    /// There, with nothing in it: still being written, or never was.
    case empty
    case tooLarge
    case notImage
    /// Low Data Mode refused an automatic prefetch (`allowsConstrainedNetworkAccess = false`);
    /// not retried automatically, and shown as Tap to load until the person asks for it.
    case constrained
    /// The network, or the server, failed this time: worth another try.
    case failed
  }

  /// For images on the web: no cookies either, sent or kept.
  static let externalSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    P2pURLProtocol.install(on: configuration)
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = 20
    return URLSession(configuration: configuration)
  }()

  /// How much of a growing read is searched for the header. PNG, GIF, WebP and
  /// JPEG headers are all within this; past it the shape comes from the
  /// finished file, so the buffer is never copied out again.
  static let headerInspectionBytes = 256 * 1024

  private struct State {
    var data = Data()
    var sizeKnown = false
    var validators = AgentImageValidators()
    var redirects = 0
    /// A 404 from the server: `data` is its body, which says what's missing.
    var isNotFound = false
    /// What went wrong on the way, for the server's address.
    var transport: TransportFailure?
  }

  private let state = Mutex(State())
  private let gate = CancellableTaskGate<AgentImageResponse>()
  private let maxBytes: Int
  private let requiresImageContentType: Bool
  private let isExternal: Bool
  private let onSize: @Sendable (CGSize) -> Void
  private let onHeaders: (@Sendable (AgentImageValidators, Int64?) -> Void)?

  init(
    maxBytes: Int,
    requiresImageContentType: Bool = false,
    isExternal: Bool = false,
    onSize: @escaping @Sendable (CGSize) -> Void,
    onHeaders: (@Sendable (AgentImageValidators, Int64?) -> Void)? = nil
  ) {
    self.maxBytes = maxBytes
    self.requiresImageContentType = requiresImageContentType
    self.isExternal = isExternal
    self.onSize = onSize
    self.onHeaders = onHeaders
  }

  /// The whole file, after `onSize` has heard its shape (when the header
  /// could be read before the end), or `.notModified` for `validators`.
  /// `onHeaders` hears first, as soon as the file is known to be there: its
  /// validators, and its length when the server says. With `server`, the read
  /// goes to whichever of its addresses answers now; a link change retries once
  /// at once on the new route instead of waiting for the caller's backoff.
  static func load(
    _ request: URLRequest,
    validators: AgentImageValidators?,
    maxBytes: Int,
    requiresImageContentType: Bool = false,
    isExternal: Bool = false,
    server: OpenCodeServer? = nil,
    session: URLSession? = nil,
    onSize: @escaping @Sendable (CGSize) -> Void,
    onHeaders: (@Sendable (AgentImageValidators, Int64?) -> Void)? = nil
  ) async throws -> AgentImageResponse {
    try Task.checkCancellation()
    @Dependency(\.openCodeTransport) var transport
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = min(request.timeoutInterval, 20)
    validators?.apply(to: &request)
    func makeDownload() -> AgentImageDownload {
      AgentImageDownload(
        maxBytes: maxBytes, requiresImageContentType: requiresImageContentType, isExternal: isExternal,
        onSize: onSize, onHeaders: onHeaders
      )
    }
    if isExternal {
      guard let url = request.url, RemoteImagePolicy.allows(url) else { throw Failure.notImage }
      request.httpShouldHandleCookies = false
      let download = makeDownload()
      return try await download.gate.run((session ?? externalSession).dataTask(with: request), delegate: download)
    }
    var route = await MediaRoute(request, server: server)
    for attempt in 0..<2 {
      let download = makeDownload()
      let current = route
      do {
        let response = try await current.run {
          let active = session ?? transport.media
          return try await download.gate.run(active.dataTask(with: current.request), delegate: download)
        }
        current.answered()
        return response
      } catch is OpenCodeClient.LinkChanged {
        guard attempt == 0 else { throw Failure.failed }
        route = await MediaRoute(request, server: server)
      } catch {
        current.failed(download.state.withLock { $0.transport })
        throw error
      }
    }
    throw Failure.failed
  }

  func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<AgentImageResponse, any Error>) {
    gate.start(task, delegate: self, continuation: continuation)
  }

  func finish(_ result: Result<AgentImageResponse, any Error>) {
    gate.finish(result)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 200
    if status == 304 {
      completionHandler(.cancel)
      finish(.success(.notModified))
    } else if status == 404, !isExternal, !requiresImageContentType {
      // The body says whether the file is missing or something else answered.
      state.withLock { $0.isNotFound = true }
      completionHandler(.allow)
    } else if status == 404 || (status == 410 && isExternal) {
      completionHandler(.cancel)
      finish(.failure(Failure.notFound))
    } else if status == 416 {
      completionHandler(.cancel)
      finish(.failure(Self.isEmpty(http) ? Failure.empty : Failure.failed))
    } else if !(200..<300).contains(status) {
      completionHandler(.cancel)
      finish(.failure(Failure.failed))
    } else if (requiresImageContentType && !Self.isImageResponse(response)) || (isExternal && Self.isOtherContent(response)) {
      completionHandler(.cancel)
      finish(.failure(Failure.notImage))
    } else if Self.isEmpty(http) {
      completionHandler(.cancel)
      finish(.failure(Failure.empty))
    } else if response.expectedContentLength > Int64(maxBytes) {
      completionHandler(.cancel)
      finish(.failure(Failure.tooLarge))
    } else {
      let validators = AgentImageValidators(
        entityTag: http?.value(forHTTPHeaderField: "ETag"),
        lastModified: http?.value(forHTTPHeaderField: "Last-Modified")
      )
      state.withLock { $0.validators = validators }
      onHeaders?(validators, response.expectedContentLength >= 0 ? response.expectedContentLength : nil)
      completionHandler(.allow)
    }
  }

  /// A file with nothing in it: `bytes */0`, or a length of 0. A partial
  /// answer's length is its own part's, never the file's.
  static func isEmpty(_ response: HTTPURLResponse?) -> Bool {
    guard let response else { return false }
    switch response.statusCode {
    case 206, 416:
      return response.value(forHTTPHeaderField: "Content-Range").flatMap(AgentFileProbe.totalLength(contentRange:)) == 0
    default:
      return response.expectedContentLength == 0
    }
  }

  /// A page, or anything else that says it isn't an image. Storage that calls
  /// every file a stream of bytes is given the benefit of the doubt.
  static func isOtherContent(_ response: URLResponse) -> Bool {
    guard let mime = response.mimeType?.lowercased(), !mime.isEmpty else { return false }
    return !mime.hasPrefix("image/") && !["application/octet-stream", "binary/octet-stream"].contains(mime)
  }

  static func isImageResponse(_ response: URLResponse) -> Bool {
    guard let mime = response.mimeType?.lowercased() else { return false }
    return mime.hasPrefix("image/") && mime.count > "image/".count
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    guard isExternal else { return completionHandler(requiresImageContentType ? nil : request) }
    let redirects = state.withLock { state -> Int in
      state.redirects += 1
      return state.redirects
    }
    // Each hop meets the same rules as the address the reply named.
    let isAllowed = redirects <= RemoteImagePolicy.maxRedirects && request.url.map(RemoteImagePolicy.allows) == true
    if !isAllowed { finish(.failure(Failure.notImage)) }
    completionHandler(isAllowed ? request : nil)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let isErrorBody = state.withLock { state -> Bool in
      guard state.isNotFound else { return false }
      state.data.append(data.prefix(max(0, AgentFileError.maxErrorBodyBytes - state.data.count)))
      return true
    }
    if isErrorBody {
      if state.withLock({ $0.data.count >= AgentFileError.maxErrorBodyBytes }) { finishNotFound() }
      return
    }
    let (size, oversized) = state.withLock { state -> (CGSize?, Bool) in
      state.data.append(data)
      guard state.data.count <= maxBytes else { return (nil, true) }
      guard !state.sizeKnown else { return (nil, false) }
      // Only the first bytes are inspected, so a long read doesn't copy the
      // whole buffer out of the lock on every chunk. A header past this point
      // is read from the finished file instead.
      let size = AgentImageHeader.size(of: state.data.prefix(Self.headerInspectionBytes))
      if size != nil { state.sizeKnown = true }
      return (size, false)
    }
    if oversized {
      finish(.failure(Failure.tooLarge))
      return
    }
    if let size { onSize(size) }
  }

  /// The server's own error means the file is gone. Without it, whatever
  /// answered at this address isn't the server.
  private func finishNotFound() {
    let isAuthoritative = state.withLock { state -> Bool in
      let isAuthoritative = AgentFileError.isAuthoritativeNotFound(status: 404, body: state.data)
      if !isAuthoritative { state.transport = .interrupted }
      return isAuthoritative
    }
    finish(.failure(isAuthoritative ? Failure.notFound : Failure.failed))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if state.withLock({ $0.isNotFound }) { return finishNotFound() }
    if let error {
      state.withLock { $0.transport = TransportFailure(error) }
      if TransportFailure.isConstrainedNetworkRefusal(error) {
        finish(.failure(Failure.constrained))
      } else {
        finish(.failure(Failure.failed))
      }
      return
    }
    let (data, validators) = state.withLock { ($0.data, $0.validators) }
    finish(data.isEmpty ? .failure(Failure.empty) : .success(.file(data, validators)))
  }
}

/// What a header probe found.
nonisolated enum AgentImageProbeResult: Equatable, Sendable {
  case size(CGSize, entityTag: String?)
  /// The shape remembered for this ETag still holds.
  case notModified
  /// The server said so itself: any other 404 is `unknown`.
  case notFound
  /// The first bytes didn't say (an unusual header, a server error, the network).
  case unknown
}

/// A header-only read: the first bytes of an image (`Range`, which V2's
/// `/api/fs/read` honours; a server that ignores it sends the whole file and
/// the probe stops once it has the header), through the shared rotating media
/// pool. It ends as soon as the shape is known.
nonisolated final class AgentImageProbe: NSObject, URLSessionDataDelegate, Sendable {
  /// Enough for PNG, GIF and WebP headers and a JPEG's EXIF before its frame.
  static let bytes = 128 * 1024

  private struct State {
    var data = Data()
    var entityTag: String?
    var isNotFound = false
    var transport: TransportFailure?
  }

  private let state = Mutex(State())
  private let gate = CancellableTaskGate<AgentImageProbeResult>()

  /// The image's shape from its first bytes; `entityTag`, when given, asks
  /// the server to answer 304 if the file hasn't changed. A file with nothing
  /// in it throws `AgentImageDownload.Failure.empty`, as reading it does. A
  /// link change retries once at once on the new route.
  static func load(_ request: URLRequest, entityTag: String?, server: OpenCodeServer? = nil) async throws -> AgentImageProbeResult {
    try Task.checkCancellation()
    @Dependency(\.openCodeTransport) var transport
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = min(request.timeoutInterval, 20)
    request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
    if let entityTag { request.setValue(entityTag, forHTTPHeaderField: "If-None-Match") }
    var route = await MediaRoute(request, server: server)
    for attempt in 0..<2 {
      let probe = AgentImageProbe()
      let current = route
      let result: AgentImageProbeResult
      do {
        result = try await current.run {
          try await probe.gate.run(transport.media.dataTask(with: current.request), delegate: probe)
        }
      } catch is OpenCodeClient.LinkChanged {
        guard attempt == 0 else { return .unknown }
        route = await MediaRoute(request, server: server)
        continue
      } catch {
        throw error
      }
      let transportFailure = probe.state.withLock { $0.transport }
      if transportFailure == nil { current.answered() } else { current.failed(transportFailure) }
      return result
    }
    return .unknown
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    switch http?.statusCode ?? 200 {
    case 304:
      completionHandler(.cancel)
      gate.finish(.success(.notModified))
    case 404:
      state.withLock { $0.isNotFound = true }
      completionHandler(.allow)
    case 200..<300, 416:
      guard !AgentImageDownload.isEmpty(http) else {
        completionHandler(.cancel)
        return gate.finish(.failure(AgentImageDownload.Failure.empty))
      }
      guard http?.statusCode != 416 else {
        completionHandler(.cancel)
        return gate.finish(.success(.unknown))
      }
      state.withLock { $0.entityTag = http?.value(forHTTPHeaderField: "ETag") }
      completionHandler(.allow)
    default:
      completionHandler(.cancel)
      gate.finish(.success(.unknown))
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let (buffer, tag, isErrorBody) = state.withLock { state -> (Data, String?, Bool) in
      state.data.append(data)
      return (state.data, state.entityTag, state.isNotFound)
    }
    if isErrorBody {
      if buffer.count >= AgentFileError.maxErrorBodyBytes { finishNotFound() }
      return
    }
    if let size = AgentImageHeader.size(of: buffer) {
      gate.finish(.success(.size(size, entityTag: tag)))
    } else if buffer.count >= Self.bytes {
      gate.finish(.success(AgentImageHeader.size(of: buffer, final: true).map { .size($0, entityTag: tag) } ?? .unknown))
    }
  }

  private func finishNotFound() {
    let isAuthoritative = state.withLock { state -> Bool in
      let isAuthoritative = AgentFileError.isAuthoritativeNotFound(
        status: 404, body: state.data.prefix(AgentFileError.maxErrorBodyBytes)
      )
      if !isAuthoritative { state.transport = .interrupted }
      return isAuthoritative
    }
    gate.finish(.success(isAuthoritative ? .notFound : .unknown))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if state.withLock({ $0.isNotFound }) { return finishNotFound() }
    if let error { state.withLock { $0.transport = TransportFailure(error) } }
    let (buffer, tag) = state.withLock { ($0.data, $0.entityTag) }
    if error == nil, buffer.isEmpty { return gate.finish(.failure(AgentImageDownload.Failure.empty)) }
    guard error == nil, let size = AgentImageHeader.size(of: buffer, final: true) else { return gate.finish(.success(.unknown)) }
    gate.finish(.success(.size(size, entityTag: tag)))
  }
}
