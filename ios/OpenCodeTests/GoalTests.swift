import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
private let root = OpenCodeSession(id: "ses_root", title: "Root", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 100))
nonisolated private let goal = OpenCodeGoal(objective: "Ship it", status: .active)

/// The session's goal: its event and read, the panel's commands, and the glyph.
struct GoalTests {
  @Test func goalChangedDecodesEachStatusAndAClear() throws {
    func decode(_ data: String) throws -> OpenCodeServerEvent? {
      let frame = #"{"type":"rpc.opencode.goal.changed","data":"# + data + "}"
      return try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: JSONDecoder())
    }
    #expect(try decode(#"{"sessionID":"ses_root","goal":{"objective":"Ship it","status":"active"}}"#)
      == .goalChanged(sessionID: "ses_root", goal))
    #expect(try decode(#"{"sessionID":"ses_root","goal":{"objective":"Ship it","status":"complete","reason":"Done"}}"#)
      == .goalChanged(sessionID: "ses_root", OpenCodeGoal(objective: "Ship it", status: .complete, reason: "Done")))
    #expect(try decode(#"{"sessionID":"ses_root"}"#) == .goalChanged(sessionID: "ses_root", nil))
    #expect(try decode(#"{"sessionID":"ses_root","goal":{"objective":"Ship it","status":"later"}}"#)
      == .goalChanged(sessionID: "ses_root", nil))
  }

  @Test func goalReadPostsTheSessionToTheGoalPlugin() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"output":{"objective":"Ship it","status":"active"}}"#)
    }
    defer { fixture.close() }

    let read = try await OpenCodeClient.liveValue.goal(fixture.server, "/project", "ses_root")

    #expect(read == goal)
    #expect(fixture.requests.map(\.route) == ["POST /api/rpc/opencode.goal/get"])
    #expect(fixture.requests.first?.queryItems == [URLQueryItem(name: "location[directory]", value: "/project")])
  }

  @Test func goalEventsSetTheGoalAndItsButtonsSendTheGoalCommand() async {
    let sent = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: SessionFeature.State(server: server, session: root)) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.openCodeClient.sendCommand = { _, id, name, text, _, _ in sent.withValue { $0.append("\(id) /\(name) \(text)") } }
    }

    await store.send(.goalChanged(sessionID: root.id, goal)) { $0.goal = goal }
    await store.send(.goalChanged(sessionID: "ses_elsewhere", nil))
    await store.send(.goalCommandTapped(.pause)) { $0.isSendingGoalCommand = true }
    await store.receive(.goalCommandFinished(sessionID: root.id, failed: false)) { $0.isSendingGoalCommand = false }
    #expect(sent.value == ["ses_root /goal pause"])
    #expect(haptics.value == ["tap"])
  }

  @Test func aFailedGoalCommandSaysSo() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: root)) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(LockIsolated([]))
      $0.uuid = .incrementing
      $0.openCodeClient.sendCommand = { _, _, _, _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Down") }
    }
    // `items` mints a new revision on every change.
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.goalCommandTapped(.clear)) { $0.isSendingGoalCommand = true }
    await store.receive(.goalCommandFinished(sessionID: root.id, failed: true)) { $0.isSendingGoalCommand = false }
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t update the goal"))
  }

  /// A server that just restarted fails the goal read until its plugins load.
  @Test func aGoalReadThatFailsRightAfterARestartIsTriedAgain() async {
    var state = SessionFeature.State(server: server, session: root)
    state.hasRenderedFirstContentFrame = true
    state.streamIsHealthy = true
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .reconnect)
    let tries = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.runningJobs = { _, _ in [] }
      $0.openCodeClient.goal = { _, _, _ throws(OpenCodeClientError) in
        let attempt = tries.withValue { $0 += 1; return $0 }
        if attempt == 1 { throw OpenCodeClientError(message: "RPC is unavailable") }
        return goal
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.eventStreamConnected(server))
    await store.receive(.goalChanged(sessionID: root.id, goal)) { $0.goal = goal }
    #expect(tries.value == 2)
  }

  @Test func theGlyphRestsOncePausedOrReachedAndUnderReduceMotion() {
    func rests(_ glyph: GoalTargetGlyph, after seconds: Double) -> Bool {
      for _ in 0..<Int(seconds * 60) {
        glyph.step(1.0 / 60)
        _ = glyph.fill(GyroCell.seven)
      }
      return glyph.isResting
    }
    let glyph = GoalTargetGlyph(.active)
    #expect(!rests(glyph, after: 5))
    glyph.set(.paused)
    #expect(!rests(glyph, after: 0.2))
    #expect(rests(glyph, after: 3))
    glyph.set(.complete)
    #expect(!rests(glyph, after: 0.5))
    #expect(rests(glyph, after: 3))
    #expect(rests(GoalTargetGlyph(.active, reduceMotion: true), after: 0.1))
  }
}
