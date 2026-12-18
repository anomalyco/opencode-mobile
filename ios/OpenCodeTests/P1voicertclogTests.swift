import Foundation
import Testing
@testable import OpenCode

struct P1VoiceRTCLogTests {
  private nonisolated struct WaiterState: Sendable {
    var gathered: CheckedContinuation<Void, Never>?
    var opened: CheckedContinuation<Void, any Error>?
    var ready = false
    var finished = false
    var failure: (any Error)?
  }

  @Test(.timeLimit(.minutes(1)))
  func finishedSessionRejectsNewWaitersWithoutStoringThem() async throws {
    let boom = RealtimeClientError.closed("disconnected")

    // Gathering waiter: finished with ready == false resumes immediately and stores nothing.
    let finishedGather = LiveRTCLocked(WaiterState(ready: false, finished: true, failure: boom))
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = finishedGather.register(continuation, at: \.gathered, unlessClosed: \.finished, whenReady: \.ready)
      #expect(done)
      if done { continuation.resume() }
    }
    #expect(finishedGather.withLock { $0.gathered == nil })

    // Gathering waiter: ready == true resumes immediately and stores nothing.
    let readyGather = LiveRTCLocked(WaiterState(ready: true, finished: false))
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = readyGather.register(continuation, at: \.gathered, unlessClosed: \.finished, whenReady: \.ready)
      #expect(done)
      if done { continuation.resume() }
    }
    #expect(readyGather.withLock { $0.gathered == nil })

    // Gathering waiter: open and not ready stores continuation until drained.
    let pendingGather = LiveRTCLocked(WaiterState(ready: false, finished: false))
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = pendingGather.register(continuation, at: \.gathered, unlessClosed: \.finished, whenReady: \.ready)
      #expect(!done)
      let drained = pendingGather.withLock { state -> CheckedContinuation<Void, Never>? in
        defer { state.gathered = nil }
        return state.gathered
      }
      #expect(drained != nil)
      drained?.resume()
    }
    #expect(pendingGather.withLock { $0.gathered == nil })

    // Open waiter: finished takes precedence over ready and throws the recorded failure.
    let finishedOpen = LiveRTCLocked(WaiterState(ready: true, finished: true, failure: boom))
    do {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome = finishedOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
        #expect(outcome != nil)
        if let outcome { continuation.resume(with: outcome) }
      }
      Issue.record("Expected failure when already finished")
    } catch let error as RealtimeClientError {
      #expect(error.errorDescription == "disconnected")
    }
    #expect(finishedOpen.withLock { $0.opened == nil })

    // Open waiter: finished with nil failure throws CancellationError.
    let cancelledOpen = LiveRTCLocked(WaiterState(ready: false, finished: true, failure: nil))
    await #expect(throws: CancellationError.self) {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome = cancelledOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
        if let outcome { continuation.resume(with: outcome) }
      }
    }
    #expect(cancelledOpen.withLock { $0.opened == nil })

    // Open waiter: ready and not finished succeeds immediately and stores nothing.
    let readyOpen = LiveRTCLocked(WaiterState(ready: true, finished: false))
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let outcome = readyOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
      #expect(outcome != nil)
      if let outcome { continuation.resume(with: outcome) }
    }
    #expect(readyOpen.withLock { $0.opened == nil })

    // Open waiter: open and not ready stores continuation until shutdown drains it.
    let pendingOpen = LiveRTCLocked(WaiterState(ready: false, finished: false))
    await #expect(throws: CancellationError.self) {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome = pendingOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
        #expect(outcome == nil)
        let drained = pendingOpen.withLock { state -> CheckedContinuation<Void, any Error>? in
          state.finished = true
          defer { state.opened = nil }
          return state.opened
        }
        drained?.resume(throwing: CancellationError())
      }
    }
    #expect(pendingOpen.withLock { $0.opened == nil })
  }

  @Test(.timeLimit(.minutes(1)))
  func markReadyLatchesBeforeAndAfterRegistration() async throws {
    let boom = RealtimeClientError.closed("disconnected")

    // Gathering: readiness latched before registration resumes immediately without storing.
    let beforeGather = LiveRTCLocked(WaiterState())
    #expect(beforeGather.markReady(\.ready, taking: \.gathered) == nil)
    #expect(beforeGather.withLock { $0.ready })
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = beforeGather.register(continuation, at: \.gathered, unlessClosed: \.finished, whenReady: \.ready)
      #expect(done)
      if done { continuation.resume() }
    }
    #expect(beforeGather.withLock { $0.gathered == nil })

    // Gathering: readiness latched after registration returns and clears the waiter once.
    let afterGather = LiveRTCLocked(WaiterState())
    let gatherNotifier = LiveRTCLocked<Task<Void, Never>?>(nil)
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = afterGather.register(continuation, at: \.gathered, unlessClosed: \.finished, whenReady: \.ready)
      #expect(!done)
      let task = Task.detached {
        let waiter = afterGather.markReady(\.ready, taking: \.gathered)
        #expect(waiter != nil)
        #expect(afterGather.withLock { $0.ready && $0.gathered == nil })
        waiter?.resume()
      }
      gatherNotifier.withLock { $0 = task }
    }
    await gatherNotifier.withLock { $0 }?.value
    #expect(afterGather.markReady(\.ready, taking: \.gathered) == nil)

    // Open: readiness latched before registration succeeds immediately without storing.
    let beforeOpen = LiveRTCLocked(WaiterState())
    #expect(beforeOpen.markReady(\.ready, taking: \.opened) == nil)
    #expect(beforeOpen.withLock { $0.ready })
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let outcome = beforeOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
      if case .success? = outcome {
      } else {
        Issue.record("Expected immediate success once channel open is latched")
      }
      if let outcome { continuation.resume(with: outcome) }
    }
    #expect(beforeOpen.withLock { $0.opened == nil })

    // Open: readiness latched after registration returns and clears the waiter once.
    let afterOpen = LiveRTCLocked(WaiterState())
    let openNotifier = LiveRTCLocked<Task<Void, Never>?>(nil)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let outcome = afterOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
      #expect(outcome == nil)
      let task = Task.detached {
        let waiter = afterOpen.markReady(\.ready, taking: \.opened)
        #expect(waiter != nil)
        #expect(afterOpen.withLock { $0.ready && $0.opened == nil })
        waiter?.resume()
      }
      openNotifier.withLock { $0 = task }
    }
    await openNotifier.withLock { $0 }?.value
    #expect(afterOpen.markReady(\.ready, taking: \.opened) == nil)

    // Finished after latch still rejects new open waiters with the recorded failure.
    afterOpen.withLock {
      $0.finished = true
      $0.failure = boom
    }
    do {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome = afterOpen.register(continuation, at: \.opened, unlessClosed: \.finished, failure: \.failure, whenReady: \.ready)
        if let outcome { continuation.resume(with: outcome) }
      }
      Issue.record("Expected failure when finished after latch")
    } catch let error as RealtimeClientError {
      #expect(error.errorDescription == "disconnected")
    }
    #expect(afterOpen.withLock { $0.opened == nil })
  }
}
