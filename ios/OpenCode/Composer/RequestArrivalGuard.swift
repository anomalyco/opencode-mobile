import Foundation

/// Holds back answers meant for whatever was on screen before a request
/// took the dock.
nonisolated enum RequestArrivalGuard: Equatable, Sendable {
  case open
  case guarding(requestID: String, until: Date)

  enum Event: Equatable, Sendable {
    case docked(requestID: String, now: Date)
    case interacted(requestID: String)
    case left
  }

  static let window: TimeInterval = 0.8

  func blocks(_ requestID: String, now: Date) -> Bool {
    guard case let .guarding(guarded, until) = self, guarded == requestID else { return false }
    let left = until.timeIntervalSince(now)
    // Clearly more than the window left means the clock was set back.
    return left > 0 && left < Self.window * 2
  }

  func step(_ event: Event) -> Self {
    switch event {
    case let .docked(requestID, now):
      if case let .guarding(guarded, _) = self, guarded == requestID { return self }
      return .guarding(requestID: requestID, until: now.addingTimeInterval(Self.window))
    case let .interacted(requestID):
      if case let .guarding(guarded, _) = self, guarded == requestID { return .open }
      return self
    case .left:
      return .open
    }
  }
}

extension RequestDockFeature.State {
  mutating func arrival(_ event: RequestArrivalGuard.Event) {
    let next = arrivalGuard.step(event)
    if next != arrivalGuard { arrivalGuard = next }
  }
}

extension SessionFeature {
  func guardArrival(_ state: inout State) {
    guard sessionTimers.requestArrivalGuard, let id = state.dockRequestID else { return }
    state.requestDock.arrival(.docked(requestID: id, now: date.now))
  }

  /// Whether `id` took the dock too recently for an answer to be meant for it.
  func holdsAnswer(_ id: String, in state: State) -> Bool {
    let arrivalGuard = state.requestDock.arrivalGuard
    guard case .guarding = arrivalGuard else { return false }
    return arrivalGuard.blocks(id, now: date.now)
  }
}
