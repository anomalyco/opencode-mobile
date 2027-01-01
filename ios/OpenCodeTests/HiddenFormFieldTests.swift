import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Hidden form fields are never asked, and their defaults still answer.
@MainActor
struct HiddenFormFieldTests {
  private func decode(_ fields: String) throws -> OpenCodeFormRequest {
    let json = #"{"id":"frm_1","sessionID":"ses_1","title":"Connect","fields":\#(fields)}"#
    return try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(json.utf8))
  }

  @Test func hiddenFieldsAreSkippedAndPlaceholdersDecode() throws {
    let form = try decode(#"""
    [{"key":"client","type":"string","hidden":true,"default":"app"},
     {"key":"name","type":"string","hidden":false,"placeholder":"Your name"},
     {"key":"team","type":"string"}]
    """#)
    #expect(form.activeFields(answers: form.defaultAnswers).map(\.key) == ["name", "team"])
    #expect(form.askedFields.map(\.key) == ["name", "team"])
    #expect(form.askedFields.map(\.placeholder) == ["Your name", nil])
  }

  @Test func aHiddenFieldsDefaultStillAnswers() throws {
    let form = try decode(#"""
    [{"key":"client","type":"string","hidden":true,"required":true,"default":"app"},
     {"key":"name","type":"string","required":true}]
    """#)
    let expected: [String: OpenCodeFormValue] = ["client": .string("app"), "name": .string("Sam")]
    #expect(try form.validatedAnswer(["client": .string("app"), "name": .string("Sam")]).get() == expected)
    #expect(try form.validatedAnswer(["name": .string("Sam")]).get() == expected)
    #expect(try form.validatedAnswer(["client": .string("other"), "name": .string("Sam")]).get()["client"] == .string("other"))
  }

  @Test func validationPointsAtTheAskedField() throws {
    let form = try decode(#"""
    [{"key":"client","type":"string","hidden":true,"required":true},
     {"key":"name","type":"string","required":true}]
    """#)
    #expect(form.validatedAnswer([:]) == .failure(.init(message: "Required", fieldIndex: 0)))
  }

  @Test func conditionsStillReadHiddenFields() throws {
    let form = try decode(#"""
    [{"key":"mode","type":"string","hidden":true,"default":"cloud"},
     {"key":"region","type":"string","when":[{"key":"mode","op":"eq","value":"cloud"}]},
     {"key":"token","type":"string","hidden":true,"default":"t","when":[{"key":"region","op":"eq","value":"eu"}]}]
    """#)
    #expect(form.activeFields(answers: [:]).map(\.key) == ["region"])
    #expect(try form.validatedAnswer(["region": .string("eu")]).get()
      == ["mode": .string("cloud"), "region": .string("eu"), "token": .string("t")])
    #expect(try form.validatedAnswer(["region": .string("us")]).get()
      == ["mode": .string("cloud"), "region": .string("us")])
  }

  @Test func anExternalStepIsNeverHidden() throws {
    let form = try decode(#"[{"key":"step","type":"external","hidden":true,"url":"https://example.com"}]"#)
    #expect(form.activeFields(answers: form.defaultAnswers).map(\.key) == ["step"])
  }

  @Test func oneAskedFieldBesideHiddenOnesFitsTheDock() throws {
    let form = try decode(#"[{"key":"client","type":"string","hidden":true,"default":"app"},{"key":"name","type":"string"}]"#)
    #expect(form.fitsDock)
    let dock = RequestDockFeature.State(formRequests: [form], formAnswers: [form.id: form.defaultAnswers])
    #expect(dock.dockedFormPage?.field?.key == "name")
    #expect(try !decode(#"[{"key":"client","type":"string","hidden":true}]"#).fitsDock)
  }

  private let session = OpenCodeSession(
    id: "ses_1", title: "Connect", projectID: "proj", directory: "/tmp/connect", updatedAt: .now
  )

  private func dockState(for form: OpenCodeFormRequest) -> SessionFeature.State {
    var state = SessionFeature.State(
      server: .init(url: "http://127.0.0.1:4105", username: "", password: ""),
      session: session,
      cachedItems: []
    )
    state.formRequests = [form]
    state.formAnswers[form.id] = form.defaultAnswers
    state.beginAnswering()
    return state
  }

  @Test func aSoleFieldHiddenByAHiddenDefaultOpensTheSheetAndSendsTheDefault() async throws {
    let form = try decode(#"""
    [{"key":"enabled","type":"boolean","hidden":true,"default":false},
     {"key":"label","type":"string","when":[{"key":"enabled","op":"eq","value":true}]}]
    """#)
    #expect(!form.fitsDock)
    #expect(form.activeFields(answers: form.defaultAnswers).isEmpty)
    let sent = LockIsolated<[String: OpenCodeFormValue]>([:])
    let store = TestStore(initialState: dockState(for: form)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        #expect(sessionID == "ses_1")
        #expect(formID == "frm_1")
        sent.setValue(answer)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.requestBar == .decline(.dismiss))
    await store.send(.formSubmitTapped(form.id))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["enabled": .boolean(false)])
  }

  @Test func anOptionalDockedFieldCanBeSentWithoutAnAnswer() async throws {
    let form = try decode(#"""
    [{"key":"client","type":"string","hidden":true,"default":"app"},
     {"key":"name","type":"string"}]
    """#)
    #expect(form.fitsDock)
    let sent = LockIsolated<[String: OpenCodeFormValue]>([:])
    let store = TestStore(initialState: dockState(for: form)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        #expect(sessionID == "ses_1")
        #expect(formID == "frm_1")
        sent.setValue(answer)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: true, isCustom: false))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["client": .string("app")])
  }

  @Test func anOptionalNumberWithInvalidInputCannotBeSentAsOmitted() async throws {
    let form = try decode(#"[{"key":"count","type":"integer"}]"#)
    #expect(form.fitsDock)
    let sent = LockIsolated<[[String: OpenCodeFormValue]]>([])
    let store = TestStore(initialState: dockState(for: form)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.withValue { $0.append(answer) } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.requestBar?.isReady == true)
    await store.send(\.binding.draft, "12")
    #expect(store.state.formAnswers[form.id]?["count"] == .number(12))
    #expect(store.state.requestBar?.isReady == true)

    await store.send(\.binding.draft, "12x")
    #expect(store.state.formAnswers[form.id]?["count"] == nil)
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: false, isCustom: false))
    await store.send(.sendTapped)
    await store.send(.commandReturnTapped)
    await store.send(.formSubmitTapped(form.id))
    #expect(store.state.respondingRequestIDs.isEmpty)
    #expect(sent.value.isEmpty)

    // Clearing the draft omits the optional field instead of sending "12x".
    await store.send(\.binding.draft, "  ")
    #expect(store.state.requestBar?.isReady == true)
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == [[String: OpenCodeFormValue]()])
  }
}
