import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct VoiceAuditTests {
  @Test func waitForSessionPropagatesWaitFailureWithoutReadingTranscript() async throws {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_wait", title: "Build", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let transcriptCalls = LockIsolated(0)
    let waits = LockIsolated<[(String, Bool)]>([])
    var client = OpenCodeClient.testValue
    client.getSession = { _, _ in session }
    client.waitForIdle = { _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Session not found", statusCode: 404)
    }
    client.transcript = { _, _, _ in
      transcriptCalls.withValue { $0 += 1 }
      return []
    }
    let workspace = VoiceDelegatorWorkspace(
      client: client,
      start: .init(server: server, viewing: session, draftDirectory: session.directory, draftModel: nil, transcriptDelta: [], explained: []),
      effects: .init(
        open: { _ in },
        explained: { _ in },
        waiting: { id, isWaiting in waits.withValue { $0.append((id, isWaiting)) } },
        note: { _ in }
      )
    )
    let output = await workspace.run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    #expect(json["error"] as? String == "Session not found")
    #expect(json["finished"] == nil)
    #expect(transcriptCalls.value == 0)
    #expect(waits.value.map(\.0) == [session.id, session.id])
    #expect(waits.value.map(\.1) == [true, false])
  }
}
