import ComposableArchitecture
import Foundation
import Testing

@testable import OpenCode

/// The rows a tapped session shows ahead of itself (`HomeFeature.State.openingRows`), with Quick Session Opening.
@MainActor
struct SessionOpeningRowsTests {
  private static let server = OpenCodeServer(url: "https://opening.example", username: "", password: "")
  private static let session = OpenCodeSession(id: "ses_1", title: "Tapped", projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: 10))
  private static let other = OpenCodeSession(id: "ses_0", title: "Now", projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: 5))
  private static let user = OpenCodeTranscriptItem.userText(id: "msg_1", text: "Question")
  private static let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_2", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer"))

  /// On `ses_0`, with `rows` of `ses_1` on the phone.
  private func home(rows: [OpenCodeTranscriptItem]) -> HomeFeature.State {
    var home = HomeFeature.State(server: Self.server, snapshot: .init(projects: [], sessions: [Self.session, Self.other], activeSessionIDs: []))
    if !rows.isEmpty { home.publishTranscript(sessionID: "ses_1", items: rows) }
    home.sessionDetail = home.makeDetail(for: Self.other, cachedItems: [Self.user])
    return home
  }

  private func tapped(_ home: HomeFeature.State, enabling features: Set<ExperimentalFeature>) async throws -> SessionFeature.State {
    let session = Self.session
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = TestClock()
      $0.experimentalFeatures = .enabling(features)
      $0.openCodeClient.holdBackgroundWorkReads()
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("ses_1"))
    let detail = try #require(store.state.sessionDetail)
    await store.skipInFlightEffects(strict: false)
    return detail
  }

  @Test func theyAreTheOnesTheSessionThenOpensWith() async throws {
    let home = home(rows: [Self.user, Self.reply])
    let ahead = try #require(home.openingRows(of: Self.session))
    #expect(home.sessionDetail?.session?.id == "ses_0")
    let detail = try await tapped(home, enabling: [.quickSessionOpening])
    #expect(ahead.transcriptIdentity == detail.transcriptIdentity)
    #expect(ahead.items == detail.items && ahead.newMessages == detail.newMessages)
    #expect(ahead.opensInSteps && detail.opensInSteps)
  }

  @Test func offTheSessionOpensInOneStep() async throws {
    #expect(try await !tapped(home(rows: [Self.user, Self.reply]), enabling: []).opensInSteps)
    #expect(try await !tapped(home(rows: []), enabling: []).opensInSteps)
  }

  /// Its composer is taller: the rows come with it.
  @Test func aSessionWithADraftShowsNoneAhead() {
    let home = home(rows: [Self.user])
    let ahead = { (draft: RestoredComposerDraft?) in
      withDependencies { $0.composerPersistence.loadDraft = { _, _ in draft } } operation: { home.openingRows(of: Self.session) }
    }
    #expect(ahead(nil) != nil)
    #expect(ahead(RestoredComposerDraft(draft: .init(text: "Not sent"), updatedAt: Date(timeIntervalSince1970: 1))) == nil)
  }

  /// Goal and `/btw` capsules add a pill row above the composer, so rows wait for the session.
  @Test func aSessionWithAGoalOrSideQuestionShowsNoneAhead() {
    var withGoal = home(rows: [Self.user])
    withGoal.sessionDetail?.goal = OpenCodeGoal(objective: "Ship it", status: .active)
    #expect(withGoal.openingRows(of: Self.session) == nil)

    var withSideQuestion = home(rows: [Self.user])
    withSideQuestion.sessionDetail?.sideQuestions = [
      SideQuestion(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, question: "Why?", askedAt: .distantPast),
    ]
    #expect(withSideQuestion.openingRows(of: Self.session) == nil)
  }

  @Test func aSessionWithoutRowsShowsNoneAhead() {
    #expect(home(rows: []).openingRows(of: Self.session) == nil)
  }
}
