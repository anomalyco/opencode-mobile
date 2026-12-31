import Foundation
import Synchronization

/// Which pushes are shown and which were cleared, so late or repeated deliveries
/// land in the order the server sent them. Keys are `<ref>:<id>`: an id is unique
/// only per server. Also remembers each key's `UNNotificationRequest.identifier`s
/// because APNs cannot carry a collapse ID for an encrypted notification.
nonisolated struct PushLedger: Codable, Equatable, Sendable {
  /// Key → the `time` of the message shown under it.
  var shown: [String: Int64] = [:]
  /// Key → the `time` of the latest clear for it.
  var cleared: [String: Int64] = [:]
  /// Key → when its entry was last written on this phone, for forgetting.
  var written: [String: Int64] = [:]
  /// Key → delivered `UNNotificationRequest.identifier`s to remove on replace or clear.
  var requestIDs: [String: [String]] = [:]

  /// The contract asks for an hour; a day also covers a notification left in Notification Center.
  static let keepMilliseconds: Int64 = 24 * 60 * 60 * 1000
  static let storageKey = "push-notification-ledger"
  private static let lock = Mutex(())

  /// Records a message and returns whether to show it plus any earlier request IDs it replaces.
  mutating func message(key: String, time: Int64, requestID: String? = nil, now: Int64) -> (show: Bool, replaced: [String]) {
    prune(now: now)
    if isStale(key: key, time: time) {
      if let requestID {
        var existing = requestIDs[key] ?? []
        if !existing.contains(requestID) { existing.append(requestID) }
        requestIDs[key] = existing
      }
      return (false, [])
    }
    let replaced = (requestIDs[key] ?? []).filter { $0 != requestID }
    shown[key] = time
    written[key] = now
    if let requestID {
      requestIDs[key] = [requestID]
    }
    return (true, replaced)
  }

  /// Records a clear and returns whether to remove the notification plus its known request IDs.
  mutating func clear(key: String, time: Int64, now: Int64) -> (remove: Bool, requestIDs: [String]) {
    prune(now: now)
    let latest = max(time, cleared[key] ?? time)
    cleared[key] = latest
    written[key] = now
    if let shownAt = shown[key], shownAt > time {
      return (false, [])
    }
    shown[key] = nil
    let removed = requestIDs.removeValue(forKey: key) ?? []
    return (true, removed)
  }

  /// True when a message at `time` is older than what is shown or not later than a clear.
  func isStale(key: String, time: Int64) -> Bool {
    if let clearedAt = cleared[key], clearedAt >= time { return true }
    if let shownAt = shown[key], shownAt > time { return true }
    return false
  }

  private mutating func prune(now: Int64) {
    var stale: [String] = []
    for (key, timestamp) in written {
      if now - timestamp > Self.keepMilliseconds {
        stale.append(key)
      }
    }
    for key in stale {
      shown[key] = nil
      cleared[key] = nil
      written[key] = nil
      requestIDs[key] = nil
    }
  }

  static func nowMilliseconds() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }

  static func load(from defaults: UserDefaults? = AppBadgeLedger.groupDefaults) -> PushLedger {
    guard let defaults, let data = defaults.data(forKey: storageKey),
          let ledger = try? JSONDecoder().decode(PushLedger.self, from: data) else {
      return PushLedger()
    }
    return ledger
  }

  static func update<T>(
    in defaults: UserDefaults? = AppBadgeLedger.groupDefaults,
    _ change: (inout PushLedger) -> T
  ) -> T {
    lock.withLock { _ in
      let before = load(from: defaults)
      var next = before
      let result = change(&next)
      if next != before, let defaults, let data = try? JSONEncoder().encode(next) {
        defaults.set(data, forKey: storageKey)
      }
      return result
    }
  }
}
