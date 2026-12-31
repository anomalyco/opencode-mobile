/// The epoch and change version a sync slot stamps its reads with.
nonisolated struct SyncStamp: Equatable, Sendable {
  var epoch: UInt64
  var version: UInt64
}

/// Pure freshness bookkeeping for one background-synced resource.
///
/// A slot records the stamp of the copy it can trust (`synced`) and the read
/// in flight (`inFlight`). Its `version` advances on every change and the
/// caller advances its stream `epoch` on reconnect; a read only makes its copy
/// current when the stamp it started with is still the slot's current stamp.
/// Nothing here performs I/O, sleeps, or shares state across threads.
nonisolated struct SyncSlot: Equatable, Sendable {
  nonisolated enum Phase: Equatable, Sendable {
    case idle(synced: SyncStamp?)
    case inFlight(started: SyncStamp, synced: SyncStamp?)
  }

  nonisolated enum Begin: Equatable, Sendable {
    case current
    case join
    case start(SyncStamp)
  }

  nonisolated enum Finish: Equatable, Sendable {
    case current
    case stale
    case failed
    case ignored
  }

  private(set) var phase: Phase
  private(set) var version: UInt64

  init(synced: SyncStamp? = nil, version: UInt64 = 0) {
    phase = .idle(synced: synced)
    self.version = version
  }

  var synced: SyncStamp? {
    switch phase {
    case let .idle(synced), let .inFlight(_, synced):
      synced
    }
  }

  var started: SyncStamp? {
    if case let .inFlight(started, _) = phase { started } else { nil }
  }

  var isInFlight: Bool {
    if case .inFlight = phase { true } else { false }
  }

  /// Whether the trusted copy was read for this epoch at the latest version.
  func isCurrent(epoch: UInt64) -> Bool {
    synced == SyncStamp(epoch: epoch, version: version)
  }

  /// A change arrived: the next read must start at this version, and a read
  /// already in flight can no longer make its copy current.
  mutating func markDirty() {
    version &+= 1
  }

  /// What a caller must do to make the copy current for `epoch`: skip, join
  /// the read already in flight, or start one at the returned stamp.
  mutating func begin(epoch: UInt64) -> Begin {
    let stamp = SyncStamp(epoch: epoch, version: version)
    if isInFlight { return .join }
    if synced == stamp { return .current }
    phase = .inFlight(started: stamp, synced: synced)
    return .start(stamp)
  }

  /// Finishes the read started at `started`.
  ///
  /// A successful read records its own stamp as synced, so a copy read before
  /// a dirty mark or epoch change is never trusted as current; a failure keeps
  /// whatever was trusted before.
  @discardableResult
  mutating func finish(started: SyncStamp, succeeded: Bool, epoch: UInt64) -> Finish {
    guard case let .inFlight(active, prior) = phase, active == started else { return .ignored }
    guard succeeded else {
      phase = .idle(synced: prior)
      return .failed
    }
    phase = .idle(synced: started)
    return started == SyncStamp(epoch: epoch, version: version) ? .current : .stale
  }

  /// Abandons the read in flight, keeping any previously trusted copy.
  mutating func cancel() {
    guard case let .inFlight(_, prior) = phase else { return }
    phase = .idle(synced: prior)
  }

  /// Forgets trust (an opened screen or disk-restored copy owns the resource)
  /// and moves the version past any read that was in flight.
  mutating func invalidate() {
    version &+= 1
    phase = .idle(synced: nil)
  }
}
