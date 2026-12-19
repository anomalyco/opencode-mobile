import Foundation
import Synchronization

/// One early off-main read of a disk cache, taken by the first `load`. A write
/// or removal first discards it, and a read that found nothing (a missing or
/// still-protected file) isn't used, so `load` reads the file itself then:
/// a prefetch never hands the store an older or emptier cache than a direct
/// read would (the cold-storage invariant in docs/performance.md).
nonisolated final class EarlyCachePrefetch<Value: Sendable>: Sendable {
  private struct State {
    var started = false
    var spent = false
    var value: Value?
  }

  private let state = Mutex(State())
  private let done = DispatchGroup()

  func start(_ read: @escaping @Sendable () -> Value?) {
    let begins = state.withLock { state -> Bool in
      guard !state.started, !state.spent else { return false }
      state.started = true
      done.enter()
      return true
    }
    guard begins else { return }
    // The main thread may wait for it in `take`.
    DispatchQueue.global(qos: .userInteractive).async {
      let value = read()
      self.state.withLock { state in
        if !state.spent { state.value = value }
      }
      self.done.leave()
    }
  }

  func take() -> Value? {
    let waits = state.withLock { state -> Bool in
      defer { if !state.started { state.spent = true } }
      return state.started && !state.spent
    }
    guard waits else { return nil }
    done.wait()
    return state.withLock { state in
      defer {
        state.spent = true
        state.value = nil
      }
      return state.value
    }
  }

  func discard() {
    state.withLock { state in
      state.spent = true
      state.value = nil
    }
  }
}

/// Off-main cold-launch prefetch for `cachedHomeSnapshots` (`home-snapshots.json`),
/// matching `transcriptCachePersistence.prefetch()`.
nonisolated enum HomeSnapshotCache {
  static let url: URL = .cachesDirectory.appending(component: "home-snapshots.json")
  static let prefetch = EarlyCachePrefetch<[String: CachedHomeSnapshot]>()

  static func startPrefetch() {
    prefetch.start {
      guard let data = try? Data(contentsOf: url) else { return nil }
      return try? JSONDecoder().decode([String: CachedHomeSnapshot].self, from: data)
    }
  }
}
