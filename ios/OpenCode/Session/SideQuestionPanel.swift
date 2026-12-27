import ComposableArchitecture
import SwiftUI

nonisolated extension SideQuestion {
  var look: SideQuestionMark.Look {
    SideQuestionMark.Look(
      shape: isAnswering ? .answering : isFailed ? .failed : .answered, isUnread: isUnread && !isFailed
    )
  }
}

nonisolated extension [SideQuestion] {
  /// What the capsule's glyph shows for them all.
  var look: SideQuestionMark.Look {
    let hasUnreadAnswer = contains { $0.isUnread && $0.answer != nil }
    if contains(where: \.isAnswering) { return .init(shape: .answering, isUnread: hasUnreadAnswer) }
    if hasUnreadAnswer { return .init(shape: .answered, isUnread: true) }
    if allSatisfy(\.isFailed) || contains(where: { $0.isFailed && $0.isUnread }) { return .init(shape: .failed) }
    return .init(shape: .answered)
  }

  /// The capsule as VoiceOver reads it.
  var summary: String {
    let look = look
    switch look.shape {
    case .answering: return "Answering a side question"
    case .failed: return "Couldn’t answer a side question"
    case .answered: return look.isUnread ? "New answer to a side question" : "Side questions"
    }
  }

  /// The question the panel opens on: the newest nobody has seen the answer
  /// to, or else the newest.
  var opensOn: UUID? { (last(where: \.isUnread) ?? last)?.id }
}

/// `/btw`'s questions, one row each, oldest first, with one open on its
/// answer. The presentation supplies its glass and frame.
struct SideQuestionPanel: View {
  let questions: [SideQuestion]
  let server: OpenCodeServer
  let directory: String?
  /// On screen. The hidden copy measured while the capsule shows holds still.
  let isLive: Bool
  let isScrollable: Bool
  let onScrollOffset: (CGFloat) -> Void
  /// The height with the whole answer showing, even when it has to scroll.
  let onContentHeight: (CGFloat) -> Void
  /// Runs a control's action, unless the finger is dragging the panel.
  let act: (() -> Void) -> Void
  let onRead: (UUID) -> Void
  let onRetry: (UUID) -> Void
  let onCopy: (String) -> Void
  let onForget: (UUID) -> Void
  /// The row the reader left open.
  @State private var held: UUID?
  @State private var bodyHeight: CGFloat = 0
  @State private var scrollOffset: CGFloat = 0
  @State private var hidesBelow = false
  @ScaledMetric(relativeTo: .subheadline) private var scaledHead: CGFloat = 44
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  private static let leading: CGFloat = 14
  private static let glyphGap: CGFloat = 10
  private static let bottomPadding: CGFloat = 12
  private var head: CGFloat { max(44, scaledHead) }

  private var expanded: SideQuestion? {
    questions.first { $0.id == held } ?? questions.first { $0.id == questions.opensOn }
  }

