import ComposableArchitecture
import SwiftUI

extension OpenCodeGoal.Status {
  /// The panel's title, and what VoiceOver reads for the capsule.
  var label: String {
    switch self {
    case .active: "Following goal"
    case .paused: "Goal paused"
    case .complete: "Goal reached"
    }
  }
}

/// The goal capsule's place in the composer pill row: its size, invisible.
struct GoalCapsuleSpace: View {
  var isShort = false

  var body: some View {
    GoalCapsuleLabel(isShort: isShort) { Color.clear.frame(height: GoalGlyph.size) }
      .padding(.vertical, BackgroundWorkMotion.capsuleInset)
      .hidden()
      .accessibilityHidden(true)
  }
}

/// “Goal”: the glyph's colour and shape say where it stands.
private struct GoalCapsuleLabel<Leading: View>: View {
  /// The glyph alone.
  let isShort: Bool
  @ViewBuilder let leading: Leading

  var body: some View {
    CapsuleLabel(glyphWidth: GoalGlyph.size, isGlyphOnly: isShort) {
      leading
    } words: {
      Text("Goal")
        .font(.subheadline.weight(.medium))
        .lineLimit(1)
        .fixedSize()
    }
  }
}

/// The session's goal, drawn in the capsule layer beside background work.
struct GoalCapsule: View {
  let store: StoreOf<SessionFeature>
  let context: CapsuleContext

  var body: some View {
    CapsulePresentation(
      .goal, store: store, context: context,
      value: { store.goal },
      summary: { $0.status.label },
      hint: "Shows the goal",
      identifier: "goal-capsule",
      estimatedHeight: { _ in 100 }
    ) { goal, isPaused in
      GoalCapsuleLabel(isShort: context.fit == .shortest) {
        GoalGlyph(status: goal.status, isPaused: isPaused)
          .offset(y: BackgroundWorkTunables.orbGlyphNudgeY.value)
      }
    } panel: { goal, panel in
      GoalPanel(goal: goal, isSending: store.isSendingGoalCommand, panel: panel) { command in
        panel.act { store.send(.goalCommandTapped(command)) }
      }
    }
  }
}

/// Where the goal stands and its controls, over the objective and why.
private struct GoalPanel: View {
  let goal: OpenCodeGoal
  /// A button's command is on its way: the buttons wait.
  let isSending: Bool
  let panel: CapsulePanelContext
  let onCommand: (GoalCommand) -> Void
  @State private var headHeight: CGFloat = 0
  @State private var textHeight: CGFloat = 0
  @State private var scrollOffset: CGFloat = 0

  var body: some View {
    VStack(spacing: 0) {
      head
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headHeight = $0 }
      if !panel.isLive && !panel.isScrollable {
        measuredText
      } else {
        ScrollView {
          measuredText
            .offset(y: scrollOffset < 0 ? scrollOffset : 0)
        }
        .scrollDisabled(!panel.isScrollable)
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: CGFloat.self) {
          $0.contentOffset.y + $0.contentInsets.top
        } action: { _, offset in
          scrollOffset = offset
          if panel.isLive { panel.onScrollOffset(offset) }
        }
      }
    }
    .onChange(of: headHeight + textHeight) { _, height in
      if headHeight > 0, textHeight > 0 { panel.onContentHeight(height) }
    }
  }

  private var measuredText: some View {
    text
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
  }

  private var head: some View {
    HStack(spacing: 0) {
      GoalGlyph(status: goal.status, isPaused: !panel.isLive)
        .frame(width: 20)
        .padding(.trailing, 12)
      Text(goal.status.label)
        .font(.body.weight(.medium))
        .contentTransition(.opacity)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
      switch goal.status {
      case .active: button("Pause Goal", symbol: "pause.fill", .pause)
      case .paused: button("Resume Goal", symbol: "play.fill", .resume)
      case .complete: EmptyView()
      }
      button(goal.status == .complete ? "Dismiss Goal" : "Clear Goal", symbol: "xmark", .clear)
    }
    .padding(.leading, 20)
    .padding(.trailing, 8)
    .padding(.top, 6)
    .frame(minHeight: 54)
  }

  private func button(_ label: String, symbol: String, _ command: GoalCommand) -> some View {
    Button { onCommand(command) } label: {
      Image(systemName: symbol)
        .font(.body)
        .foregroundStyle(.secondary)
        .openCodeTapTarget()
    }
    .buttonStyle(.plain)
    .disabled(isSending)
    .accessibilityLabel(label)
    .accessibilityIdentifier("goal-\(command.rawValue)")
  }

  private var text: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(goal.objective)
        .font(.subheadline)
      if let reason = goal.reason, !reason.isEmpty {
        Text(reason)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.leading, 52)
    .padding(.trailing, 20)
    .padding(.bottom, 16)
  }
}
