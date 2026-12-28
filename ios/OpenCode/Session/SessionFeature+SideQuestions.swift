import ComposableArchitecture
import Foundation

/// A `/btw` question and where its answer stands. The model answers it once
/// from what the session holds, without adding to it.
nonisolated struct SideQuestion: Equatable, Identifiable, Sendable {
  var id: UUID
  var question: String
  var askedAt: Date
  /// Kept for Retry until the question is answered.
  var prompt: OpenCodeGeneration?
  var answer: String?
  /// `answer`, as Markdown to draw.
  var blocks: [OpenCodeMarkdownBlock] = []
  /// How long the answer took.
  var seconds: TimeInterval = 0
  var failure: String?
  /// Its answer or failure hasn't been shown yet.
  var isUnread = false

  var isFailed: Bool { failure != nil }
  var isAnswering: Bool { answer == nil && !isFailed }

  mutating func finish(_ result: Result<String, OpenCodeClientError>, at date: Date) {
    isUnread = true
    switch result {
    case let .failure(error):
      failure = error.message
    case let .success(text):
      guard let text = text.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else {
        failure = "The model replied without any text."
        return
      }
      answer = text
      blocks = OpenCodeMarkdownBlock.blocks(from: text)
      seconds = date.timeIntervalSince(askedAt)
      prompt = nil
    }
  }
}

nonisolated enum SideQuestionAction: Equatable, Sendable {
  case finished(id: UUID, Result<String, OpenCodeClientError>, at: Date)
  case read(UUID)
  case retryTapped(UUID)
  case forgetTapped(UUID)
}

extension SessionFeature {
  /// How many questions a session keeps. A panel with more has no room left
  /// for an answer.
  static let sideQuestionLimit = 3

  /// Goes ahead of the question.
  static let sideQuestionInstructions =
    "The user is asking a quick side question about the conversation so far. Answer directly and concisely in markdown "
    + "using the conversation and any attachments. Do not call any tools and do not take any actions."

  func askSideQuestion(_ question: String, prompt: OpenCodeGeneration, sessionID: String, in state: inout State) -> Effect<Action> {
    let added = SideQuestion(id: uuid(), question: question, askedAt: date.now, prompt: prompt)
    state.sideQuestions.append(added)
    let ask: Effect<Action> = .send(.delegate(.answerSideQuestion(sessionID: sessionID, id: added.id, prompt)))
    guard state.sideQuestions.count > Self.sideQuestionLimit else { return ask }
    // One already read goes before one still waiting to be read.
    let index = state.sideQuestions.firstIndex { !$0.isAnswering && !$0.isUnread } ?? 0
    let dropped = state.sideQuestions.remove(at: index)
    guard dropped.isAnswering else { return ask }
    return .merge(.send(.delegate(.cancelSideQuestion(dropped.id))), ask)
  }

  func reduceSideQuestions(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    guard case let .sideQuestion(action) = action else {
      passes = true
      return .none
    }
    switch action {
    case let .finished(id, result, date):
      guard let index = state.sideQuestions.firstIndex(where: { $0.id == id }) else { return .none }
      state.sideQuestions[index].finish(result, at: date)
      if state.sideQuestions[index].isFailed { haptics.play(.error) }
      return .none

    case let .read(id):
      guard let index = state.sideQuestions.firstIndex(where: { $0.id == id && $0.isUnread }) else { return .none }
      state.sideQuestions[index].isUnread = false
      return .none

    case let .retryTapped(id):
      guard let sessionID = state.session?.id,
            let index = state.sideQuestions.firstIndex(where: { $0.id == id && $0.isFailed }),
            let prompt = state.sideQuestions[index].prompt else { return .none }
      haptics.play(.tap)
      state.sideQuestions[index].askedAt = date.now
      state.sideQuestions[index].failure = nil
      state.sideQuestions[index].isUnread = false
      return .send(.delegate(.answerSideQuestion(sessionID: sessionID, id: id, prompt)))

    case let .forgetTapped(id):
      guard let index = state.sideQuestions.firstIndex(where: { $0.id == id }) else { return .none }
      haptics.play(.tap)
      state.sideQuestions.remove(at: index)
      return .send(.delegate(.cancelSideQuestion(id)))
    }
  }
}
