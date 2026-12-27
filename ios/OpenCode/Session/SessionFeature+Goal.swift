import ComposableArchitecture
import Foundation

/// What the goal panel's buttons send as `/goal`'s text.
nonisolated enum GoalCommand: String, Equatable, Sendable { case pause, resume, clear }

// The session's goal: read with the jobs, then kept by `goalChanged`. The
// server owns the goal and its loop.
extension SessionFeature {
  /// Tries for the goal: the first, then retries after 1 s and 2 s.
  nonisolated static let goalAttempts = 3

  func readGoal(_ state: State) -> Effect<Action> {
    guard let session = state.session else { return .none }
    let server = state.server
    let known = state.goal
    return .run { send in
      // A server that just started answers before its plugins load.
      for attempt in 1...Self.goalAttempts {
        do throws(OpenCodeClientError) {
          let goal = try await openCodeClient.goal(server, session.directory, session.id)
          guard !Task.isCancelled else { return }
          if goal != known { await send(.goalChanged(sessionID: session.id, goal)) }
          return
        } catch {
          guard !Task.isCancelled else { return }
          if attempt == Self.goalAttempts {
            AppLog.network.notice("Couldn’t read the goal: \(error.logSummary)")
            return
          }
        }
        try await clock.sleep(for: .seconds(1 << (attempt - 1)))
      }
    }
    .cancellable(id: CancelID.goal, cancelInFlight: true)
  }

  func reduceGoal(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .goalChanged(sessionID, goal):
      guard state.session?.id == sessionID else { return .none }
      if state.goal != goal { state.goal = goal }
      return .cancel(id: CancelID.goal)

    case let .goalCommandTapped(command):
      guard let sessionID = state.session?.id, !state.isSendingGoalCommand else { return .none }
      haptics.play(.tap)
      state.isSendingGoalCommand = true
      let server = state.server
      return .run { send in
        do throws(OpenCodeClientError) {
          try await openCodeClient.sendCommand(server, sessionID, "goal", command.rawValue, OpenCodeAutocompleteMentions(), .steer)
          await send(.goalCommandFinished(sessionID: sessionID, failed: false))
        } catch {
          AppLog.network.notice("Couldn’t send the goal command: \(error.logSummary)")
          await send(.goalCommandFinished(sessionID: sessionID, failed: true))
        }
      }

    case let .goalCommandFinished(sessionID, failed):
      guard state.session?.id == sessionID else { return .none }
      state.isSendingGoalCommand = false
      guard failed else { return .none }
      haptics.play(.error)
      appendInfo(&state, "Couldn’t update the goal")
      return .none

    default:
      passes = true
      return .none
    }
  }
}
