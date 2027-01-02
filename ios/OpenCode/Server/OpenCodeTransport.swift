import Dependencies
import Foundation
import Synchronization

/// Session pools behind the live client. Tests can supply URLProtocol-backed
/// sessions without production flags or changing request/delegate behavior.
/// Read a pool where the task is made (`transport.pools(for: server)` for
/// cache-bearing request pools, `transport.media` etc. for uncached ones),
/// never keep one: `reset` swaps in fresh ones.
nonisolated struct OpenCodeTransport: Sendable {
  struct Pools: Sendable {
    var request: URLSession
    var measuredRequest: URLSession
    var media: URLSession
    var longPoll: URLSession
    var eventStream: URLSession
  }

  private let current: @Sendable () -> Pools
  private let select: @Sendable (OpenCodeServer) -> Pools
  /// Swaps every pool for a fresh one, so the next task opens a new
  /// connection instead of queueing behind sockets a sleep or a route
  /// change left wedged. Tasks already running finish on the old pool.
  let reset: @Sendable () -> Void

  var request: URLSession { current().request }
  var measuredRequest: URLSession { current().measuredRequest }
  var media: URLSession { current().media }
  var longPoll: URLSession { current().longPoll }
  var eventStream: URLSession { current().eventStream }

  /// Request pools whose cache belongs to `server`'s authorization. Rotating
  /// pools atomically switch to a fresh generation first, so a request can
  /// only read and fill its own authorization's cache.
  func pools(for server: OpenCodeServer) -> Pools {
    select(server)
  }

  /// Fixed pools that never reset.
  init(_ pools: Pools) {
    current = { pools }
    select = { _ in pools }
    reset = {}
  }

  init(_ rotating: RotatingPools) {
    current = { rotating.current }
    select = { rotating.pools(for: $0) }
    reset = { rotating.reset() }
  }
}

