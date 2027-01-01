import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct P1server1Tests {
  // MARK: - C123: Inline image caps

  @Test func attachedImagesCapsCountAndPreservesMediaHashAndPlaceholders() {
    typealias FilePayload = OpenCodeClient.FilePayload
    let small = Data([1, 2, 3, 4])
    let smallBase64 = small.base64EncodedString()
    let hashA = String(repeating: "a1", count: 32)
    let hashB = String(repeating: "b2", count: 32)
    let placeholderText = "[media unavailable: chart.png (image/png)]"
    let placeholderBase64 = Data(placeholderText.utf8).base64EncodedString()

    var files: [FilePayload] = [
      FilePayload(uri: OpenCodeMediaReference.prefix + hashA, mime: "image/png", name: "first.png"),
      FilePayload(data: placeholderBase64, mime: "text/plain", name: "chart.png"),
    ]
    for index in 0..<(OpenCodeClient.InlineImageLimits.maxImages + 2) {
      files.append(FilePayload(data: smallBase64, mime: "image/png", name: "inline-\(index).png"))
    }
    files.append(FilePayload(uri: OpenCodeMediaReference.prefix + hashB, mime: "image/png", name: "last.png"))

    let images = FilePayload.attachedImages(files, messageID: "msg")
    let expectedIDs = ["msg-img-0", "msg-img-1"]
      + (2..<(2 + OpenCodeClient.InlineImageLimits.maxImages)).map { "msg-img-\($0)" }
      + ["msg-img-\(files.count - 1)"]
    #expect(images.map(\.id) == expectedIDs)
    #expect(images.first?.mediaHash == hashA)
    #expect(images[1].isUnavailable)
    #expect(images.last?.mediaHash == hashB)
  }

  @Test func attachedImagesSkipsOversizedAndOverTotalWhileKeepingMediaHash() {
    typealias FilePayload = OpenCodeClient.FilePayload
    let small = Data([5, 6, 7, 8])
    let smallBase64 = small.base64EncodedString()
    let hash = String(repeating: "c3", count: 32)
    let overPerImage = String(repeating: "A", count: (OpenCodeClient.InlineImageLimits.maxImageBytes * 4 / 3) + 8)
    // 22,666,668 base64 chars decode to 17,000,001 bytes (under 20 MB each, over 32 MB together).
    let seventeenMB = String(repeating: "A", count: 22_666_668)

    let files: [FilePayload] = [
      FilePayload(data: overPerImage, mime: "image/png", name: "huge.png"),
      FilePayload(data: seventeenMB, mime: "image/png", name: "first-17m.png"),
      FilePayload(data: seventeenMB, mime: "image/png", name: "second-17m.png"),
      FilePayload(data: smallBase64, mime: "image/png", name: "small.png"),
      FilePayload(uri: OpenCodeMediaReference.prefix + hash, mime: "image/png", name: "ref.png"),
    ]

    let images = FilePayload.attachedImages(files, messageID: "msg")
    #expect(images.map(\.id) == ["msg-img-1", "msg-img-3", "msg-img-4"])
    #expect(images[0].data.count == 17_000_001)
    #expect(images[1].data == small)
    #expect(images[2].mediaHash == hash)
  }

  // MARK: - C126: SharedReads cancellation

  private nonisolated static func startRead(
    _ reads: SharedReads<Int>,
    key: String = "server",
    _ read: @escaping SharedReads<Int>.Read
  ) -> Task<Result<Int, OpenCodeClientError>, Never> {
    Task {
      do throws(OpenCodeClientError) {
        return .success(try await reads.run(key, read))
      } catch {
        return .failure(error)
      }
    }
  }

  @Test func sharedReadsCancellingOneOfTwoWaitersKeepsFlightRunning() async {
    let reads = SharedReads<Int>(joinWindow: .seconds(5))
    let started = LockIsolated(false)
    let cancelled = LockIsolated(false)
    let gate = AsyncStream<Void>.makeStream()
    let read: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      started.setValue(true)
      await withTaskCancellationHandler {
        for await _ in gate.stream { break }
      } onCancel: {
        cancelled.setValue(true)
        gate.continuation.finish()
      }
      return 42
    }

    let first = Self.startRead(reads, read)
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { started.value })

    let second = Self.startRead(reads, read)
    try? await Task.sleep(for: .milliseconds(100))

    let cancelAt = ContinuousClock.now
    first.cancel()
    let firstResult = await first.value
    #expect(ContinuousClock.now - cancelAt < .seconds(1))
    #expect(firstResult == .failure(OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)))
    #expect(!cancelled.value)

    gate.continuation.yield()
    #expect(await second.value == .success(42))
    #expect(reads.sent == 1)
  }

  @Test func sharedReadsCancellingSoleWaiterCancelsFlightTask() async {
    let reads = SharedReads<Int>(joinWindow: .seconds(5))
    let started = LockIsolated(false)
    let cancelled = LockIsolated(false)
    let gate = AsyncStream<Void>.makeStream()
    let read: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      started.setValue(true)
      await withTaskCancellationHandler {
        for await _ in gate.stream { break }
      } onCancel: {
        cancelled.setValue(true)
        gate.continuation.finish()
      }
      return 7
    }

    let waiter = Self.startRead(reads, read)
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { started.value })

    let cancelAt = ContinuousClock.now
    waiter.cancel()
    let result = await waiter.value
    #expect(ContinuousClock.now - cancelAt < .seconds(1))
    #expect(result == .failure(OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)))
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { cancelled.value })
    #expect(reads.sent == 1)
  }

  @Test func sharedReadsCancellingSupersededWaiterLeavesNewFlightIntact() async {
    let reads = SharedReads<Int>(joinWindow: .zero)
    let started = LockIsolated(0)
    let firstCancelled = LockIsolated(false)
    let secondCancelled = LockIsolated(false)
    let gate1 = AsyncStream<Void>.makeStream()
    let gate2 = AsyncStream<Void>.makeStream()

    let read1: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      started.withValue { $0 += 1 }
      await withTaskCancellationHandler {
        for await _ in gate1.stream { break }
      } onCancel: {
        firstCancelled.setValue(true)
        gate1.continuation.finish()
      }
      return 1
    }
    let read2: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      started.withValue { $0 += 1 }
      await withTaskCancellationHandler {
        for await _ in gate2.stream { break }
      } onCancel: {
        secondCancelled.setValue(true)
        gate2.continuation.finish()
      }
      return 2
    }

    let first = Self.startRead(reads, read1)
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { started.value == 1 })

    let second = Self.startRead(reads, read2)
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { started.value == 2 })

    first.cancel()
    _ = await first.value
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { firstCancelled.value })
    #expect(!secondCancelled.value)

    gate2.continuation.yield()
    #expect(await second.value == .success(2))
    #expect(reads.sent == 2)
  }

  // MARK: - C127: Preflight transcript bounds slow optional session read

  @Test func preflightTranscriptBoundsSlowOptionalSessionRead() async {
    let fixture = WireFixture { request in
      if request.path == "/api/session/ses_slow/message" {
        return .json(status: 200, body: #"{"data":[]}"#)
      }
      return .silent
    }
    defer { fixture.close() }

    let started = ContinuousClock.now
    let outcome = await NetworkRetry.$policy.withValue(.request) {
      await NetworkRetry.$environment.withValue(.online(unit: 0)) {
        let preflight = OpenCodeClient.startPreflightTranscript(
          fixture.server, sessionID: "ses_slow", limit: 20, includeSession: true
        )
        return await preflight.value()
      }
    }

    if case let .success(items) = outcome.result {
      #expect(items.isEmpty)
    } else {
      Issue.record("Expected preflight transcript to succeed")
    }
    #expect(outcome.observedSession == nil)
    #expect(ContinuousClock.now - started < .seconds(5))
  }

  @Test func preflightTranscriptReturnsFastOptionalSessionAndCancelsPromptly() async {
    let fixture = WireFixture { request in
      switch request.path {
      case "/api/session/ses_fast/message":
        return .json(status: 200, body: #"{"data":[]}"#)
      case "/api/session/ses_fast":
        return .json(
          status: 200,
          body: #"{"data":{"id":"ses_fast","projectID":"proj_1","title":"Fast","time":{"updated":1000},"location":{"directory":"/tmp"}}}"#
        )
      default:
        return .silent
      }
    }
    defer { fixture.close() }

    let fast = await OpenCodeClient.startPreflightTranscript(
      fixture.server, sessionID: "ses_fast", limit: 20, includeSession: true
    ).value()
    #expect(fast.observedSession?.id == "ses_fast")

    let hung = OpenCodeClient.startPreflightTranscript(
      fixture.server, sessionID: "ses_hung", limit: 20, includeSession: true
    )
    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { fixture.requests.count >= 4 })
    let cancelAt = ContinuousClock.now
    hung.cancel()
    let cancelled = await hung.value()
    #expect(ContinuousClock.now - cancelAt < .seconds(2))
    #expect(cancelled.observedSession == nil)
  }

  // MARK: - C122: Markdown image routing, timeout, and route interruption

  @Test func markdownImageInterruptsOnRouteChangeAndRetriesWith20sTimeout() async throws {
    let dead = WireFixture(scheme: "http") { _ in .silent }
    let live = WireFixture(scheme: "http") { _ in .json(status: 200, body: "not an image") }
    defer { dead.close(); live.close() }

    let saved = OpenCodeServer(
      url: dead.server.url,
      username: "user",
      password: "secret",
      alternateURLs: [live.server.url]
    )
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      if server.url == dead.server.url { throw OpenCodeClientError.unreachable(.notSent) }
    })
    store.adopt(saved)
    let cache = DecodedImageCache()
    let started = ContinuousClock.now

    let task = Task {
      _ = await withDependencies { $0.serverLink = .live(store) } operation: {
        await NetworkRetry.$policy.withValue(.request) {
          await NetworkRetry.$environment.withValue(.online(unit: 0)) {
            await OpenCodeClient.requestMarkdownImage(
              saved, directory: "/project", source: "pic.png", fallback: nil, cache: cache
            )
          }
        }
      }
    }

    #expect(await eventually(timeout: .seconds(2), step: .milliseconds(5)) { dead.requests.count == 1 })
    #expect(dead.requests[0].timeoutInterval == 20)
    store.adopt(saved.at(url: live.server.url))
    await task.value

    #expect(live.requests.count == 1)
    #expect(live.requests[0].timeoutInterval == 20)
    #expect(ContinuousClock.now - started < .seconds(5))
    let deadURL = try #require(URL(string: "\(dead.server.url)/api/fs/read/pic.png"))
    let liveURL = try #require(URL(string: "\(live.server.url)/api/fs/read/pic.png"))
    #expect(!ServerContact.shared.hasAnsweredHTTPOrigin(deadURL))
    #expect(ServerContact.shared.hasAnsweredHTTPOrigin(liveURL))
  }

  @Test func markdownImageReportsTransportFailuresAndLeavesExternalUnrouted() async {
    let notSentFixture = WireFixture(scheme: "http") { _ in .failure(.cannotConnectToHost) }
    let interruptedFixture = WireFixture(scheme: "http") { _ in .failure(.networkConnectionLost) }
    let externalFixture = WireFixture { _ in .failure(.cannotConnectToHost) }
    defer { notSentFixture.close(); interruptedFixture.close(); externalFixture.close() }

    let saved = OpenCodeServer(
      url: "http://saved.invalid",
      username: "user",
      password: "secret",
      alternateURLs: [notSentFixture.server.url, interruptedFixture.server.url]
    )
    let routedTo = LockIsolated(notSentFixture.server.url)
    let routeCalls = LockIsolated(0)
    let invalidated = LockIsolated<[(server: String, target: String?)]>([])
    let failed = LockIsolated<[(server: String, target: String)]>([])

    var mutableLink = ServerLinkClient.testValue
    mutableLink.resolve = { $0.at(url: routedTo.value) }
    mutableLink.route = { server in
      routeCalls.withValue { $0 += 1 }
      return server.at(url: routedTo.value)
    }
    mutableLink.invalidate = { server, target in
      invalidated.withValue { $0.append((server.url, target)) }
    }
    mutableLink.requestFailed = { server, target, _ in
      failed.withValue { $0.append((server.url, target)) }
    }
    let testLink = mutableLink

    let cache = DecodedImageCache()
    await withDependencies { $0.serverLink = testLink } operation: {
      await NetworkRetry.$policy.withValue(.once) {
        _ = await OpenCodeClient.requestMarkdownImage(
          saved, directory: "/project", source: "a.png", fallback: nil, cache: cache
        )
        routedTo.setValue(interruptedFixture.server.url)
        _ = await OpenCodeClient.requestMarkdownImage(
          saved, directory: "/project", source: "b.png", fallback: nil, cache: cache
        )
        _ = await OpenCodeClient.requestMarkdownImage(
          saved, directory: nil, source: "https://\(externalFixture.host)/ext.png", fallback: nil, cache: cache
        )
      }
    }

    #expect(routeCalls.value == 2)
    #expect(invalidated.value.count == 1)
    #expect(invalidated.value.first?.server == saved.url)
    #expect(invalidated.value.first?.target == notSentFixture.server.url)
    #expect(failed.value.count == 1)
    #expect(failed.value.first?.server == saved.url)
    #expect(failed.value.first?.target == interruptedFixture.server.url)
    #expect(externalFixture.requests.first?.timeoutInterval == 20)
  }

  @Test func markdownWebImageMatchingAServerFileURLNeverUsesOrReplacesTheAuthorizedCache() async throws {
    let fixture = WireFixture { request in
      if request.path == "/api/fs/read/private.png" {
        return .cacheableJson(
          status: 200, body: "anonymous-response",
          headers: ["Cache-Control": "private, max-age=3600"]
        )
      }
      return .status(404)
    }
    defer { fixture.close() }

    let server = fixture.server
    let fileRequest = try #require(
      server.fileReadRequest(location: "/project", relativePath: "private.png")
    )
    let fileURL = try #require(fileRequest.url)
    let bytes = try #require(
      Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
    )
    let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
    let cachedResponse = try #require(HTTPURLResponse(
      url: fileURL, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Cache-Control": "private, max-age=3600", "Content-Type": "image/png"]
    ))
    let seed = CachedURLResponse(response: cachedResponse, data: bytes)
    let cacheKeyRequest = URLRequest(url: fileURL)
    cache.storeCachedResponse(seed, for: cacheKeyRequest)
    #expect(cache.cachedResponse(for: cacheKeyRequest)?.data == bytes)

    let configuration = URLSessionConfiguration.default
    configuration.urlCache = cache
    configuration.requestCachePolicy = .useProtocolCachePolicy
    let authorizedSession = URLSession(configuration: configuration)
    defer { authorizedSession.finishTasksAndInvalidate() }
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: authorizedSession, measuredRequest: authorizedSession,
      media: .shared, longPoll: .shared, eventStream: .shared
    ))

    let image = await withDependencies { $0.openCodeTransport = transport } operation: {
      await NetworkRetry.$policy.withValue(.once) {
        await OpenCodeClient.requestMarkdownImage(
          server, directory: "/project", source: fileURL.absoluteString, fallback: nil,
          cache: DecodedImageCache()
        )
      }
    }

    #expect(image == nil, "An anonymous web read must not reuse the authorized cached image")
    #expect(fixture.requests.count == 1)
    let request = try #require(fixture.requests.first)
    #expect(request.headers["Authorization"] == nil)
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    #expect(cache.cachedResponse(for: cacheKeyRequest)?.data == bytes,
            "An anonymous web read must not replace the authorized cached response")
  }
}
