import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A tap meant for what was on screen never answers the request that just
/// took its place.
@MainActor
struct RequestArrivalGuardTests {
  private let session = OpenCodeSession(id: "ses_guard", title: "Guard", projectID: "proj", directory: "/work/guard", updatedAt: .now)
  private let start = Date(timeIntervalSinceReferenceDate: 1_000)
  private let now = LockIsolated(Date(timeIntervalSinceReferenceDate: 1_000))
  private let sent = LockIsolated<[String]>([])

  private func form(_ id: String = "frm_guard", fields: String) -> OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"\#(id)","sessionID":"ses_guard","title":"Questions","metadata":{"kind":"question"},"fields":\#(fields)}"#.utf8))
  }

  private func prefilled(_ id: String = "frm_guard") -> OpenCodeFormRequest {
    form(id, fields: #"[{"key":"q0","type":"string","title":"Pick","default":"A","options":[{"value":"A","label":"A"},{"value":"B","label":"B"}],"custom":true}]"#)
  }

  private var twoQuestions: OpenCodeFormRequest {
    form(fields: #"[{"key":"q0","type":"string","title":"Interface","options":[{"value":"Native","label":"Native"}],"custom":true},{"key":"q1","type":"multiselect","title":"Notes","options":[{"value":"Parking","label":"Parking"}],"custom":true}]"#)
  }

  private var sheetForm: OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_sheet","sessionID":"ses_guard","title":"Form","fields":[{"key":"name","type":"string","title":"Name"},{"key":"note","type":"string","title":"Note"}]}"#.utf8))
  }

  private func permission(_ id: String) -> OpenCodePermissionRequest {
    OpenCodePermissionRequest(id: id, sessionID: "ses_guard", action: "shell", resources: ["rm -rf .lab-output"], save: ["rm *"])
  }

  private var shell: OpenCodePermissionRequest { permission("per_guard") }
  private var next: OpenCodePermissionRequest { permission("per_next") }

  private func at(_ milliseconds: Double) -> Date { start.addingTimeInterval(milliseconds / 1_000) }
  private func advance(to milliseconds: Double) {
    let date = at(milliseconds)
    now.setValue(date)
  }
  private func guarding(_ id: String, from milliseconds: Double = 0) -> RequestArrivalGuard {
    .guarding(requestID: id, until: at(milliseconds).addingTimeInterval(0.8))
  }

  // MARK: Transitions

  @Test func theGuardHoldsOnlyTheRequestThatJustDocked() {
    let held = RequestArrivalGuard.open.step(.docked(requestID: shell.id, now: start))
    #expect(held == guarding(shell.id))
    #expect(held.blocks(shell.id, now: start))
    #expect(held.blocks(shell.id, now: at(799)))
    #expect(!held.blocks(shell.id, now: at(800)))
    #expect(!held.blocks("per_other", now: start))
    #expect(!held.blocks(shell.id, now: at(-60_000)))
    #expect(!RequestArrivalGuard.open.blocks(shell.id, now: start))

    #expect(held.step(.docked(requestID: shell.id, now: at(500))) == held)
    #expect(held.step(.interacted(requestID: "per_other")) == held)
    #expect(held.step(.interacted(requestID: shell.id)) == .open)
    #expect(held.step(.left) == .open)
    #expect(held.step(.docked(requestID: "per_other", now: at(500))) == guarding("per_other", from: 500))
  }

  // MARK: The dock's own reducer

  private func guardedDock() -> RequestDockFeature.State {
    RequestDockFeature.State(
      formRequests: [twoQuestions],
      formAnswers: [twoQuestions.id: twoQuestions.defaultAnswers],
      arrivalGuard: guarding(twoQuestions.id)
    )
  }

  private func guardedPermissionDock() -> RequestDockFeature.State {
    RequestDockFeature.State(permissionRequests: [shell], arrivalGuard: guarding(shell.id))
  }

  @Test func pickingAnAnswerReleasesTheGuard() async {
    let id = twoQuestions.id
    let store = TestStore(initialState: guardedDock()) { RequestDockFeature() }
    await store.send(.formValueChanged(formID: id, key: "q0", value: .string("Native"))) {
      $0.formAnswers[id] = ["q0": .string("Native")]
      $0.arrivalGuard = .open
    }
  }

  @Test func pagingReleasesTheGuardOnlyWhenThePageMoves() async {
    let id = twoQuestions.id
    let store = TestStore(initialState: guardedDock()) { RequestDockFeature() }
    await store.send(.questionPageChanged(requestID: id, index: 2))
    await store.send(.questionPageChanged(requestID: id, index: -1))
    await store.send(.questionPageChanged(requestID: id, index: 0)) {
      $0.questionPageIndices[id] = 0
    }
    await store.send(.questionPageChanged(requestID: id, index: 1)) {
      $0.questionPageIndices[id] = 1
      $0.arrivalGuard = .open
    }

    var sending = guardedDock()
    sending.respondingRequestIDs = [id]
    let responding = TestStore(initialState: sending) { RequestDockFeature() }
    await responding.send(.questionPageChanged(requestID: id, index: 1))
    await responding.send(.formValueChanged(formID: id, key: "q0", value: .string("Native")))

    let other = TestStore(initialState: guardedPermissionDock()) { RequestDockFeature() }
    await other.send(.questionPageChanged(requestID: shell.id, index: 1))
  }

  @Test func anAnswerForAnUnknownFormKeepsTheGuard() async {
    let store = TestStore(initialState: guardedPermissionDock()) { RequestDockFeature() }
    await store.send(.formValueChanged(formID: shell.id, key: "q0", value: .string("Native")))
  }

  // MARK: The session

  private func state(forms: [OpenCodeFormRequest] = [], permissions: [OpenCodePermissionRequest] = [], answering: Bool = false) -> SessionFeature.State {
    var state = SessionFeature.State(server: .init(url: "http://127.0.0.1:4105", username: "", password: ""), session: session, cachedItems: [])
    state.formRequests = forms
    state.permissionRequests = permissions
    for form in forms { state.formAnswers[form.id] = form.defaultAnswers }
    if answering { state.beginAnswering() }
    return state
  }

  private func makeStore(_ initial: SessionFeature.State, waiting: [OpenCodePermissionRequest] = []) -> TestStoreOf<SessionFeature> {
    let now = self.now
    let sent = self.sent
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.date = DateGenerator { now.value }
      $0.sessionTimers.requestArrivalGuard = true
      $0.openCodeClient.replyPermission = { _, _, id, reply, _ in sent.withValue { $0.append("\(id):\(reply.rawValue)") } }
      $0.openCodeClient.replyForm = { _, _, id, _ in sent.withValue { $0.append(id) } }
      $0.openCodeClient.cancelForm = { _, _, id, _ in sent.withValue { $0.append("\(id):cancel") } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: waiting, forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func loaded(_ permissions: [OpenCodePermissionRequest] = [], forms: [OpenCodeFormRequest] = []) -> SessionFeature.Action {
    .pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: permissions, forms: forms)))
  }

  @Test func aNewPermissionIgnoresApprovalsForItsFirstMoment() async {
    let store = makeStore(state())
    await store.send(loaded([shell]))
    #expect(store.state.requestDock.arrivalGuard == guarding(shell.id))
    await store.send(.permissionReplyTapped(shell.id, .once))
    advance(to: 500)
    await store.send(loaded([shell]))
    advance(to: 799)
    await store.send(.permissionReplyTapped(shell.id, .always))
    await store.send(.sendTapped)
    #expect(store.state.respondingRequestIDs.isEmpty)
    #expect(sent.value.isEmpty)

    advance(to: 800)
    await store.send(.permissionReplyTapped(shell.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["per_guard:once"])
    #expect(store.state.requestDock.arrivalGuard == .open)
  }

  @Test func theNextQueuedRequestGetsItsOwnGuard() async {
    let store = makeStore(state(permissions: [shell, next], answering: true), waiting: [next])
    await store.send(.permissionReplyTapped(shell.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(store.state.dockRequestID == next.id)
    #expect(store.state.requestDock.arrivalGuard == guarding(next.id))
    await store.send(.permissionReplyTapped(next.id, .once))
    #expect(store.state.respondingRequestIDs.isEmpty)

    advance(to: 800)
    await store.send(.permissionReplyTapped(next.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["per_guard:once", "per_next:once"])
  }

  @Test func aNewQuestionHoldsSubmitUntilAnAnswerIsPicked() async {
    let question = prefilled()
    let store = makeStore(state())
    await store.send(loaded(forms: [question]))
    await store.send(\.binding.draft, "Stray")
    await store.send(.sendTapped)
    await store.send(.requestBarSent(requestID: question.id))
    await store.send(.formSubmitTapped(question.id))
    #expect(store.state.respondingRequestIDs.isEmpty)
    #expect(sent.value.isEmpty)

    await store.send(.formValueChanged(formID: question.id, key: "q0", value: .string("B")))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == [question.id])
  }

  @Test func theCustomMarkReleasesTheGuardOnlyWhenItChangesAnAnswer() async {
    var onPermission = state(permissions: [shell], answering: true)
    onPermission.draft = "Stray"
    onPermission.requestDock.arrivalGuard = guarding(shell.id)
    let permissionStore = makeStore(onPermission)
    await permissionStore.send(.requestCustomMarkTapped)
    #expect(permissionStore.state.requestDock.arrivalGuard == guarding(shell.id))

    let id = twoQuestions.id
    var unchanged = state(forms: [twoQuestions], answering: true)
    unchanged.questionPageIndices[id] = 1
    unchanged.formAnswers[id] = ["q1": .strings([])]
    unchanged.moveAnswer()
    unchanged.requestDock.arrivalGuard = guarding(id)
    let unchangedStore = makeStore(unchanged)
    await unchangedStore.send(.requestCustomMarkTapped)
    #expect(unchangedStore.state.requestDock.arrivalGuard == guarding(id))

    var typed = state(forms: [twoQuestions], answering: true)
    typed.draft = "Mine"
    typed.requestDock.arrivalGuard = guarding(id)
    let typedStore = makeStore(typed)
    await typedStore.send(.requestCustomMarkTapped)
    #expect(typedStore.state.formAnswers[id]?["q0"] == .string("Mine"))
    #expect(typedStore.state.requestDock.arrivalGuard == .open)
  }

  @Test func dismissingANewQuestionIsNeverHeld() async {
    let question = prefilled()
    let store = makeStore(state())
    await store.send(loaded(forms: [question]))
    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["frm_guard:cancel"])
    #expect(!store.state.isAnsweringRequest)
  }

  @Test func dismissingASheetBackedFormIsNeverHeld() async {
    let form = sheetForm
    let store = makeStore(state())
    await store.send(loaded(forms: [form]))
    #expect(store.state.requestBar == .decline(.dismiss))
    #expect(store.state.requestDock.arrivalGuard == guarding(form.id))
    await store.send(.sendTapped)
    await store.send(.commandReturnTapped)
    #expect(store.state.respondingRequestIDs.isEmpty)
    #expect(sent.value.isEmpty)

    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["frm_sheet:cancel"])
    #expect(!store.state.isAnsweringRequest)
  }

  @Test func denyingANewPermissionIsNeverHeld() async {
    let denials: [SessionFeature.Action] = [
      .permissionReplyTapped(shell.id, .reject),
      .permissionReplyTapped(shell.id, .reject, message: "Use another folder"),
      .requestDismissTapped,
    ]
    for deny in denials {
      sent.setValue([])
      let store = makeStore(state())
      await store.send(loaded([shell]))
      #expect(store.state.requestDock.arrivalGuard == guarding(shell.id))
      await store.send(deny)
      await store.receive(\.requestResponseFinished)
      #expect(sent.value == ["per_guard:reject"])
    }
  }

  @Test func openingAndCancellingInlineDenyKeepsTheGuard() async {
    let store = TestStore(initialState: guardedPermissionDock()) { RequestDockFeature() }
    await store.send(.permissionDenyStarted(shell.id)) {
      $0.denyingPermissionID = shell.id
    }
    await store.send(.permissionDenyCancelled) {
      $0.denyingPermissionID = nil
    }
    #expect(store.state.arrivalGuard == guarding(shell.id))
  }

  @Test func aDifferentRequestIsGuardedEvenWhenTheBarAlreadyShowsItsTarget() async {
    var initial = state(permissions: [shell, next], answering: true)
    initial.answerShownTarget = next.id
    let store = makeStore(initial)
    await store.send(.reviewRequestSelected(next.id))
    #expect(store.state.requestDock.arrivalGuard == guarding(next.id))
    await store.send(.permissionReplyTapped(next.id, .once))
    #expect(store.state.respondingRequestIDs.isEmpty)
  }

  @Test func pagingWithinOneQuestionStartsNoGuard() async {
    let store = makeStore(state(forms: [twoQuestions], answering: true))
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 1))
    #expect(store.state.answerShownTarget == "frm_guard/q1")
    #expect(store.state.requestDock.arrivalGuard == .open)
  }

  @Test func aRequestRestoredWithItsScreenStartsUnguarded() async throws {
    let saved = try #require(SessionFeature.SwitchSnapshot(state(permissions: [shell, next], answering: true)))
    var restored = state()
    saved.restore(into: &restored)
    let store = makeStore(restored, waiting: [next])
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.requestDock.arrivalGuard == .open)
    await store.send(.permissionReplyTapped(shell.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["per_guard:once"])
    #expect(store.state.requestDock.arrivalGuard == guarding(next.id))
  }

  @Test func openingTheSheetKeepsTheGuard() async {
    let question = prefilled()
    let other = prefilled("frm_other")
    let store = makeStore(state())
    await store.send(loaded(forms: [question, other]))
    for id in [question.id, other.id] {
      await store.send(.requestSheetTapped(id))
      #expect(store.state.activePicker == .requests)
      #expect(store.state.requestDock.arrivalGuard == guarding(id))
      await store.send(.formSubmitTapped(id))
      #expect(store.state.respondingRequestIDs.isEmpty)
    }
    advance(to: 800)
    await store.send(.formSubmitTapped(other.id))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == [other.id])
  }
}
