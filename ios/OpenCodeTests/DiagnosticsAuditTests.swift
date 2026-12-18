#if !APP_STORE
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct DiagnosticsAuditTests {
  @Test func voiceTimelineOmitsRawErrorMessagesFromReasonsAndExports() async {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/dev/project", updatedAt: .distantPast)
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    let store = TestStore(initialState: state) { VoiceTimeline() } withDependencies: {
      $0.diagnostics.voice = { name, sessionID, detail, excerpt in
        recorder.recordVoice(name, sessionID: sessionID, detail: detail, excerpt: excerpt)
      }
    }

    await store.send(.callEnded(errorMessage: "Raw end detail https://secret.example/end"))
    await store.send(.callEnded(errorMessage: nil))
    await store.send(.workFailed(callID: "c1", message: "Worker failed for Secret Project Title"))
    await store.send(.delegatorFinished(
      callID: "c2",
      .failure(OpenCodeClientError(message: "Server said https://internal.example/delegator", statusCode: 502, attempts: 2))
    ))
    await store.send(.sessionDelegatorAdmissionFailed(
      callID: "c3",
      OpenCodeClientError(message: "Cannot open “Secret Roadmap Title” at https://box.example/x")
    ))
    await store.send(.callEvent(.serviceError("Provider raw-err-token-999 at https://api.example/v1")))

    let events = recorder.snapshot()
    #expect(events.map(\.name) == [
      "voice_call_ended",
      "voice_call_ended",
      "voice_work_failed",
      "voice_delegator_failed",
      "voice_session_delegator_failed",
      "voice_service_error",
    ])
    #expect(events.map(\.reason) == [
      "error=failed",
      nil,
      "callID=c1",
      "callID=c2 error=HTTP 502, after 2 attempts",
      "callID=c3 error=client error",
      nil,
    ])

    let exported = String(decoding: recorder.exportJSON(), as: UTF8.self) + "\n" + recorder.exportText()
    for leaked in [
      "secret.example",
      "Secret Project Title",
      "internal.example",
      "Secret Roadmap Title",
      "box.example",
      "raw-err-token-999",
      "api.example",
    ] {
      #expect(!exported.contains(leaked), "Leaked \(leaked)")
    }
  }
}
#endif
