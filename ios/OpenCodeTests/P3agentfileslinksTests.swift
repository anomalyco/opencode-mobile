import ComposableArchitecture
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

@MainActor
struct P3AgentFilesLinksTests {
  private let video = LinkPreviewTarget(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!)!
  private let videoMetadata = LinkPreviewMetadata(
    kind: .video,
    title: "A talk",
    text: "Example Talks",
    site: "YouTube",
    image: LinkPreviewFixtures.videoPoster
  )

  // MARK: C098

  @Test func memoryWarningPostedOffMainPurgesStore() async {
    let center = NotificationCenter()
    let metadata = videoMetadata
    let store = LinkPreviewStore(
      client: LinkPreviewClient(cached: { _ in .loaded(metadata) }),
      notificationCenter: center
    )
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Watch https://www.youtube.com/watch?v=dQw4w9WgXcQ", inlineCache: nil)
    _ = store.targets(in: blocks, entryID: "reply")
    _ = store.preview(for: video)
    #expect(store.retainedCounts.bitmaps == 1 && store.retainedCounts.replies == 1)

    nonisolated(unsafe) let targetCenter = center
    DispatchQueue.global().async {
      targetCenter.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    #expect(await eventually { store.retainedCounts.bitmaps == 0 && store.retainedCounts.replies == 0 })
  }

  // MARK: C099

  @Test func purgeMemoryClearsPresentationBitmapsAndExpiredTimestamps() async throws {
    let clock = LockIsolated(Date(timeIntervalSince1970: 1_000))
    let metadata = videoMetadata
    let video = video
    let store = LinkPreviewStore(
      client: LinkPreviewClient(
        cached: { $0 == video ? .loaded(metadata) : nil },
        load: { _ in .deferred },
        loadIcon: { _ in .deferred }
      ),
      now: { clock.value },
      notificationCenter: NotificationCenter()
    )

    let decodes = NewMessagesMark.Tally()
    try LinkPreviewArtwork.$decodes.withValue(decodes) {
      let preview = store.preview(for: video)
      let presentation = store.presentation(for: "row-1")
      let change = presentation.change(to: preview, at: 0, duration: 0.2)
      _ = try #require(change.preview.image).image
      #expect(decodes.count == 1)

      // Also verify an expired entry vs a fresh entry are pruned selectively.
      store.purgeMemory()
      _ = try #require(change.preview.image).image
      #expect(decodes.count == 2, "Presentation bitmap must be released on purgeMemory and decoded lazily again")
      #expect(store.preview(for: video) == preview, "Visible row preview survives memory warning")
    }

    store.appeared(.xPost(handle: "example_dev", id: "expired"), row: "r-exp")
    store.inlineLinksAppeared([try #require(URL(string: "https://expired-icon.com/a"))], row: "r-exp")
    #expect(await eventually { store.cacheCounts.resultExpires == 1 && store.cacheCounts.iconRetryExpires == 1 })

    clock.setValue(Date(timeIntervalSince1970: 1_060))
    store.appeared(.xPost(handle: "example_dev", id: "fresh"), row: "r-fresh")
    store.inlineLinksAppeared([try #require(URL(string: "https://fresh-icon.com/a"))], row: "r-fresh")
    #expect(await eventually { store.cacheCounts.resultExpires == 2 && store.cacheCounts.iconRetryExpires == 2 })

    store.purgeMemory()
    #expect(store.cacheCounts.resultExpires == 1)
    #expect(store.cacheCounts.iconRetryExpires == 1)
  }

  @Test func storeCachesRespectLRUBoundsAndMonotonicRevisions() throws {
    let metadata = videoMetadata
    let icon = try #require(SiteIcon(data: Self.makeHalfPNG(r: 210, g: 40, b: 60)))
    let serveCached = LockIsolated(true)
    let store = LinkPreviewStore(
      client: LinkPreviewClient(
        cached: { _ in serveCached.value ? .loaded(metadata) : nil },
        cachedIcon: { _ in .icon(icon) }
      ),
      notificationCenter: NotificationCenter()
    )

    for index in 0..<300 {
      _ = store.preview(for: .xPost(handle: "example_dev", id: "\(index)"))
      _ = store.inlineIcon(for: try #require(URL(string: "https://site\(index).com/page")))
      store.supply(metadata, for: try #require(URL(string: "https://supplied\(index).com/page")))
    }
    for index in 0..<560 {
      _ = store.presentation(for: "p-\(index)")
    }

    let counts = store.cacheCounts
    #expect(counts.results == LinkPreviewStore.maximumCachedEntries)
    #expect(counts.bitmaps == LinkPreviewStore.maximumCachedEntries)
    #expect(counts.icons == LinkPreviewStore.maximumCachedEntries)
    #expect(counts.supplied == LinkPreviewStore.maximumCachedEntries)
    #expect(counts.presentations == LinkPreviewStore.maximumRowEntries)

    // Verify LRU read touch keeps entry 0 while evicting entry 1.
    store.reset()
    let cap = LinkPreviewStore.maximumCachedEntries
    for index in 0..<cap {
      _ = store.preview(for: .xPost(handle: "example_dev", id: "lru-\(index)"))
    }
    serveCached.setValue(false)
    #expect(store.preview(for: .xPost(handle: "example_dev", id: "lru-0")).display != .pending)
    serveCached.setValue(true)
    _ = store.preview(for: .xPost(handle: "example_dev", id: "lru-\(cap)"))
    serveCached.setValue(false)
    #expect(store.preview(for: .xPost(handle: "example_dev", id: "lru-0")).display != .pending)
    #expect(store.preview(for: .xPost(handle: "example_dev", id: "lru-1")).display == .pending)

    // Verify revisions are bounded and monotonic across eviction.
    store.reset()
    serveCached.setValue(true)
    store.appeared(.xPost(handle: "example_dev", id: "rev-0"), row: "r-0")
    let initialRevision = store.revision(of: "r-0")
    #expect(initialRevision > 0)
    for index in 1..<520 {
      store.appeared(.xPost(handle: "example_dev", id: "rev-\(index)"), row: "r-\(index)")
    }
    #expect(store.cacheCounts.revisions == LinkPreviewStore.maximumRowEntries)
    #expect(store.revision(of: "r-0") == 0)
    store.appeared(.xPost(handle: "example_dev", id: "rev-new"), row: "r-0")
    #expect(store.revision(of: "r-0") > initialRevision)
  }

  // MARK: C100

  @Test func boundedTransportHandlesChunkedLimitOverflowAndBlockedRedirect() async throws {
    let host = "chunked-\(UUID().uuidString.lowercased()).invalid"
    let secretHits = LockIsolated(0)
    let seenConstrained = LockIsolated<Bool?>(nil)

    ChunkedTransportProtocol.register(host: host) { request in
      seenConstrained.setValue(request.allowsConstrainedNetworkAccess)
      switch request.url?.path {
      case "/exact":
        return .chunks([Data("01234567".utf8), Data("89abcdef".utf8)], contentLength: nil)
      case "/overflow":
        return .chunks([Data("01234567".utf8), Data("89abcdef!".utf8)], contentLength: nil)
      case "/declared-overflow":
        return .chunks([Data("0123456789abcdef!".utf8)], contentLength: 17)
      case "/redirect":
        return .redirect("https://\(host)/secret")
      case "/secret":
        secretHits.withValue { $0 += 1 }
        return .chunks([Data("secret".utf8)], contentLength: 6)
      default:
        return .chunks([], contentLength: 0)
      }
    }
    TestNetworkBlock.registerMockHost(host)
    defer {
      ChunkedTransportProtocol.unregister(host: host)
      TestNetworkBlock.unregisterMockHost(host)
    }

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ChunkedTransportProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }

    var exactRequest = URLRequest(url: try #require(URL(string: "https://\(host)/exact")))
    exactRequest.allowsConstrainedNetworkAccess = true
    let (exactData, exactResponse) = try await LinkPreviewTransport.fetch(exactRequest, session: session, limit: 16)
    #expect(exactResponse.expectedContentLength == -1)
    #expect(exactData == Data("0123456789abcdef".utf8))
    #expect(seenConstrained.value == false)

    do {
      _ = try await LinkPreviewTransport.fetch(URLRequest(url: try #require(URL(string: "https://\(host)/overflow"))), session: session, limit: 16)
      Issue.record("Expected chunked response of limit + 1 to fail")
    } catch let error as URLError {
      #expect(error.code == .dataLengthExceedsMaximum)
    }

    do {
      _ = try await LinkPreviewTransport.fetch(URLRequest(url: try #require(URL(string: "https://\(host)/declared-overflow"))), session: session, limit: 16)
      Issue.record("Expected declared Content-Length above limit to fail")
    } catch let error as URLError {
      #expect(error.code == .dataLengthExceedsMaximum)
    }

    let (_, redirectResponse) = try await LinkPreviewTransport.fetch(URLRequest(url: try #require(URL(string: "https://\(host)/redirect"))), session: session, limit: 16)
    #expect((redirectResponse as? HTTPURLResponse)?.statusCode == 302)
    #expect(secretHits.value == 0)
  }

  // MARK: C183

  @Test func equalLengthDistinctSiteIconsDoNotCollideInInlineCache() throws {
    var byLength: [Int: (r: Int, icon: SiteIcon)] = [:]
    var pair: (SiteIcon, SiteIcon)?
    for step in 0..<256 {
      let r = (step * 53) % 256
      let b = 255 - r
      guard let icon = SiteIcon(data: Self.makeHalfPNG(r: r, g: 30, b: b)) else { continue }
      if let existing = byLength[icon.png.count], existing.icon.png != icon.png, abs(existing.r - r) >= 40 {
        pair = (existing.icon, icon)
        break
      }
      byLength[icon.png.count] = (r, icon)
    }
    let (first, second) = try #require(pair, "Expected two distinct SiteIcons with identical PNG byte length")
    #expect(first.png.count == second.png.count)
    #expect(first.pngDigest != second.pngDigest)

    let domain = "collision-\(UUID().uuidString.lowercased()).com"
    let metrics = InlineLinkIconMetrics(font: .systemFont(ofSize: 17))
    let firstImage = InlineLinkIconImages.image(.site(domain: domain, icon: first), metrics: metrics, scale: 2, dark: false)
    let secondImage = InlineLinkIconImages.image(.site(domain: domain, icon: second), metrics: metrics, scale: 2, dark: false)

    let rendererA = ImageRenderer(content: firstImage)
    rendererA.scale = 2
    let rendererB = ImageRenderer(content: secondImage)
    rendererB.scale = 2
    let bytesA = try #require(rendererA.uiImage?.pngData())
    let bytesB = try #require(rendererB.uiImage?.pngData())
    #expect(bytesA != bytesB)
  }

  // MARK: C191

  @Test func concurrentDragRepresentationsCoalesceToOneTransfer() async throws {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "pw")
    let directory = "/workspace/drag-\(UUID().uuidString)"
    let fileRef = AgentFileReference(path: "cfg/config.json")
    let expectedDestination = AgentFileLoader.cacheURL(server: server, absolutePath: "\(directory)/cfg/config.json", name: "config.json")
    defer { try? FileManager.default.removeItem(at: expectedDestination.deletingLastPathComponent()) }

    let payload = Data(#"{"ok":true}"#.utf8)
    let transferCalls = LockIsolated(0)

    try await TranscriptDragPayload.$fileTransfer.withValue({ request, progress in
      transferCalls.withValue { $0 += 1 }
      try await Task.sleep(for: .milliseconds(80))
      progress(Int64(payload.count), Int64(payload.count))
      let temp = FileManager.default.temporaryDirectory.appending(path: "drag-coalesce-\(UUID().uuidString).json")
      try payload.write(to: temp, options: .atomic)
      let response = HTTPURLResponse(
        url: request.url!,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json", "ETag": "\"j1\""]
      )!
      return (temp, response)
    }) {
      let provider = TranscriptDragPayload.agentFile(
        file: fileRef,
        server: server,
        directory: directory
      ).makeItemProvider()
      #expect(provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier))

      let fileResult = LockIsolated<Result<Data, Error>?>(nil)
      let textResult = LockIsolated<Result<Data, Error>?>(nil)
      let urlResult = LockIsolated<Result<Data, Error>?>(nil)

      _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.json.identifier) { url, error in
        if let url, let data = try? Data(contentsOf: url) {
          fileResult.setValue(.success(data))
        } else {
          fileResult.setValue(.failure(error ?? CocoaError(.fileNoSuchFile)))
        }
      }
      _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, error in
        if let data {
          textResult.setValue(.success(data))
        } else {
          textResult.setValue(.failure(error ?? CocoaError(.fileNoSuchFile)))
        }
      }
      _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
        if let data {
          urlResult.setValue(.success(data))
        } else {
          urlResult.setValue(.failure(error ?? CocoaError(.fileNoSuchFile)))
        }
      }

      #expect(await eventually { fileResult.value != nil && textResult.value != nil && urlResult.value != nil })
      #expect(try fileResult.value?.get() == payload)
      #expect(try textResult.value?.get() == payload)
      let urlData = try #require(try urlResult.value?.get())
      #expect(URL(dataRepresentation: urlData, relativeTo: nil) == expectedDestination)
      #expect(transferCalls.value == 1)
    }
  }

  @Test func cancelledCoalescedTransferCannotPublishProgressToReplacementFetch() async throws {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "pw")
    let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:4096/api/fs/read/demo.bin")))
    let folder = FileManager.default.temporaryDirectory.appending(path: "drag-stale-progress-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appending(path: "demo.bin")

    let attempt = LockIsolated(0)
    let firstProgress = LockIsolated<(@Sendable (Int64, Int64?) -> Void)?>(nil)
    let secondProgress = LockIsolated<(@Sendable (Int64, Int64?) -> Void)?>(nil)
    let releaseFirst = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let releaseSecond = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    func resume(_ gate: LockIsolated<CheckedContinuation<Void, Never>?>) {
      gate.withValue { let c = $0; $0 = nil; return c }?.resume()
    }
    defer {
      resume(releaseFirst)
      resume(releaseSecond)
    }

    let transfer: TranscriptDragPayload.FileTransfer = { req, progress in
      let n = attempt.withValue { $0 += 1; return $0 }
      if n == 1 { firstProgress.setValue(progress) }
      if n == 2 { secondProgress.setValue(progress) }
      await withCheckedContinuation { continuation in
        if n == 1 { releaseFirst.setValue(continuation) }
        if n == 2 { releaseSecond.setValue(continuation) }
      }
      if n == 1 { throw CancellationError() }
      let temp = FileManager.default.temporaryDirectory.appending(path: "drag-second-\(UUID().uuidString).bin")
      try Data("fresh".utf8).write(to: temp)
      return (temp, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }

    let coalesced = TranscriptDragPayload.CoalescedAgentDownload(
      request: request,
      destination: destination,
      server: server,
      transfer: transfer
    )
    let firstTask = Task { try await coalesced.fetch() }
    #expect(await eventually { firstProgress.value != nil && releaseFirst.value != nil })
    firstTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await firstTask.value
    }

    let observed = LockIsolated<[(Int64, Int64?)]>([])
    let secondTask = Task {
      try await coalesced.fetch { received, expected in
        observed.withValue { $0.append((received, expected)) }
      }
    }
    #expect(await eventually { secondProgress.value != nil && releaseSecond.value != nil })

    let stale = try #require(firstProgress.value)
    stale(999, 1_000)
    #expect(observed.value.isEmpty)

    let live = try #require(secondProgress.value)
    live(5, 5)
    let events = observed.value
    #expect(events.count == 1 && events[0].0 == 5 && events[0].1 == 5)

    resume(releaseFirst)
    resume(releaseSecond)
    #expect(try await secondTask.value == destination)
  }

  // MARK: C192

  @Test func dragAnchorSkipsRedundantAttachAndReattachesOnReparent() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
    let secondHost = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
    let nested = CountingInteractionView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    host.addSubview(nested)
    window.addSubview(host)
    window.addSubview(secondHost)
    defer {
      host.removeFromSuperview()
      secondHost.removeFromSuperview()
      window.isHidden = true
      window.windowScene = nil
    }

    let anchor = TranscriptDragAnchorView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
    // Mounting without a payload should not register prematurely.
    host.addSubview(anchor)
    #expect(anchor.coordinator == nil)

    anchor.payload = .text("hello")
    anchor.attachHostIfNeeded()
    let firstCoordinator = try #require(anchor.coordinator)
    #expect(host.interactions.contains { ($0 as? UIDragInteraction)?.isEnabled == true })

    // Allow any coalesced async nested scan from didMoveToSuperview/Window to finish.
    try await Task.sleep(for: .milliseconds(30))
    let readsAfterSettle = nested.interactionReads

    for step in 1...20 {
      anchor.frame = CGRect(x: CGFloat(step), y: 0, width: 50, height: 50)
      anchor.bounds = CGRect(x: 0, y: 0, width: 50 + CGFloat(step), height: 50)
      anchor.layoutSubviews()
      anchor.attachHostIfNeeded()
    }
    #expect(nested.interactionReads == readsAfterSettle)

    // Reparenting resets reattach tracking and moves registration to the new host.
    secondHost.addSubview(anchor)
    let secondCoordinator = try #require(anchor.coordinator)
    #expect(secondCoordinator !== firstCoordinator)
    #expect(secondCoordinator.rootView === secondHost)
  }

  // MARK: Helpers

  private static func makeHalfPNG(r: Int, g: Int, b: Int) -> Data {
    let side = 32
    var bytes = [UInt8](repeating: 0, count: side * side * 4)
    for y in 0..<side {
      for x in 0..<(side / 2) {
        let i = (y * side + x) * 4
        bytes[i] = UInt8(r)
        bytes[i + 1] = UInt8(g)
        bytes[i + 2] = UInt8(b)
        bytes[i + 3] = 255
      }
    }
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let image: CGImage = bytes.withUnsafeMutableBytes { ptr in
      let ctx = CGContext(data: ptr.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: colorSpace, bitmapInfo: bitmapInfo)!
      return ctx.makeImage()!
    }
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
  }
}

private final class CountingInteractionView: UIView {
  var interactionReads = 0
  override var interactions: [any UIInteraction] {
    get {
      interactionReads += 1
      return super.interactions
    }
    set {
      super.interactions = newValue
    }
  }
}

nonisolated private final class ChunkedTransportProtocol: URLProtocol, @unchecked Sendable {
  enum Response: Sendable {
    case chunks([Data], contentLength: Int?)
    case redirect(String)
  }

  private static let handlers = Mutex<[String: @Sendable (URLRequest) -> Response]>([:])

  static func register(host: String, handler: @escaping @Sendable (URLRequest) -> Response) {
    handlers.withLock { $0[host] = handler }
  }

  static func unregister(host: String) {
    handlers.withLock { _ = $0.removeValue(forKey: host) }
  }

  private static func handler(for request: URLRequest) -> (@Sendable (URLRequest) -> Response)? {
    guard let host = request.url?.host else { return nil }
    return handlers.withLock { $0[host] }
  }

  private let stopped = Mutex(false)
  private var isActive: Bool { stopped.withLock { !$0 } }

  override class func canInit(with request: URLRequest) -> Bool { handler(for: request) != nil }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() { stopped.withLock { $0 = true } }

  override func startLoading() {
    guard let url = request.url, let reply = Self.handler(for: request)?(request) else { return }
    switch reply {
    case let .chunks(chunks, contentLength):
      var headers = ["Content-Type": "application/json"]
      if let contentLength { headers["Content-Length"] = "\(contentLength)" }
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for chunk in chunks {
        guard isActive else { return }
        client?.urlProtocol(self, didLoad: chunk)
      }
      guard isActive else { return }
      client?.urlProtocolDidFinishLoading(self)
    case let .redirect(location):
      let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": location])!
      var redirected = request
      redirected.url = URL(string: location, relativeTo: url)?.absoluteURL
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
        guard let self, self.isActive else { return }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocolDidFinishLoading(self)
      }
    }
  }
}
