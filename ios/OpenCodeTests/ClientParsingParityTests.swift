import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Run error wording, form dates, typed server addresses, and hide-until-reply.
@MainActor
struct ClientParsingParityTests {
  // MARK: Run errors

  private func error(_ type: String, _ message: String) -> OpenCodeRunError {
    OpenCodeRunError(type: type, message: message)
  }

  @Test(arguments: ["provider.rate-limit", "provider.auth", "provider.invalid-request", "provider.quota", "tool.execution"])
  func runErrorsShowTheServersMessage(type: String) {
    #expect(error(type, "Error: The demo backend is busy.").line == "The demo backend is busy")
    #expect(error(type, #"{"error":{"message":"Quota used up for today"}}"#).line == "Quota used up for today")
  }

  @Test(arguments: ["", "   ", #"{"code":500}"#, "rate_limited", "<html><body>Bad gateway</body></html>", "Error Domain=NSURLErrorDomain Code=-1009"])
  func runErrorsWithoutAReadableMessageNameTheirKind(message: String) {
    #expect(error("provider.rate-limit", message).line == "Rate limit reached")
    #expect(error("acme.custom", message).line == "The run stopped with an error")
  }

  @Test func runErrorsAreJudgedByTheMessageInsideTheirEnvelope() {
    let hidden = #"{"error":{"message":"The server returned HTTP 502"}}"#
    let prefixed = #"{"message":"Error: Couldn’t reach the demo backend"}"#
    #expect(error("provider.rate-limit", hidden).line == "Rate limit reached")
    #expect(error("provider.rate-limit", prefixed).line == "Rate limit reached")
    let wrapped = #"{"domain":"NSError","message":"  Quota used up for today "}"#
    #expect(error("provider.rate-limit", wrapped).line == "Quota used up for today")
  }

  @Test func stopsLimitsAndRetriesKeepTheirOwnLine() {
    #expect(error("aborted", "Step interrupted").line == "Interrupted")
    #expect(error("permission.rejected", "The user declined").line == "Interrupted after a denied request")
    #expect(error("provider.go-limit", "Limit hit for this window").line == "OpenCode Go usage limit reached")
    #expect(error("provider.budget-limit", "Limit hit for this window").line == "Workspace usage limit reached")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let retry = OpenCodeRunRetry(attempt: 1, at: now, error: error("provider.rate-limit", "Slow down please"))
    #expect(retry.title(at: now).hasPrefix("Rate limit reached"))
  }

  // MARK: Form dates

  @Test(arguments: [
    "2026-12-30T10:00:00Z", "2026-12-30T10:00:00.123Z", "2026-12-30T10:00:00.5Z",
    "2026-12-30T10:00:00.123456Z", "2026-12-30T12:00:00.123+02:00",
  ])
  func dateTimeFieldsAcceptFractionalSeconds(text: String) {
    let field = OpenCodeFormField(key: "when", type: .string, required: true, format: "date-time")
    #expect(field.validationError(value: .string(text)) == nil)
  }

  @Test(arguments: ["tomorrow", "2026-12-30", "2026-12-30T10:00:00.Z"])
  func dateTimeFieldsStillRejectOtherText(text: String) {
    let field = OpenCodeFormField(key: "when", type: .string, required: true, format: "date-time")
    #expect(field.validationError(value: .string(text)) == "Enter a valid date and time")
  }

  // MARK: Server addresses

  private func server(_ url: String) -> OpenCodeServer {
    OpenCodeServer(url: url, username: "opencode", password: "")
  }

  @Test(arguments: [
    ("http://box.example:4096/", "http://box.example:4096"),
    ("https://box.example//", "https://box.example"),
    ("http://[fd00::12]/", "http://[fd00::12]"),
    ("https://box.example/base/", "https://box.example/base"),
    ("https://box.example", "https://box.example"),
    ("https://box.example/?next=/", "https://box.example/?next=/"),
    ("http://", "http://"),
    ("ftp://box.example/", "ftp://box.example/"),
    ("", ""),
  ])
  func typedAddressesDropTrailingSlashes(typed: String, expected: String) {
    #expect(OpenCodeServer.address(typed, keeping: []) == expected)
  }

  @Test func savedAddressesKeepTheirSpellingAndIdentity() throws {
    let saved = try JSONDecoder().decode(
      OpenCodeServer.self,
      from: Data(#"{"url":"http://box.example:4096/","username":"opencode","password":""}"#.utf8)
    )
    #expect(saved.persistenceID == "opencode|http://box.example:4096/")
    let again = server(OpenCodeServer.address("http://box.example:4096", keeping: [saved.url]))
    #expect(again.persistenceID == saved.persistenceID)
    #expect(again.supersedes(saved))
    // Two spellings saved by an earlier build each keep their own entry.
    let both = ["http://box.example/", "http://box.example"]
    #expect(OpenCodeServer.address("http://box.example", keeping: both) == "http://box.example")
  }

  @Test func reAddingAServerWithATrailingSlashReusesItsEntry() async {
    let saved = server("http://192.168.1.20:4096")
    let state = AppFeature.State()
    state.$savedServers.withLock { $0 = [saved] }
    defer { state.$savedServers.withLock { $0 = [] } }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(" 192.168.1.20:4096/ ")))
    await store.send(.connectButtonTapped)
    #expect(store.state.connectionAttempt?.server.persistenceID == saved.persistenceID)
    await store.skipInFlightEffects()
  }

  @Test func editingAServerSavedWithATrailingSlashKeepsIt() async {
    var saved = server("http://192.168.1.20:4096/")
    saved.alternateURLs = ["http://100.64.0.3:4096"]
    var state = AppFeature.State()
    state.editingSavedServer = saved
    state.load(saved)
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.connectButtonTapped)
    #expect(store.state.connectionAttempt?.server.persistenceID == saved.persistenceID)
    await store.skipInFlightEffects()
  }

  // MARK: Hide until reply

  private func wake(_ session: OpenCodeSession, hiddenAt: Int64, busy: Set<String> = [], attention: Set<String> = []) -> [String] {
    let status = HomeFeature.State.StatusSnapshot(
      serverID: "srv", showsActivity: true, busy: busy, attention: attention,
      mutedKeys: [], manuallyUnreadKeys: [], readDates: [:]
    )
    return SidebarHideRules.expiredOrReplied(
      serverID: "srv",
      entries: ["srv|\(session.id)": .untilReply(hiddenAtMilliseconds: hiddenAt)],
      sessions: [session],
      status: status,
      selectedSessionID: nil,
      now: session.updatedAt
    ).unhideKeys
  }

  @Test func aNeverRunSessionWakesOnlyOnARealReply() {
    var session = OpenCodeSession(
      id: "ses_1", title: "Demo", projectID: "p", directory: "/work",
      updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let hiddenAt = SidebarHideRules.activityMilliseconds(for: session)
    session.updatedAt = session.updatedAt.addingTimeInterval(60)
    #expect(wake(session, hiddenAt: hiddenAt).isEmpty, "A metadata edit is no reply")
    #expect(wake(session, hiddenAt: hiddenAt, attention: ["ses_1"]) == ["srv|ses_1"])

    session.idleMilliseconds = hiddenAt + 30_000
    #expect(wake(session, hiddenAt: hiddenAt, busy: ["ses_1"]).isEmpty)
    #expect(wake(session, hiddenAt: hiddenAt) == ["srv|ses_1"])
  }
}