  private var contentHeight: CGFloat {
    let copyRow: CGFloat = expanded?.answer == nil ? 0 : 44
    return CGFloat(questions.count) * head + bodyHeight + copyRow + Self.bottomPadding
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(questions) { question in
        if question.id != questions.first?.id { Divider() }
        row(question, isExpanded: question.id == expanded?.id)
      }
    }
    .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: questions.map(\.id))
    .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: expanded?.id)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: expanded?.look.shape)
    .onChange(of: contentHeight, initial: true) { _, height in
      if bodyHeight > 0 { onContentHeight(height) }
    }
    .onChange(of: expanded?.id, initial: true) { _, id in
      // Reading an answer mustn't move the panel to another one.
      if isLive { held = id }
    }
    .onChange(of: expanded.flatMap { $0.isUnread ? $0.id : nil }, initial: true) { _, unread in
      if isLive, let unread { onRead(unread) }
    }
  }

  private func row(_ question: SideQuestion, isExpanded: Bool) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 0) {
        Button { act { held = question.id } } label: {
          HStack(spacing: Self.glyphGap) {
            // An answer already read steps back.
            SideQuestionGlyph(look: question.look, isPaused: !isLive)
              .opacity(question.answer != nil && !question.isUnread ? 0.6 : 1)
            Text(question.question)
              .font(.subheadline.weight(.medium))
              .lineLimit(1)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .padding(.leading, Self.leading)
          .frame(height: head)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "" : "Shows the answer")
        .accessibilityIdentifier("side-question-row")
        Button { act { onForget(question.id) } } label: {
          Image(systemName: "xmark")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
        .accessibilityLabel("Forget this question")
        .accessibilityIdentifier("side-question-forget")
      }
      if isExpanded {
        VStack(alignment: .leading, spacing: 0) { expandedBody(question) }
          .padding(.leading, Self.leading + 18 + Self.glyphGap)
          .padding(.trailing, Self.leading)
          .padding(.bottom, Self.bottomPadding)
          .transition(.opacity)
      }
    }
  }

  @ViewBuilder
  private func expandedBody(_ question: SideQuestion) -> some View {
    ScrollView {
      Group {
        if question.answer != nil {
          MarkdownBlocksView(blocks: question.blocks, server: server, directory: directory)
            .accessibilityIdentifier("side-question-answer")
        } else if let failure = question.failure {
          failureBody(failure, id: question.id)
        } else {
          Text("Answering")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .titleBreathing(isLive)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
      // Pulled past its top, the panel moves and the answer doesn't.
      .offset(y: scrollOffset < 0 ? scrollOffset : 0)
    }
    .id(question.id)
    .scrollDisabled(!isScrollable)
    .scrollBounceBehavior(.basedOnSize)
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
      if isLive { onScrollOffset(offset) }
      scrollOffset = offset
    }
    .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY < $0.contentSize.height - 1 } action: { _, hides in
      hidesBelow = hides
    }
    .mask {
      VStack(spacing: 0) {
        LinearGradient(colors: [.black.opacity(scrollOffset > 1 ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
          .frame(height: isScrollable ? 16 : 0)
        Color.black
        LinearGradient(colors: [.black, .black.opacity(hidesBelow ? 0 : 1)], startPoint: .top, endPoint: .bottom)
          .frame(height: isScrollable ? 40 : 0)
      }
    }
    if let answer = question.answer {
      HStack(spacing: 0) {
        Button { act { onCopy(answer) } } label: {
          Image(systemName: "doc.on.doc")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy answer")
        .accessibilityIdentifier("side-question-copy")
        ShellElapsedTime(since: question.askedAt, until: question.askedAt.addingTimeInterval(question.seconds))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .frame(height: 44)
      // The glyph, not its target, lines up with the answer.
      .padding(.leading, -14)
    }
  }

  private func failureBody(_ failure: String, id: UUID) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Couldn’t answer that question")
        .font(.subheadline)
      Text(failure)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(4)
      Button("Retry") { act { onRetry(id) } }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .accessibilityIdentifier("side-question-retry")
    }
  }
}

/// The `btw` capsule and its panel, drawn over its place in the pill row.
struct SideQuestionCapsule: View {
  let store: StoreOf<SessionFeature>
  let context: CapsuleContext

  var body: some View {
    CapsulePresentation(
      .sideQuestions, store: store, context: context,
      value: { store.sideQuestions.isEmpty ? nil : store.sideQuestions },
      summary: \.summary,
      hint: "Shows side questions",
      identifier: "side-questions",
      estimatedHeight: { CGFloat($0.count) * 44 + 60 }
    ) { questions, isPaused in
      SideQuestionCapsuleLabel { SideQuestionGlyph(look: questions.look, isPaused: isPaused) }
    } panel: { questions, panel in
      SideQuestionPanel(
        questions: questions,
        server: store.server,
        directory: store.session?.directory,
        isLive: panel.isLive,
        isScrollable: panel.isScrollable,
        onScrollOffset: panel.onScrollOffset,
        onContentHeight: panel.onContentHeight,
        act: panel.act,
        onRead: { store.send(.sideQuestion(.read($0))) },
        onRetry: { store.send(.sideQuestion(.retryTapped($0))) },
        onCopy: { store.send(.copyTextTapped($0)) },
        onForget: { store.send(.sideQuestion(.forgetTapped($0))) }
      )
      .transcriptRowActions(server: store.server, directory: store.session?.directory, send: { store.send($0) }, onOpenFile: { _ in })
    }
  }
}

/// The `btw` capsule's place in the composer pill row: its size, invisible.
struct SideQuestionCapsuleSpace: View {
  var body: some View {
    SideQuestionCapsuleLabel { Color.clear.frame(height: 18) }
      .padding(.vertical, BackgroundWorkMotion.capsuleInset)
      .hidden()
      .accessibilityHidden(true)
  }
}

private struct SideQuestionCapsuleLabel<Leading: View>: View {
  @ViewBuilder let leading: Leading

  var body: some View {
    CapsuleLabel(glyphWidth: 18) {
      leading
    } words: {
      Text(verbatim: "btw")
        .font(.subheadline.weight(.medium))
        .fixedSize()
    }
  }
}
