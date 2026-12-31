import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A slow main thread under heavy delta load across sessions: the stream
/// sheds what's off screen instead of overflowing, and an overflow after a
/// quiet stretch reconnects at the shortest wait.
@MainActor
struct EventStreamPressureTests {
  private let server = OpenCodeServer(url: "https://home.example", username: "", password: "")

  @Test func pressureShedsOffScreenDeltasAndKeepsTheStreamConnected() async {
    // Nothing drains the stream until the store subscribes, as when the main
    // thread is busy. Eight slots; without shedding this sequence needs 14.
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 8, isFocused: { $0 == "ses_open" })
    func batch(_ sessionID: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: sessionID, events: events))
      await batcher.flush()
    }
    await batcher.receive(.connected)
    await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: "Hel")])
    await batch("ses_other", [.textDelta(messageID: "msg_other", ordinal: 0, delta: "a")])
    await batcher.receive(.executionStarted(sessionID: "ses_other"))
    // Half the buffer is waiting: the other session's deltas go.
    await batch("ses_other", [.textDelta(messageID: "msg_other", ordinal: 0, delta: "b")])
    await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: "lo")])
    for delta in ["c", "d", "e", "f", "g", "h"] {
      await batch("ses_other", [
        .textDelta(messageID: "msg_other", ordinal: 0, delta: delta),
        .reasoningDelta(messageID: "msg_other", ordinal: 1),
        .toolInputDelta(messageID: "msg_other", toolID: "call_1", delta: delta),
      ])
    }
    await batch("ses_other", [
      .textDelta(messageID: "msg_other", ordinal: 0, delta: "i"),
      .textEnded(messageID: "msg_other", ordinal: 0, text: "abcdefghi"),
    ])
    await batcher.receive(.executionEnded(sessionID: "ses_other"))

    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.events = { _ in pair.stream }
    }
    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_open", events: [.textDelta(messageID: "msg_open", ordinal: 0, delta: "Hel")])))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_other", events: [.textDelta(messageID: "msg_other", ordinal: 0, delta: "a")])))
    await store.receive(.serverEvent(.executionStarted(sessionID: "ses_other")))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_open", events: [.textDelta(messageID: "msg_open", ordinal: 0, delta: "lo")])))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_other", events: [.textEnded(messageID: "msg_other", ordinal: 0, text: "abcdefghi")])))
    await store.receive(.serverEvent(.executionEnded(sessionID: "ses_other")))
    // Still connected: no overflow, no `.connectionLost`.
    #expect(store.state.isEventStreamLive)
    await store.skipInFlightEffects()
  }

  /// Only a screen reads the batcher's Markdown, so a session off screen
  /// streams without parsing. Opened mid-reply, its next batch projects the
  /// whole part; every batch still arrives, in order.
  @Test func onlySessionsOnScreenProjectMarkdown() async throws {
    let prepared = LockIsolated<[String: [String]]>([:])
    let markdown = MarkdownStreamClient(
      blocks: { _, _, _ in [] },
      prepare: { id, text, _ in prepared.withValue { $0[id, default: []].append(text) } }
    )
    let onScreen = LockIsolated<Set<String>>(["ses_open"])
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: markdown, isFocused: { onScreen.value.contains($0) })
    func batch(_ sessionID: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: sessionID, events: events))
      await batcher.flush()
    }
    for (session, message) in [("ses_open", "msg_open"), ("ses_hidden", "msg_hidden")] {
      await batch(session, [.textStarted(messageID: message, ordinal: 0), .textDelta(messageID: message, ordinal: 0, delta: "One")])
    }
    for word in [" two", " three"] {
      await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: word)])
      await batch("ses_hidden", [.textDelta(messageID: "msg_hidden", ordinal: 0, delta: word)])
    }
    #expect(prepared.value == ["msg_open-text-0": ["One", "One two", "One two three"]])

    onScreen.withValue { $0.insert("ses_hidden") }
    await batch("ses_hidden", [.textDelta(messageID: "msg_hidden", ordinal: 0, delta: " four")])
    #expect(prepared.value["msg_hidden-text-0"]?.last == "One two three four")

    pair.continuation.finish()
    var delivered: [String] = []
    for try await event in pair.stream {
      if case let .contentBatch(sessionID, _) = event { delivered.append(sessionID) }
    }
    #expect(delivered == ["ses_open", "ses_hidden", "ses_open", "ses_hidden", "ses_open", "ses_hidden", "ses_hidden"])
  }

  @Test func withoutPressureNothingIsShed() async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 8, isFocused: { _ in false })
    let delta = OpenCodeServerEvent.contentBatch(sessionID: "ses_other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "x")])
    await batcher.receive(delta)
    await batcher.flush()
    pair.continuation.finish()
    var events: [OpenCodeServerEvent] = []
    for try await event in pair.stream { events.append(event) }
    #expect(events == [delta])
  }

  @Test func openingAfterAnOffscreenFlushShowsThePrefixFromTheQueuedBatch() async throws {
    let session = OpenCodeSession(id: "s", title: "Stream", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let focused = LockIsolated(false)
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, isFocused: { _ in focused.value })
    await batcher.receive(.contentBatch(sessionID: session.id, events: [
      .textStarted(messageID: "m", ordinal: 0), .textDelta(messageID: "m", ordinal: 0, delta: "First"),
    ]))
    await batcher.flush()
    await batcher.receive(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: "m", ordinal: 0, delta: " second")]))
    await batcher.flush()
    pair.continuation.finish()

    var iterator = pair.stream.makeAsyncIterator()
    _ = try await iterator.next() // Home consumed the first batch before the detail existed.
    focused.withValue { $0 = true }
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    guard case let .contentBatch(sessionID, events)? = try await iterator.next() else {
      Issue.record("Missing queued batch")
      return
    }
    #expect(events == [.textDelta(messageID: "m", ordinal: 0, delta: " second", accumulatedText: "First second")])
    await store.send(.contentBatch(sessionID: sessionID, events: events))
    #expect(store.state.items == [.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First second"), inProgress: true)])
  }

  @Test func oldestFocusedPartKeepsStreamingWith32OtherUnfinishedParts() async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, isFocused: { $0 == "open" })
    func batch(_ session: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: session, events: events))
      await batcher.flush()
    }
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "a", ordinal: 0)
    await batch("open", [start, .textDelta(messageID: "a", ordinal: 0, delta: "A")])
    for ordinal in 0..<32 {
      await batch("hidden", [.textStarted(messageID: "z", ordinal: ordinal), .textDelta(messageID: "z", ordinal: ordinal, delta: "Z")])
    }
    await batch("open", [.textDelta(messageID: "a", ordinal: 0, delta: "B")])
    await batch("open", [.textDelta(messageID: "a", ordinal: 0, delta: "C")])
    pair.continuation.finish()

    let session = OpenCodeSession(id: "open", title: "Stream", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    var rows: [[OpenCodeTranscriptItem]] = []
    for try await event in pair.stream {
      guard case let .contentBatch(sessionID, events) = event, sessionID == session.id else { continue }
      await store.send(.contentBatch(sessionID: sessionID, events: events))
      rows.append(store.state.items)
    }
    let expected: [[OpenCodeTranscriptItem]] = ["A", "AB", "ABC"].map { text in
      [.assistantMarkdown(id: "a-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: text), inProgress: true)]
    }
    #expect(rows == expected)
  }

  /// Discarded and ended parts free their slots, and later parts still
  /// count toward the limit of 32 offscreen accumulators.
  @Test func offscreenLimitHoldsAfterPartsAreDiscardedAndEnded() async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, isFocused: { _ in false })
    func batch(_ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: "s", events: events))
      await batcher.flush()
    }
    func delta(_ id: String, _ ordinal: Int) -> OpenCodeLiveContentEvent {
      .textDelta(messageID: id, ordinal: ordinal, delta: "x")
    }
    // 40 parts, so the first 8 in text order are discarded.
    await batch((0..<40).map { delta("a", $0) })
    await batch((0..<40).map { .textEnded(messageID: "a", ordinal: $0, text: "x") })
    await batch((0..<33).map { $0.isMultiple(of: 2) ? .textStarted(messageID: "b", ordinal: $0) : delta("b", $0) })
    // "b-text-0" sorts first, so it is the one discarded.
    await batch([delta("b", 0), delta("b", 1)])
    pair.continuation.finish()
    var last: [OpenCodeLiveContentEvent] = []
    for try await event in pair.stream {
      if case let .contentBatch(_, events) = event { last = events }
    }
    #expect(last == [delta("b", 1)])
  }

  // With two slots, the first batch puts the stream under pressure. With 16,
  // even delivering every batch would leave more than half the buffer free.
  @Test(arguments: [2, 16])
  func oversizedOffscreenPartWaitsForItsEndAfterOpening(capacity: Int) async throws {
    let focused = LockIsolated(false)
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
    let markdown = MarkdownStreamClient(blocks: { _, _, _ in [] }, prepare: { _, _, _ in })
    let batcher = EventBatcher(continuation: pair.continuation, markdown: markdown, capacity: capacity, isFocused: { _ in focused.value })
    func batch(_ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: "s", events: events))
      await batcher.flush()
    }
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "m", ordinal: 0)
    let first = OpenCodeLiveContentEvent.textDelta(messageID: "m", ordinal: 0, delta: "A")
    // Exactly 512 KiB in this delta; the part as a whole is one byte over.
    let chunk = String(repeating: "é", count: 256 * 1024)
    let end = OpenCodeLiveContentEvent.textEnded(messageID: "m", ordinal: 0, text: "A" + chunk + "tail")
    await batch([start, first])
    await batch([.textDelta(messageID: "m", ordinal: 0, delta: chunk)])
    focused.withValue { $0 = true }
    await batch([.textDelta(messageID: "m", ordinal: 0, delta: "tail")])
    await batch([end])
    pair.continuation.finish()
    var delivered: [OpenCodeLiveContentEvent] = []
    for try await event in pair.stream {
      if case let .contentBatch(_, events) = event { delivered += events }
    }
    #expect(delivered == [start, .textDelta(messageID: "m", ordinal: 0, delta: "A", accumulatedText: "A"), end])
  }

  private static func delta(_ text: String) -> OpenCodeLiveContentEvent {
    .textDelta(messageID: "m", ordinal: 0, delta: text)
  }

  /// The server already spaces a part's deltas by 100 ms: waiting for more
  /// after each one only delays it.
  @Test(.timeLimit(.minutes(1))) func deltasSpacedByTheServerAreDeliveredAtOnce() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, clock: clock)
    var stream = pair.stream.makeAsyncIterator()
    for word in ["One", " two", " three"] {
      let event = OpenCodeServerEvent.contentBatch(sessionID: "s", events: [Self.delta(word)])
      await batcher.receive(event)
      // The clock hasn't moved: nothing waits on it.
      #expect(try await stream.next() == event)
      await clock.advance(by: .milliseconds(100))
    }
  }

  /// Faster than that, one batch per `flushSpacing` carries what came meanwhile.
  @Test func aBurstIsDeliveredOncePerSpacing() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, clock: clock)
    // A delta every 5 ms for 300 ms.
    for _ in 0..<60 {
      await batcher.receive(.contentBatch(sessionID: "s", events: [Self.delta("a")]))
      await clock.advance(by: .milliseconds(5))
    }
    await batcher.flush()
    pair.continuation.finish()
    var texts: [String] = []
    for try await event in pair.stream {
      guard case let .contentBatch(_, events) = event, case let .textDelta(_, _, text, _)? = events.first else { continue }
      #expect(events.count == 1, "Deltas of one part coalesce")
      texts.append(text)
    }
    #expect(texts.first == "a", "The first is not held back")
    #expect(texts.joined() == String(repeating: "a", count: 60))
    // One at 0 ms, then at 75, 150, 225 and 300.
    #expect(texts.count == 5)
  }

  /// The server announces a part right before its first words. Sent off alone,
  /// the announcement would leave the words waiting for the next batch.
  @Test(.timeLimit(.minutes(1))) func aPartsStartWaitsForItsFirstWords() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, clock: clock)
    var stream = pair.stream.makeAsyncIterator()
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "m", ordinal: 0)
    await batcher.receive(.contentBatch(sessionID: "s", events: [start]))
    await batcher.receive(.contentBatch(sessionID: "s", events: [Self.delta("One")]))
    #expect(try await stream.next() == .contentBatch(sessionID: "s", events: [
      start, .textDelta(messageID: "m", ordinal: 0, delta: "One", accumulatedText: "One"),
    ]))
    // With no words to follow it, it still goes after the spacing.
    await clock.advance(by: .seconds(1))
    let next = OpenCodeLiveContentEvent.reasoningStarted(messageID: "m", ordinal: 1)
    await batcher.receive(.contentBatch(sessionID: "s", events: [next]))
    await clock.advance(by: EventBatcher.flushSpacing)
    #expect(try await stream.next() == .contentBatch(sessionID: "s", events: [next]))
  }

  /// Reasoning ending, a step starting or streaming: nothing to show either,
  /// and the text comes right behind.
  @Test(.timeLimit(.minutes(1)), arguments: [
    [OpenCodeLiveContentEvent.reasoningEnded(messageID: "m", ordinal: 1)],
    [.stepStarted(messageID: "m"), .stepStreamed(messageID: "m")],
  ])
  func whatOnlyPrecedesTextWaitsForIt(before: [OpenCodeLiveContentEvent]) async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, clock: clock)
    var stream = pair.stream.makeAsyncIterator()
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "m", ordinal: 0)
    for event in before + [start, Self.delta("One")] {
      await batcher.receive(.contentBatch(sessionID: "s", events: [event]))
    }
    #expect(try await stream.next() == .contentBatch(sessionID: "s", events: before + [
      start, .textDelta(messageID: "m", ordinal: 0, delta: "One", accumulatedText: "One"),
    ]))
  }

  /// A batch dropped whole under pressure delivers nothing, so the next text doesn't wait for it.
  @Test(.timeLimit(.minutes(1))) func aDroppedBatchDoesNotHoldBackTheNext() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 4, isFocused: { $0 == "open" }, clock: clock)
    await batcher.receive(.connected)
    await batcher.receive(.executionStarted(sessionID: "hidden"))
    // Half the buffer is waiting: this one goes nowhere.
    await batcher.receive(.contentBatch(sessionID: "hidden", events: [.textDelta(messageID: "other", ordinal: 0, delta: "a")]))
    let shown = OpenCodeServerEvent.contentBatch(sessionID: "open", events: [Self.delta("One")])
    await batcher.receive(shown)
    var stream = pair.stream.makeAsyncIterator()
    #expect(try await stream.next() == .connected)
    #expect(try await stream.next() == .executionStarted(sessionID: "hidden"))
    #expect(try await stream.next() == shown)
  }

  /// A dropped off-screen batch must not flush another session's waiting start
  /// alone and leave its first words behind the spacing.
  @Test(.timeLimit(.minutes(1))) func aDroppedBatchDoesNotFlushAnotherSessionsPendingStart() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 4, isFocused: { $0 == "open" }, clock: clock)
    await batcher.receive(.connected)
    await batcher.receive(.executionStarted(sessionID: "hidden"))
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "m", ordinal: 0)
    await batcher.receive(.contentBatch(sessionID: "open", events: [start]))
    await batcher.receive(.contentBatch(sessionID: "hidden", events: [.textDelta(messageID: "other", ordinal: 0, delta: "a")]))
    await batcher.receive(.contentBatch(sessionID: "open", events: [Self.delta("One")]))
    var stream = pair.stream.makeAsyncIterator()
    #expect(try await stream.next() == .connected)
    #expect(try await stream.next() == .executionStarted(sessionID: "hidden"))
    #expect(try await stream.next() == .contentBatch(sessionID: "open", events: [
      start, .textDelta(messageID: "m", ordinal: 0, delta: "One", accumulatedText: "One"),
    ]))
  }

  /// Pressure staleness follows the injected clock, not the wall clock.
  @Test(.timeLimit(.minutes(1))) func pressureReadingExpiresOnTheInjectedClock() async throws {
    let clock = TestClock()
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 4, isFocused: { $0 == "open" }, clock: clock)
    await batcher.receive(.connected)
    await batcher.receive(.executionStarted(sessionID: "hidden"))
    await clock.advance(by: .seconds(1))
    let hidden = OpenCodeServerEvent.contentBatch(sessionID: "hidden", events: [.textDelta(messageID: "other", ordinal: 0, delta: "a")])
    await batcher.receive(hidden)
    var stream = pair.stream.makeAsyncIterator()
    #expect(try await stream.next() == .connected)
    #expect(try await stream.next() == .executionStarted(sessionID: "hidden"))
    #expect(try await stream.next() == hidden)
  }

  @Test func focusIsTheUnionOfEveryWindowsSessions() {
    let focus = EventStreamFocusClient.inMemory()
    let first = UUID(), second = UUID()
    focus.publish(first, ["ses_a", "ses_sub"])
    focus.publish(second, ["ses_b"])
    #expect(focus.contains("ses_a") && focus.contains("ses_sub") && focus.contains("ses_b"))
    focus.publish(first, [])
    #expect(!focus.contains("ses_a"))
    #expect(focus.contains("ses_b"))
  }

  /// An overflow after the connection kept up for a quiet stretch is a new
  /// burst: it reconnects at the first, shortest wait, not the 15 s the
  /// backoff had climbed toward.
  @Test func anOverflowAfterAQuietStretchRestartsTheBackoff() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 100)
    let streams = LockIsolated<[AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(now)
      $0.openCodeClient.events = { _ in
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        streams.withValue { $0.append(pair.continuation) }
        return pair.stream
      }
    }
    func overflow(_ index: Int) { streams.value[index].finish(throwing: EventStreamOverflow()) }

    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    overflow(0)
    await store.receive(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    // Straight away again: the backoff climbs (up to 2 s).
    overflow(1)
    await store.receive(.connectionLost) {
      $0.isEventStreamLive = false
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(2))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    // Kept up for the quiet stretch, then fell behind: a climbing backoff
    // would wait at least 2 s; a restarted one at most 1 s.
    await clock.advance(by: HomeConnectionFeature.overflowQuietStretch)
    overflow(2)
    await store.receive(.connectionLost) {
      $0.isEventStreamLive = false
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    #expect(streams.value.count == 4)
    await store.skipInFlightEffects()
  }
}
