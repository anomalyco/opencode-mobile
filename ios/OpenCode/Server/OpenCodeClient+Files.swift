import ComposableArchitecture
import Foundation
import UIKit

nonisolated extension OpenCodeClient {
  // MARK: Markdown images

  /// A Markdown image's name in caches and in the media IDs its page and
  /// thumbnail share. Short whatever its source: a `data:` URL goes by its digest.
  static func markdownImageCacheKey(server: OpenCodeServer, directory: String?, source: String) -> String {
    "\(server.persistenceID)|\(directory ?? "")|\(OpenCodeMarkdownBlock.imageSourceKey(source))"
  }

  /// Where the pixels for `key` are kept. A key put together from a whole
  /// `data:` source finds the same ones.
  static func markdownPixelKey(_ key: String) -> String {
    guard let data = key.range(of: "|data:") else { return MarkdownImageLoader.pixelKey(key) }
    let source = String(key[key.index(after: data.lowerBound)...])
    return MarkdownImageLoader.pixelKey(key[...data.lowerBound] + OpenCodeMarkdownBlock.imageSourceKey(source))
  }

  /// The bytes in a `data:image/…;base64,` source.
  static func markdownImageData(_ source: String) -> Data? {
    guard source.hasPrefix("data:image/"), let comma = source.firstIndex(of: ",") else { return nil }
    let encoded = source[source.index(after: comma)...]
    guard source[..<comma].contains(";base64"), encoded.utf8.count <= (MarkdownImageLoader.maxBytes + 2) / 3 * 4,
          let data = Data(base64Encoded: String(encoded)), data.count <= MarkdownImageLoader.maxBytes
    else { return nil }
    return data
  }

  @concurrent
  static func requestMarkdownImage(
    _ server: OpenCodeServer,
    directory: String?,
    source: String,
    fallback: AgentFileReference.Target?
  ) async -> UIImage? {
    @Dependency(\.transcriptImageCache) var cache
    return await requestMarkdownImage(server, directory: directory, source: source, fallback: fallback, cache: cache)
  }

  /// One image's thumbnail, for a full-screen page with none yet. Rows go
  /// through `MarkdownImageLoader`; both keep pixels under the same name.
  @concurrent
  static func requestMarkdownImage(
    _ server: OpenCodeServer,
    directory: String?,
    source: String,
    fallback: AgentFileReference.Target?,
    cache: DecodedImageCache
  ) async -> UIImage? {
    let cacheKey = MarkdownImageLoader.pixelKey(markdownImageCacheKey(server: server, directory: directory, source: source))
    if let cached = cache.image(forKey: cacheKey) { return cached }
    if OpenCodeMarkdownBlock.isImageData(source) {
      return await markdownThumbnail(markdownImageData(source), key: cacheKey, cache: cache)
    }
    @Dependency(\.serverLink) var link
    let initial = link.resolve(server)
    let webURL = MarkdownImageSource.webURL(source)
    if let webURL, !RemoteImagePolicy.allows(webURL) { return nil }
    // The path as the server knows it (`final%20cut.png`, `shot.png?v=2`,
    // `../x.png`), never the text of the link.
    let rawTarget = webURL == nil ? OpenCodeMarkdownBlock.imageFile(source)?.target(in: directory) ?? fallback : nil
    let target: AgentFileReference.Target?
    if let rawTarget, rawTarget.machine == nil, !AgentImagePlan.isInside(rawTarget, directory: directory) {
      let defaultDir = await AgentFileLoader.defaultDirectory(for: server)
      target = rawTarget.anchored(in: directory, defaultDirectory: defaultDir)
    } else {
      target = rawTarget
    }
    func buildRequest(for candidate: OpenCodeServer) -> URLRequest? {
      if let webURL { return URLRequest(url: webURL) }
      return target.flatMap { candidate.fileReadRequest($0) } ?? candidate.imageRequest(for: source, in: directory)
    }
    guard let request = buildRequest(for: initial),
          let requestURL = request.url
    else { return nil }
    let isMachineRead = requestURL.path == OpenCodeServer.machineFileReadPath
    let isServerRead = webURL == nil && (requestURL.path.hasPrefix("/api/fs/read/") || isMachineRead) && initial.matchesOrigin(of: requestURL)
    let contact = server.persistenceID
    @Dependency(\.openCodeTransport) var transport
    let data = try? await NetworkRetry.run(
      idempotency: .idempotent,
      label: isServerRead ? (isMachineRead ? "GET " + OpenCodeServer.machineFileReadPath : "GET /api/fs/read") : "GET image",
      reachable: isServerRead ? { @Sendable in await ServerContact.shared.next(from: contact) } : nil,
      operation: { _ throws(OpenCodeClientError) in
        let route: (epoch: ServerLinkEpoch, target: OpenCodeServer, sentAt: ContinuousClock.Instant)?
        var attemptRequest: URLRequest
        if isServerRead {
          let epoch = link.epoch()
          let target = await link.route(server)
          attemptRequest = buildRequest(for: target) ?? request
          route = (epoch, target, ContinuousClock.now)
        } else {
          attemptRequest = request
          route = nil
        }
        attemptRequest.timeoutInterval = 20
        if !isServerRead {
          // An external image is read anonymously through the uncached web
          // session: never the server's authorized, cache-bearing request pool.
          attemptRequest.cachePolicy = .reloadIgnoringLocalCacheData
          attemptRequest.httpShouldHandleCookies = false
        }
        let attemptURL = attemptRequest.url ?? requestURL
        let observation = NetworkObservation(
          request: attemptRequest,
          diagnosticPath: isServerRead ? (isMachineRead ? OpenCodeServer.machineFileReadPath : "/api/fs/read/<redacted>") : "/external/image",
          sendsCorrelation: isServerRead
        )
        defer { observation.end() }
        do {
          let send: @Sendable () async throws -> (Data, URLResponse) = {
            [attempt = observation.request, delegate = observation.delegate, destination = route?.target] in
            guard let destination else {
              var external = attempt
              external.cachePolicy = .reloadIgnoringLocalCacheData
              external.httpShouldHandleCookies = false
              return try await AgentImageDownload.externalSession.data(for: external, delegate: delegate)
            }
            return try await transport.pools(for: destination).measuredRequest.data(for: attempt, delegate: delegate)
          }
          let (data, response): (Data, URLResponse) = if let route {
            try await untilLinkChanges(since: route.epoch, server: route.target, link: link, send)
          } else {
            try await send()
          }
          observation.received(data, response: response)
          if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw OpenCodeClientError(
              message: "The server returned HTTP \(http.statusCode).",
              statusCode: http.statusCode,
              retryAfter: OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            )
          }
          if isServerRead {
            ServerContact.shared.heard(from: contact, at: attemptURL)
          }
          return data
        } catch let error as OpenCodeClientError {
          throw error
        } catch {
          observation.failed(error)
          let interrupted = isServerRead && error is LinkChanged && !Task.isCancelled
          let failure: TransportFailure? = interrupted
            ? .interrupted
            : (isServerRead ? TransportFailure(error, requestURL: attemptURL, contact: .shared) : TransportFailure(error))
          if let route, let failure {
            if failure == .notSent { link.invalidate(server, route.target.url) }
            else { link.requestFailed(server, route.target.url, route.sentAt) }
          }
          throw failure.map(OpenCodeClientError.unreachable)
            ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        }
      }
    )
    return await markdownThumbnail(data, key: cacheKey, cache: cache)
  }

  /// Decoded off the main actor at the size rows show, and kept with its shape.
  @concurrent
  private static func markdownThumbnail(_ data: Data?, key: String, cache: DecodedImageCache) async -> UIImage? {
    guard let data, data.count <= MarkdownImageLoader.maxBytes else { return nil }
    return await cache.decodeLimiter.withSlot {
      guard let image = ImageDownsampling.thumbnail(data, maxLongEdge: ImageDownsampling.markdownThumbnailLongEdge) else { return nil }
      cache.insertHeaderSize(ImageDownsampling.displayPixelSize(of: data) ?? image.size, forKey: key)
      cache.insert(image, forKey: key)
      return image
    }
  }

  /// The image itself for the full-screen viewer, at most `viewerMaxPixels`,
  /// with its own bytes to save or share. Nil when it can't be read now, or
  /// has too many pixels to unpack.
  @concurrent
  static func requestMarkdownImageOriginal(
    _ server: OpenCodeServer,
    directory: String?,
    source: String,
    fallback: AgentFileReference.Target?
  ) async -> (image: UIImage, data: Data?)? {
    let named = MarkdownImageSource(source, server: server, directory: directory)
    let data: Data?
    switch named.origin {
    case .data:
      data = markdownImageData(source)
    case let .web(url):
      data = await webImageData(url)
    case .file:
      // A bare name may have been found in another folder.
      let file = await MarkdownImageLoader.current.resolvedFile(for: named)
      guard let target = file?.target(in: directory) ?? fallback,
            let pair = await AgentFileLoader.readRequests(for: target, in: directory, server: server) else { return nil }
      data = await originalFileData(pair, server: server, target: target, name: file?.name ?? target.relativePath)
    case .unreadable:
      data = nil
    }
    guard let data, !Task.isCancelled, let image = ImageDownsampling.viewerImage(data: data) else { return nil }
    return (image, data)
  }

  /// A web image's own bytes, over the session that keeps nothing.
  static func webImageData(_ url: URL) async -> Data? {
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    guard case let .file(data, _)? = try? await AgentImageDownload.load(
      request, validators: nil, maxBytes: MarkdownImageLoader.maxBytes, isExternal: true, onSize: { _ in }
    ) else { return nil }
    return data
  }

  /// Through the copy the file viewer keeps on disk, checked with the server;
  /// that copy alone when the server can't be reached.
  private static func originalFileData(
    _ pair: AgentFileLoader.ReadRequests, server: OpenCodeServer, target: AgentFileReference.Target, name: String
  ) async -> Data? {
    let copy = AgentFileLoader.cacheURL(server: server, absolutePath: target.absolutePath, name: name)
    do {
      let url: URL
      do {
        url = try await AgentFileLoader.download(
          pair.primary, to: copy, server: server, maxBytes: Int64(MarkdownImageLoader.maxBytes), progress: { _, _ in }
        )
      } catch AgentFileError.notFound {
        guard let fallback = pair.fallback else { return nil }
        url = try await AgentFileLoader.download(
          fallback, to: copy, server: server, maxBytes: Int64(MarkdownImageLoader.maxBytes), progress: { _, _ in }
        )
      }
      return try Data(contentsOf: url, options: .mappedIfSafe)
    } catch AgentFileError.network {
      return try? Data(contentsOf: copy, options: .mappedIfSafe)
    } catch {
      return nil
    }
  }

  // MARK: File uploads

  private struct WrittenFilePayload: Decodable, Sendable { var path: String }

  /// One directory per upload keeps the original name without collisions,
  /// matching desktop's `${tmp}/uploads/${uuid}/${name}`.
  nonisolated static func uploadPath(tmp: String, id: UUID = UUID(), name: String) -> String {
    let base = tmp.hasSuffix("/") ? String(tmp.dropLast()) : tmp
    return "\(base)/uploads/\(id.uuidString.lowercased())/\(AttachmentFileType.sanitizedName(name))"
  }

  static func uploadFile(
    _ server: OpenCodeServer,
    directory: String?,
    file: URL,
    name: String
  ) -> AsyncThrowingStream<OpenCodeUploadEvent, any Error> {
    AsyncThrowingStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
      let task = Task {
        do {
          let path = try await performUpload(server, directory: directory, file: file, name: name) { sent in
            continuation.yield(.progress(sent: sent))
          }
          continuation.yield(.finished(path: path))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  @concurrent
  private static func performUpload(
    _ server: OpenCodeServer,
    directory: String?,
    file: URL,
    name: String,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> String {
    let info: ServerInfoPayload
    do throws(OpenCodeClientError) {
      info = try await request(path: "/api/info", retry: NetworkRetry.currentPolicy(default: .send), server: server)
    } catch {
      if error.statusCode == 404 { throw OpenCodeClientError.uploadsUnsupported }
      throw error
    }
    // `paths.tmp` arrived just before the write route; without it, uploads have nowhere to go.
    guard let tmp = info.paths?.tmp, !tmp.isEmpty else { throw OpenCodeClientError.uploadsUnsupported }
    let query = locationQuery(directory) + [URLQueryItem(name: "path", value: uploadPath(tmp: tmp, name: name))]
    guard server.endpoint(path: "/api/experimental/fs/write", query: query) != nil else {
      throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
    }
    // The same path on every attempt: a retry overwrites, never duplicates.
    // Like any request, it goes again as soon as the server answers anything,
    // at whichever address answers then.
    // Something the person is sending: it rides out a long drop like a send.
    let contact = server.persistenceID
    @Dependency(\.serverLink) var link
    do {
      return try await NetworkRetry.run(
        NetworkRetry.currentPolicy(default: .send),
        idempotency: .idempotent,
        label: "POST /api/experimental/fs/write",
        reachable: { await ServerContact.shared.next(from: contact) }
      ) { _ throws(OpenCodeClientError) in
        let target = await link.route(server)
        guard let url = target.endpoint(path: "/api/experimental/fs/write", query: query) else {
          throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
        }
        let sentAt = ContinuousClock.now
        do throws(OpenCodeClientError) {
          return try await writeUpload(to: url, file: file, server: target, progress: progress)
        } catch {
          if let transport = error.transport {
            if transport == .notSent { link.invalidate(server, target.url) } else { link.requestFailed(server, target.url, sentAt) }
          }
          throw error
        }
      }
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw error
    }
  }

  @concurrent
  private static func writeUpload(
    to url: URL,
    file: URL,
    server: OpenCodeServer,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws(OpenCodeClientError) -> String {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    // An idle interval: a stalled body trips it, a slow but moving one doesn't.
    request.timeoutInterval = 120
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    server.authorize(&request)

    let observation = NetworkObservation(request: request, diagnosticPath: "/api/experimental/fs/write")
    defer { observation.end() }
    @Dependency(\.openCodeTransport) var sessions
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await sessions.pools(for: server).request.upload(
        for: observation.request,
        fromFile: file,
        delegate: UploadProgressDelegate(report: progress, metrics: observation.delegate)
      )
      observation.received(data, response: response)
    } catch {
      observation.failed(error)
      let transport = TransportFailure(error)
      if !Task.isCancelled {
        AppLog.network.notice("Upload: \(logDescription(error)) → \(transport?.rawValue ?? "not retryable")")
      }
      // Cancellation carries no transport, so it isn't retried.
      throw transport.map(OpenCodeClientError.unreachable)
        ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
    }
    guard let status = (response as? HTTPURLResponse)?.statusCode else {
      throw OpenCodeClientError(message: "The server returned an invalid response.")
    }
    // A missing route is a bare 404; a missing location carries a tagged error body.
    if status == 404, !(String(data: data, encoding: .utf8) ?? "").contains("Location") {
      throw OpenCodeClientError.uploadsUnsupported
    }
    guard (200..<300).contains(status) else {
      throw OpenCodeClientError(
        message: status == 401 ? "The server rejected these credentials." : "The server returned HTTP \(status).",
        statusCode: status,
        retryAfter: OpenCodeClientError.retryAfter((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"))
      )
    }
    ServerContact.shared.heard(from: server.persistenceID)
    return try decoded(DataPayload<WrittenFilePayload>.self, from: MeasuredResponse(
      data: data, requestID: observation.id, correlation: observation.correlation
    )).data.path
  }

  private struct DirectoryListingPayload: Decodable, Sendable {
    struct Location: Decodable, Sendable { var directory: String }
    var location: Location
    var data: [FileEntryPayload]
  }

  private struct FileEntryPayload: Decodable, Sendable {
    var path: String
    var type: String
  }

  @concurrent
  static func requestListDirectory(
    _ server: OpenCodeServer,
    path: String?
  ) async throws(OpenCodeClientError) -> OpenCodeDirectoryListing {
    let payload: DirectoryListingPayload
    do throws(OpenCodeClientError) {
      // No location: the server's default one, already running, resolves
      // absolute paths anywhere on its disk.
      payload = try await request(path: "/api/fs/list", query: path.map { [URLQueryItem(name: "path", value: $0)] } ?? [], server: server)
    } catch var error where error.statusCode.map { $0 != 401 } == true {
      // A missing folder, or a file, answers 500. Only the words change.
      error.message = "The server couldn’t list this folder"
      throw error
    }
    return directoryListing(location: payload.location.directory, path: path, entries: payload.data.map { ($0.path, $0.type) })
  }

  @concurrent
  static func requestListMachineFiles(
    _ server: OpenCodeServer,
    path: String
  ) async throws(OpenCodeClientError) -> [OpenCodeMachineFile] {
    let payload: DataPayload<[FileEntryPayload]> = try await request(
      path: "/api/experimental/machine/file/list",
      query: [URLQueryItem(name: "path", value: path)],
      server: server
    )
    return payload.data.map { OpenCodeMachineFile(path: $0.path, isDirectory: $0.type == "directory") }
  }

  /// Entry paths are relative to the location, so they resolve against it.
  /// Folders sort by name, hidden ones after the rest.
  nonisolated static func directoryListing(location: String, path: String?, entries: [(path: String, type: String)]) -> OpenCodeDirectoryListing {
    let resolve = { (relative: String) in ServerPath.resolve(relative, against: location) }
    let directory = resolve(path ?? location)
    let folders = entries.filter { $0.type == "directory" }
      .map { resolve($0.path) }
      .filter { $0 != directory }
    let name = ServerPath.name(of:)
    let sorted = Array(Set(folders)).sorted {
      let (a, b) = (name($0), name($1))
      if a.hasPrefix(".") != b.hasPrefix(".") { return !a.hasPrefix(".") }
      return a.localizedStandardCompare(b) == .orderedAscending
    }
    return OpenCodeDirectoryListing(directory: directory, folders: sorted)
  }
}
