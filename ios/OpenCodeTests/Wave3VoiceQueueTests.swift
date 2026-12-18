import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct Wave3VoiceQueueTests {
  nonisolated private final class AsyncGate: Sendable {
    nonisolated private struct State: Sendable {
      var entered = false
      var continuation: CheckedContinuation<Void, any Error>?
      var result: Result<Void, any Error>?
    }

    private let state = LockIsolated(State())

    var hasEntered: Bool { state.withValue(\.entered) }

    func wait() async throws {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let immediate: Result<Void, any Error>? = state.withValue { state in
          state.entered = true
          if let result = state.result { return result }
          state.continuation = continuation
          return nil
        }
        if let immediate { continuation.resume(with: immediate) }
      }
    }

    func resume(with result: Result<Void, any Error> = .success(())) {
      let continuation: CheckedContinuation<Void, any Error>? = state.withValue { state in
        state.result = result
        let pending = state.continuation
        state.continuation = nil
        return pending
      }
      continuation?.resume(with: result)
    }
  }

  nonisolated private final class FakeGeminiSocket: Sendable {
    let events: AsyncThrowingStream<GeminiLiveServerEvent, any Error>
    let server: AsyncThrowingStream<GeminiLiveServerEvent, any Error>.Continuation
    let commands = LockIsolated<[GeminiLiveCommand]>([])

    init() {
      (events, server) = AsyncThrowingStream<GeminiLiveServerEvent, any Error>.makeStream()
    }

    var queuedTexts: [String] {
      commands.value.compactMap { command in
        guard case let .clientContent(turns, true) = command else { return nil }
        return turns.first?.text
      }
    }

    var hasToolResponse: Bool {
      commands.value.contains { command in
        if case .toolResponse = command { return true }
        return false
      }
    }
  }

  nonisolated private final class FakeRealtimeSocket: Sendable {
    let events: AsyncThrowingStream<RealtimeServerEvent, any Error>
    let server: AsyncThrowingStream<RealtimeServerEvent, any Error>.Continuation
    let commands = LockIsolated<[RealtimeCommand]>([])

    init() {
      (events, server) = AsyncThrowingStream<RealtimeServerEvent, any Error>.makeStream()
    }

    var systemMessages: [String] {
      commands.value.compactMap { command in
        if case let .systemMessage(text) = command { return text }
        return nil
      }
    }

    var responseCreates: Int {
      commands.value.filter { $0 == .responseCreate }.count
    }

    var deliveredOutputs: [String] {
      systemMessages
        .filter { $0.hasPrefix("Result of an earlier request") }
        .compactMap { $0.components(separatedBy: "\n").last }
    }
  }

  // MARK: - s14-02: Gemini mediaServicesReset

  @Test(.timeLimit(.minutes(1)))
  func geminiMediaServicesResetEmitsServiceErrorAndFinishes() async throws {
    let serverEvents = AsyncThrowingStream<GeminiLiveServerEvent, any Error>.makeStream()
    let audioEvents = AsyncStream<VoiceAudioEvent>.makeStream()
    let coordinator = GeminiCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: []),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let gemini = GeminiLiveClient(connect: { _, _ in
      GeminiLiveConnection(events: serverEvents.stream, send: { _ in }, close: {})
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: audioEvents.stream,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: GeminiLiveSessionConfig(instructions: "test", tools: []),
      gemini: gemini,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    serverEvents.continuation.yield(.setupComplete)
    #expect(try await iterator.next() == .connected)

    audioEvents.continuation.yield(.mediaServicesReset)
    #expect(try await iterator.next() == .serviceError("Audio was reset by the system. Start the call again."))
    #expect(try await iterator.next() == nil)
    #expect(await coordinator.isFinished)
    _ = events
  }

  // MARK: - s14-03: Gemini standby swap retires session state

  @Test(.timeLimit(.minutes(1)))
  func geminiStandbySwapRetiresOpenCallsAndItemState() async throws {
    let (opened, openedContinuation) = AsyncStream<FakeGeminiSocket>.makeStream()
    let coordinator = GeminiCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: []),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let gemini = GeminiLiveClient(connect: { _, _ in
      let socket = FakeGeminiSocket()
      openedContinuation.yield(socket)
      return GeminiLiveConnection(
        events: socket.events,
        send: { command in socket.commands.withValue { $0.append(command) } },
        close: {}
      )
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: GeminiLiveSessionConfig(instructions: "test", tools: []),
      gemini: gemini,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    var openedIterator = opened.makeAsyncIterator()
    let first = try #require(await openedIterator.next())
    first.server.yield(.setupComplete)
    #expect(try await iterator.next() == .connected)

    first.server.yield(.functionCall(GeminiLiveFunctionCall(id: "call_1", name: "delegate", args: .object([:]))))
    #expect(try await iterator.next() == .functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    first.server.yield(.inputTranscription(text: "stale prefix ", finished: false))
    #expect(try await iterator.next() == .userSpeechStarted)

    await coordinator.prepareStandby()
    let second = try #require(await openedIterator.next())
    second.server.yield(.setupComplete)
    for _ in 0..<400 {
      if await coordinator.standby?.ready == true { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await coordinator.standby?.ready == true)

    await coordinator.swapToStandby(force: true)

    await coordinator.completeFunction(callID: "call_1", output: "done")
    #expect(!second.hasToolResponse)
    #expect(second.queuedTexts.contains { $0.hasPrefix("Result of an earlier request") && $0.contains("done") })

    second.server.yield(.inputTranscription(text: "fresh", finished: true))
    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(try await iterator.next() == .userTranscript(itemID: "gemini-user-2", text: "fresh", final: true))

    await coordinator.end()
    _ = events
  }

  @Test(.timeLimit(.minutes(1)))
  func geminiStandbySwapDuringFlushDropsStaleTranscriptAndInterrupt() async throws {
    let (opened, openedContinuation) = AsyncStream<FakeGeminiSocket>.makeStream()
    let inputFlushGate = AsyncGate()
    let interruptFlushGate = AsyncGate()
    let flushGates = LockIsolated([inputFlushGate, interruptFlushGate])
    defer {
      inputFlushGate.resume()
      interruptFlushGate.resume()
    }
    let coordinator = GeminiCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: []),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let gemini = GeminiLiveClient(connect: { _, _ in
      let socket = FakeGeminiSocket()
      openedContinuation.yield(socket)
      return GeminiLiveConnection(
        events: socket.events,
        send: { command in socket.commands.withValue { $0.append(command) } },
        close: {}
      )
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: {
          let gate = flushGates.withValue { gates in
            gates.isEmpty ? nil : gates.removeFirst()
          }
          if let gate {
            try? await gate.wait()
          }
          return 0
        },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: GeminiLiveSessionConfig(instructions: "test", tools: []),
      gemini: gemini,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    var openedIterator = opened.makeAsyncIterator()
    let first = try #require(await openedIterator.next())
    first.server.yield(.setupComplete)
    #expect(try await iterator.next() == .connected)

    func swapWhenReady(_ standby: FakeGeminiSocket) async throws {
      standby.server.yield(.setupComplete)
      for _ in 0..<400 {
        if await coordinator.standby?.ready == true { break }
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(await coordinator.standby?.ready == true)
      await coordinator.swapToStandby(force: true)
    }

    // 1. Standby swap while `.inputTranscription` is suspended in `audio.flush()`.
    let firstID = try #require(await coordinator.active?.id)
    await coordinator.prepareStandby()
    let second = try #require(await openedIterator.next())
    await coordinator.handle(.audio(Data([0, 0])), socket: firstID)
    let staleInput = Task {
      await coordinator.handle(.inputTranscription(text: "stale", finished: true), socket: firstID)
    }
    #expect(await eventually { inputFlushGate.hasEntered })

    try await swapWhenReady(second)
    let secondID = try #require(await coordinator.active?.id)
    await coordinator.handle(.inputTranscription(text: "fresh", finished: false), socket: secondID)
    #expect(try await iterator.next() == .userSpeechStarted)

    inputFlushGate.resume()
    await staleInput.value

    await coordinator.handle(.inputTranscription(text: "!", finished: true), socket: secondID)
    #expect(try await iterator.next() == .userTranscript(itemID: "gemini-user-3", text: "fresh!", final: true))

    // 2. Standby swap while `.interrupted` is suspended in `audio.flush()`.
    await coordinator.prepareStandby()
    let third = try #require(await openedIterator.next())
    await coordinator.handle(.audio(Data([0, 0])), socket: secondID)
    let staleInterrupt = Task {
      await coordinator.handle(.interrupted, socket: secondID)
    }
    #expect(await eventually { interruptFlushGate.hasEntered })

    try await swapWhenReady(third)
    let thirdID = try #require(await coordinator.active?.id)
    await coordinator.handle(.outputTranscription(text: "hello", finished: false), socket: thirdID)
    #expect(try await iterator.next() == .assistantDelta(itemID: "gemini-assistant-5", delta: "hello"))

    interruptFlushGate.resume()
    await staleInterrupt.value

    await coordinator.handle(.outputTranscription(text: " world", finished: true), socket: thirdID)
    #expect(try await iterator.next() == .assistantDelta(itemID: "gemini-assistant-5", delta: " world"))
    #expect(try await iterator.next() == .assistantDone(itemID: "gemini-assistant-5", text: "hello world"))

    await coordinator.end()
    _ = events
  }

  // MARK: - s14-05: VoiceCallHost setAtEar during teardown

  @Test(.timeLimit(.minutes(1)))
  func hostSetAtEarDuringTeardownForwardsToWinningStartAndIgnoresStaleSequence() async throws {
    let config = RealtimeSessionConfig(
      engine: .gptLive,
      model: LiveSessionConfig.defaultModel,
      instructions: "test",
      tools: [],
      isAtEar: true
    )

    // 1. Update enters during `endCurrent()` and resumes after `start()` already installed C2.
    let host1 = VoiceCallHost()
    let finishGate1 = AsyncStream<Bool>.makeStream()
    let endGate1 = AsyncStream<Void>.makeStream()
    let c1 = SuspendingTestCoordinator(
      onCheckIsFinished: {
        for await value in finishGate1.stream { return value }
        return true
      },
      onEnd: {
        for await _ in endGate1.stream { break }
      }
    )
    await host1.installForTesting(c1)

    let startedAtEar1 = LockIsolated<[Bool]>([])
    let c2Routes1 = LockIsolated<[Bool]>([])
    let socket1 = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    let startTask1 = Task {
      try await host1.start(
        apiKey: "sk-test",
        config: config,
        realtime: .testValue,
        live: LiveClient(connect: { _, _ in
          LiveConnection(events: socket1.stream, send: { _ in }, close: {})
        }),
        audio: VoiceAudioClient(
          start: { try await VoiceAudioClient.testValue.start() },
          startAtEar: { atEar in
            startedAtEar1.withValue { $0.append(atEar) }
            return VoiceAudioSession(
              capture: .finished,
              events: .finished,
              enqueue: { _, _ in },
              flush: { 0 },
              setMuted: { _ in },
              setAtEar: { value in c2Routes1.withValue { $0.append(value) } },
              stop: {}
            )
          }
        )
      )
    }
    await c1.waitForEndCall()

    let updateTask = Task { await host1.setAtEar(false) }
    await c1.waitForIsFinishedCall(count: 1)

    endGate1.continuation.yield(())
    endGate1.continuation.finish()
    let events1 = try await startTask1.value
    #expect(startedAtEar1.value == [true])

    finishGate1.continuation.yield(true)
    finishGate1.continuation.finish()
    await updateTask.value
    #expect(c2Routes1.value == [false])

    socket1.continuation.finish()
    await host1.end()
    _ = events1

    // 2. Newer pending update consumed by `start()` is not overwritten by an older resuming update.
    let host2 = VoiceCallHost()
    let olderGate = AsyncStream<Bool>.makeStream()
    let newerGate = AsyncStream<Bool>.makeStream()
    let endGate2 = AsyncStream<Void>.makeStream()
    let callIndex = LockIsolated(0)
    let c3 = SuspendingTestCoordinator(
      onCheckIsFinished: {
        let index = callIndex.withValue {
          $0 += 1
          return $0
        }
        let stream = index == 1 ? olderGate.stream : newerGate.stream
        for await value in stream { return value }
        return true
      },
      onEnd: {
        for await _ in endGate2.stream { break }
      }
    )
    await host2.installForTesting(c3)

    let startedAtEar2 = LockIsolated<[Bool]>([])
    let c4Routes = LockIsolated<[Bool]>([])
    let socket2 = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    let startTask2 = Task {
      try await host2.start(
        apiKey: "sk-test",
        config: config,
        realtime: .testValue,
        live: LiveClient(connect: { _, _ in
          LiveConnection(events: socket2.stream, send: { _ in }, close: {})
        }),
        audio: VoiceAudioClient(
          start: { try await VoiceAudioClient.testValue.start() },
          startAtEar: { atEar in
            startedAtEar2.withValue { $0.append(atEar) }
            return VoiceAudioSession(
              capture: .finished,
              events: .finished,
              enqueue: { _, _ in },
              flush: { 0 },
              setMuted: { _ in },
              setAtEar: { value in c4Routes.withValue { $0.append(value) } },
              stop: {}
            )
          }
        )
      )
    }
    await c3.waitForEndCall()

    let olderTask = Task { await host2.setAtEar(true) }
    await c3.waitForIsFinishedCall(count: 1)
    let newerTask = Task { await host2.setAtEar(false) }
    await c3.waitForIsFinishedCall(count: 2)

    newerGate.continuation.yield(true)
    newerGate.continuation.finish()
    await newerTask.value

    endGate2.continuation.yield(())
    endGate2.continuation.finish()
    let events2 = try await startTask2.value
    #expect(startedAtEar2.value == [false])

    olderGate.continuation.yield(true)
    olderGate.continuation.finish()
    await olderTask.value
    #expect(c4Routes.value.isEmpty)

    socket2.continuation.finish()
    await host2.end()
    _ = events2
  }

  @Test(.timeLimit(.minutes(1)))
  func hostSupersededLaunchFailurePreservesNewerPendingAtEar() async throws {
    let host = VoiceCallHost()
    let config = RealtimeSessionConfig(instructions: "test", tools: [], isAtEar: true)
    let connectCalls = LockIsolated(0)
    let stopCalls = LockIsolated(0)
    let startedAtEar = LockIsolated<[Bool]>([])
    let connectGate1 = AsyncGate()
    let stopGate1 = AsyncGate()
    defer {
      connectGate1.resume()
      stopGate1.resume()
    }
    let socket2 = FakeRealtimeSocket()

    let realtime = RealtimeClient(connect: { _, _ in
      let index = connectCalls.withValue {
        $0 += 1
        return $0
      }
      if index == 1 {
        try await connectGate1.wait()
        let socket1 = FakeRealtimeSocket()
        socket1.server.finish()
        return RealtimeConnection(events: socket1.events, send: { _ in }, close: {})
      }
      return RealtimeConnection(events: socket2.events, send: { _ in }, close: {})
    })
    let audio = VoiceAudioClient(
      start: { try await VoiceAudioClient.testValue.start() },
      startAtEar: { atEar in
        let isFirst = startedAtEar.withValue {
          $0.append(atEar)
          return $0.count == 1
        }
        return VoiceAudioSession(
          capture: .finished,
          events: .finished,
          enqueue: { _, _ in },
          flush: { 0 },
          setMuted: { _ in },
          stop: {
            guard isFirst else { return }
            let isFirstStop = stopCalls.withValue {
              $0 += 1
              return $0 == 1
            }
            if isFirstStop {
              try? await stopGate1.wait()
            }
          }
        )
      }
    )

    let startTask1 = Task {
      try await host.start(
        apiKey: "sk-test",
        config: config,
        realtime: realtime,
        live: .testValue,
        audio: audio
      )
    }
    #expect(await eventually { connectGate1.hasEntered })

    let startTask2 = Task {
      try await host.start(
        apiKey: "sk-test",
        config: config,
        realtime: realtime,
        live: .testValue,
        audio: audio
      )
    }
    #expect(await eventually { stopGate1.hasEntered })

    await host.setAtEar(false)

    connectGate1.resume()
    var firstFailed = false
    do {
      _ = try await startTask1.value
    } catch {
      firstFailed = true
    }
    #expect(firstFailed)

    stopGate1.resume()
    let events2 = try await startTask2.value
    #expect(startedAtEar.value == [true, false])

    socket2.server.finish()
    await host.end()
    _ = events2
  }

  // MARK: - s14-06: HomeFeature+SessionLinks queue dedup & FIFO drain

  @Test(.timeLimit(.minutes(1)))
  func sessionLinksDeduplicateAndDrainInOrder() async {
    let clock = TestClock()
    let server = OpenCodeServer(url: "https://links.example", username: "", password: "")
    let root = OpenCodeSession(
      id: "ses_rootrootrootrootrootrootro",
      title: "Root",
      projectID: "project",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 10),
      parentID: nil
    )
    let ids = (0..<10).map { "ses_w3_\($0)" }
    let extra = "ses_w3_extra"
    let all = ids + [extra]
    let delays = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0 + 1) })
    let calls = LockIsolated<[String]>([])

    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    state.transcriptCache = [root.id: []]
    state.sessionDetail = state.makeDetail(for: root, cachedItems: [])
    state.sessionDetail?.sessionLinks = Dictionary(uniqueKeysWithValues: all.map { ($0, .resolving) })

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id in
        calls.withValue { $0.append(id) }
        let seconds = delays[id, default: 1]
        try? await clock.sleep(for: .seconds(seconds))
        return OpenCodeSession(id: id, title: id, projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: 5))
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks(ids + [ids[0], ids[7], ids[7], ids[9]])))))
    #expect(store.state.linkedSessionFetches == Set(ids.prefix(6)))
    #expect(store.state.linkedSessionQueue == Array(ids.dropFirst(6)))

    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks([ids[6], ids[8], extra])))))
    #expect(store.state.linkedSessionQueue == Array(ids.dropFirst(6)) + [extra])

    await clock.run()
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.linkedSessionFetches.isEmpty)
    #expect(store.state.linkedSessionQueue.isEmpty)
    #expect(calls.value.count == all.count)
    #expect(Set(calls.value.prefix(6)) == Set(ids.prefix(6)))
    #expect(Array(calls.value.dropFirst(6)) == Array(ids.dropFirst(6)) + [extra])
  }

  // MARK: - s14-07: VoiceCallCoordinator undelivered drain

  @Test(.timeLimit(.minutes(1)))
  func realtimeUndeliveredDrainsInOrderAndPreservesUnsentTailOnFailure() async throws {
    let (opened, openedContinuation) = AsyncStream<FakeRealtimeSocket>.makeStream()
    let connectCount = LockIsolated(0)
    let twoGate = AsyncGate()
    let coordinator = VoiceCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01]),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let realtime = RealtimeClient(connect: { _, _ in
      let index = connectCount.withValue {
        $0 += 1
        return $0
      }
      let socket = FakeRealtimeSocket()
      openedContinuation.yield(socket)
      return RealtimeConnection(
        events: socket.events,
        send: { command in
          if index == 2, case let .systemMessage(text) = command, text.hasSuffix("\ntwo") {
            try await twoGate.wait()
          }
          socket.commands.withValue { $0.append(command) }
        },
        close: {}
      )
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: RealtimeSessionConfig(instructions: "", tools: []),
      realtime: realtime,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    var openedIterator = opened.makeAsyncIterator()

    let first = try #require(await openedIterator.next())
    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    for callID in ["c1", "c2", "c3", "c4"] {
      first.server.yield(.functionCall(callID: callID, name: "delegate", arguments: .object([:])))
      #expect(try await iterator.next() == .functionCall(callID: callID, name: "delegate", arguments: .object([:])))
    }

    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    let second = try #require(await openedIterator.next())
    #expect(await eventually { !second.systemMessages.isEmpty })
    await coordinator.completeFunction(callID: "c1", output: "one")
    await coordinator.completeFunction(callID: "c2", output: "two")
    await coordinator.completeFunction(callID: "c3", output: "three")

    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    #expect(await eventually { twoGate.hasEntered })

    await coordinator.completeFunction(callID: "c4", output: "four")
    #expect(second.deliveredOutputs == ["one"])
    twoGate.resume(with: .failure(URLError(.networkConnectionLost)))
    second.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    let third = try #require(await openedIterator.next())
    #expect(await eventually { !third.systemMessages.isEmpty })
    third.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    #expect(await eventually { third.responseCreates > 0 })

    #expect(third.deliveredOutputs == ["two", "three", "four"])

    await coordinator.end()
    _ = events
  }

  @Test(.timeLimit(.minutes(1)))
  func realtimeDeliverDuringDrainQueuesBehindUndeliveredAndDrainsInOrder() async throws {
    let (opened, openedContinuation) = AsyncStream<FakeRealtimeSocket>.makeStream()
    let connectCount = LockIsolated(0)
    let twoGate = AsyncGate()
    defer { twoGate.resume() }
    let coordinator = VoiceCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01]),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let realtime = RealtimeClient(connect: { _, _ in
      let index = connectCount.withValue {
        $0 += 1
        return $0
      }
      let socket = FakeRealtimeSocket()
      openedContinuation.yield(socket)
      return RealtimeConnection(
        events: socket.events,
        send: { command in
          if index == 2, case let .systemMessage(text) = command, text.hasSuffix("\ntwo") {
            try await twoGate.wait()
          }
          socket.commands.withValue { $0.append(command) }
        },
        close: {}
      )
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: RealtimeSessionConfig(instructions: "", tools: []),
      realtime: realtime,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    var openedIterator = opened.makeAsyncIterator()

    let first = try #require(await openedIterator.next())
    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    for callID in ["c1", "c2", "c3", "c4", "c5"] {
      first.server.yield(.functionCall(callID: callID, name: "delegate", arguments: .object([:])))
      #expect(try await iterator.next() == .functionCall(callID: callID, name: "delegate", arguments: .object([:])))
    }

    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    let second = try #require(await openedIterator.next())
    #expect(await eventually { !second.systemMessages.isEmpty })
    await coordinator.completeFunction(callID: "c1", output: "one")
    await coordinator.completeFunction(callID: "c2", output: "two")
    await coordinator.completeFunction(callID: "c3", output: "three")

    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    #expect(await eventually { twoGate.hasEntered })

    await coordinator.completeFunction(callID: "c4", output: "four")
    #expect(second.deliveredOutputs == ["one"])

    twoGate.resume(with: .success(()))
    #expect(await eventually { second.responseCreates == 1 })
    #expect(second.deliveredOutputs == ["one", "two", "three", "four"])

    await coordinator.completeFunction(callID: "c5", output: "five")
    #expect(second.deliveredOutputs == ["one", "two", "three", "four", "five"])

    second.server.finish()
    await coordinator.end()
    _ = events
  }

  // MARK: - s14-08: GeminiCallCoordinator undelivered drain

  @Test(.timeLimit(.minutes(1)))
  func geminiUndeliveredDrainsAppendedItemsAndPreservesTailOnFailure() async throws {
    let (opened, openedContinuation) = AsyncStream<FakeGeminiSocket>.makeStream()
    let connectCount = LockIsolated(0)
    let firstSecondGate = AsyncGate()
    let secondThirdGate = AsyncGate()
    let coordinator = GeminiCallCoordinator(
      timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01]),
      diagnostics: DiagnosticsRecorder(enabled: false, defaults: nil)
    )
    let gemini = GeminiLiveClient(connect: { _, _ in
      let index = connectCount.withValue {
        $0 += 1
        return $0
      }
      let socket = FakeGeminiSocket()
      openedContinuation.yield(socket)
      return GeminiLiveConnection(
        events: socket.events,
        send: { command in
          if case let .clientContent(turns, true) = command, let text = turns.first?.text {
            if index == 1, text == "second" {
              try await firstSecondGate.wait()
            } else if index == 2, text == "third" {
              try await secondThirdGate.wait()
            }
          }
          socket.commands.withValue { $0.append(command) }
        },
        close: {}
      )
    })
    let audio = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "test",
      config: GeminiLiveSessionConfig(instructions: "test", tools: []),
      gemini: gemini,
      audio: audio
    )
    var iterator = events.makeAsyncIterator()
    var openedIterator = opened.makeAsyncIterator()

    let first = try #require(await openedIterator.next())
    await coordinator.announce("first")
    await coordinator.announce("second")
    await coordinator.announce("third")

    first.server.yield(.setupComplete)
    #expect(try await iterator.next() == .connected)
    #expect(await eventually { firstSecondGate.hasEntered })

    await coordinator.announce("fourth")
    firstSecondGate.resume(with: .failure(URLError(.networkConnectionLost)))
    #expect(try await iterator.next() == .reconnecting)

    let second = try #require(await openedIterator.next())
    second.server.yield(.setupComplete)
    #expect(await eventually { secondThirdGate.hasEntered })

    await coordinator.announce("fifth")
    secondThirdGate.resume(with: .success(()))
    #expect(try await iterator.next() == .reconnected)

    #expect(first.queuedTexts == ["first"])
    #expect(second.queuedTexts == ["second", "third", "fourth", "fifth"])

    await coordinator.end()
    _ = events
  }
}