/// The live pools: dedicated sessions (never `URLSession.shared`), swapped
/// on `reset`. A retired pool is invalidated a moment later with
/// `finishTasksAndInvalidate`, never `invalidateAndCancel`: a cancelled
/// POST reads as cancellation, which nothing retries or reconciles, so a
/// send or a form reply in flight must finish (or time out) on its own.
nonisolated final class RotatingPools: Sendable {
  /// Room for a burst of reads beside a few slow ones; the system default
  /// of six per host let six requests hung on a dead socket hold up the rest.
  static let connectionsPerHost = 12
  /// Long enough for a task made from a pool read just before the swap to
  /// be created on it before it's invalidated.
  static let retireDelay: Duration = .seconds(2)
  /// In-memory ceiling for API responses kept across pool rotations.
  static let responseCacheMemoryCapacity = 16 * 1024 * 1024

  /// The pools behind `OpenCodeTransport.liveValue` and the app's cache
  /// lifecycle calls.
  static let live = RotatingPools()

  /// The credentials and custom headers whose responses may live in one
  /// generation's cache. URLSession keys cached entries by URL alone, so a
  /// different authorization must never read or fill the same cache.
  struct ResponseCacheAuthorization: Equatable, Sendable {
    var basicAuthorization: String?
    var headers: [OpenCodeServer.Header]

    init(_ server: OpenCodeServer) {
      basicAuthorization = server.basicAuthorization
      headers = server.headers
    }
  }

  /// One pool generation and the cache only its request sessions use. A
  /// plain `reset` swaps the sessions but keeps the cache (same authorization,
  /// so ETag/304 stays warm); an authorization change or removal replaces
  /// both and detaches the old generation.
  private struct Generation: Sendable {
    var pools: OpenCodeTransport.Pools
    var cache: URLCache
    var authorization: ResponseCacheAuthorization?
  }

  private let generation: Mutex<Generation>

  init() {
    generation = Mutex(Self.make(authorization: nil))
  }

  var current: OpenCodeTransport.Pools {
    generation.withLock { $0.pools }
  }

  /// The cache of the current generation.
  var currentResponseCache: URLCache {
    generation.withLock { $0.cache }
  }

  /// The cache of the app's live generation.
  static var responseCache: URLCache { live.currentResponseCache }

  /// Makes the current generation safe for `server`: when its authorization
  /// differs from the one that populated the cache, atomically replaces both
  /// the pools and the cache first. In-flight requests keep their old session
  /// and cache, so a late response can only land in a detached cache.
  func pools(for server: OpenCodeServer) -> OpenCodeTransport.Pools {
    if server.hasP2P { P2pClient.registerLive(server) }
    let authorization = ResponseCacheAuthorization(server)
    let switched: (pools: OpenCodeTransport.Pools, retired: Generation?) = generation.withLock { state in
      guard state.authorization != authorization else { return (state.pools, nil) }
      let retired = state
      let next = Self.make(authorization: authorization)
      state = next
      return (next.pools, retired)
    }
    if let retired = switched.retired {
      detach(retired, clearingCache: true)
    }
    return switched.pools
  }

  /// Drops cached responses unless `server`'s authorization populated them.
  func discardResponseCache(unlessAuthorizedLike server: OpenCodeServer) {
    _ = pools(for: server)
  }

  /// Drops every cached response and forgets the authorization that owned it.
  func clearResponseCache() {
    let retired = generation.withLock { state -> Generation in
      let retired = state
      state = Self.make(authorization: nil)
      return retired
    }
    detach(retired, clearingCache: true)
  }

  /// Static façade for feature code, acting on the app's live pools.
  static func prepareResponseCache(for server: OpenCodeServer) {
    _ = live.pools(for: server)
  }

  static func discardResponseCache(unlessAuthorizedLike server: OpenCodeServer) {
    live.discardResponseCache(unlessAuthorizedLike: server)
  }

  static func clearResponseCache() {
    live.clearResponseCache()
  }

  func reset() {
    let retired = generation.withLock { state -> OpenCodeTransport.Pools in
      let retired = state.pools
      state = Self.make(authorization: state.authorization, cache: state.cache)
      return retired
    }
    retire(retired)
  }

  private func detach(_ retired: Generation, clearingCache: Bool) {
    if clearingCache { retired.cache.removeAllCachedResponses() }
    retire(retired.pools, clearing: clearingCache ? retired.cache : nil)
  }

  private func retire(_ pools: OpenCodeTransport.Pools, clearing cache: URLCache? = nil) {
    Task.detached {
      try? await Task.sleep(for: Self.retireDelay)
      for session in [pools.request, pools.measuredRequest, pools.media, pools.longPoll, pools.eventStream] {
        session.finishTasksAndInvalidate()
      }
      cache?.removeAllCachedResponses()
    }
  }

  private static func make(authorization: ResponseCacheAuthorization?) -> Generation {
    make(authorization: authorization, cache: URLCache(memoryCapacity: responseCacheMemoryCapacity, diskCapacity: 0))
  }

  private static func make(authorization: ResponseCacheAuthorization?, cache: URLCache) -> Generation {
    let request = URLSessionConfiguration.default
    request.httpMaximumConnectionsPerHost = connectionsPerHost
    request.waitsForConnectivity = false
    request.urlCache = cache
    request.requestCachePolicy = .useProtocolCachePolicy
    P2pURLProtocol.install(on: request)
    let stream = uncached(.default)
    // Server heartbeats reset the idle interval, not a total stream deadline.
    stream.timeoutIntervalForRequest = 90
    let media = uncached(.ephemeral)
    // Header probes, pixel reads, downloads and other media share these slots;
    // the old probe pool allowed 8 so a burst never sat behind slow reads.
    media.httpMaximumConnectionsPerHost = connectionsPerHost
    media.timeoutIntervalForRequest = 20
    return Generation(
      pools: OpenCodeTransport.Pools(
        request: URLSession(configuration: request),
        measuredRequest: URLSession(configuration: request),
        media: URLSession(configuration: media),
        longPoll: URLSession(configuration: uncached(.default)),
        eventStream: URLSession(configuration: stream)
      ),
      cache: cache,
      authorization: authorization
    )
  }

  /// Every pool but the request pools starts here: no `URLCache` (not even the
  /// `URLCache.shared` a default configuration inherits), and reload ignoring
  /// the local cache.
  private static func uncached(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    P2pURLProtocol.install(on: configuration)
    return configuration
  }
}

nonisolated extension OpenCodeTransport: DependencyKey {
  static let liveValue = Self(RotatingPools.live)

  static let testValue = Self(Pools(
    request: .shared,
    measuredRequest: .shared,
    media: .shared,
    longPoll: .shared,
    eventStream: .shared
  ))
}

nonisolated extension DependencyValues {
  var openCodeTransport: OpenCodeTransport {
    get { self[OpenCodeTransport.self] }
    set { self[OpenCodeTransport.self] = newValue }
  }
}
