import Foundation

/// The HTTP caches earlier builds kept API responses in: the `http-cache`
/// directory and the files of the default `URLCache.shared`. The app and the
/// share extension each have their own sandbox, so each removes its own.
nonisolated enum LegacyResponseCache {
  /// What `URLCache` writes in `Caches/<bundle ID>`. The directory also
  /// holds Metal's and WebKit's caches, which stay.
  private static let sharedCacheItems = ["Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData"]

  /// Removes those caches from `caches`. Already gone is the usual case.
  /// Returns the items that could not be removed.
  @discardableResult
  static func remove(in caches: URL, bundleID: String?) -> [any Error] {
    var items = [caches.appending(component: "http-cache", directoryHint: .isDirectory)]
    if let bundleID, !bundleID.isEmpty {
      let shared = caches.appending(component: bundleID, directoryHint: .isDirectory)
      items += sharedCacheItems.map { shared.appending(component: $0) }
    }
    var failures: [any Error] = []
    for item in items {
      do {
        try FileManager.default.removeItem(at: item)
      } catch {
        guard (error as? CocoaError)?.code != .fileNoSuchFile else { continue }
        failures.append(error)
      }
    }
    return failures
  }
}
