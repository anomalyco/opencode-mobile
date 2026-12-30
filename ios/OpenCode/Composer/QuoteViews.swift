import SwiftUI

/// A two-line quote card used in the composer's attachment row and on sent
/// user messages. Shows the comment (or quote) over a muted secondary line.
struct QuoteCard: View {
  let text: String
  let comment: String?
  let offersComment: Bool
  var fill: Color = Color(.secondarySystemBackground)
  var cornerRadius: CGFloat = TranscriptMetrics.cardCornerRadius
  var corners = UserSurfaceCorners.round
  var titleTrailingInset: CGFloat = 0
  var identifier: String? = nil
  let onOpen: () -> Void

  @ScaledMetric(relativeTo: .caption) private var scaledWidth: CGFloat = 172

  static func singleLine(_ text: String) -> String {
    var parts: [String] = []
    for line in text.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty || trimmed.hasPrefix("```") { continue }
      parts.append(trimmed)
    }
    return parts.joined(separator: " ")
  }

  var body: some View {
    let line = Self.singleLine(text)
    let spoken = line.trimmingCharacters(in: CharacterSet(charactersIn: ",;:."))
    let label = if let comment {
      "Quote: \(spoken). Comment: \(comment)"
    } else {
      "Quote: \(spoken)"
    }
    let hint = if !offersComment {
      "Show Full Quote"
    } else if comment != nil {
      "Edit Comment"
    } else {
      "Add Comment"
    }
    let shape = corners.shape(radius: cornerRadius)
    let width = min(max(scaledWidth, 172), 258)

    Button(action: onOpen) {
      VStack(alignment: .leading, spacing: 5) {
        Text(comment ?? line)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.tail)
          .padding(.trailing, titleTrailingInset)

        HStack(spacing: 4) {
          if offersComment, comment == nil {
            Image(systemName: "bubble.left")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text("Add Comment")
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          } else {
            Image(systemName: "quote.opening")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text(comment != nil ? line : "Quote")
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
        .frame(minHeight: 16)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 9)
      .frame(width: width, alignment: .leading)
      .frame(minHeight: 54, alignment: .leading)
      .background(fill, in: shape)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel(label)
    .accessibilityHint(hint)
    .accessibilityIdentifier(identifier ?? "quote-card")
  }
}

/// Quoted text beside a leading vertical rule.
struct QuotePreview: View {
  let text: String
  var maxLines: Int? = nil

  var body: some View {
    Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .lineLimit(maxLines)
      .truncationMode(.tail)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, 12)
      .overlay(alignment: .leading) {
        RoundedRectangle(cornerRadius: 1)
          .fill(Color(.separator))
          .frame(width: 2)
          .accessibilityHidden(true)
      }
  }
}

/// Sent quote cards on a user message, trailing-aligned like `TranscriptFileChips`.
struct TranscriptQuoteCards: View {
  let quotes: [OpenCodeQuote]
  var trailingCorners = UserSurfaceCorners.round

  @State private var opened: OpenedQuote?

  private struct OpenedQuote: Identifiable {
    let id: Int
    let quote: OpenCodeQuote
  }

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: TranscriptMetrics.clustered) {
        ForEach(Array(quotes.enumerated()), id: \.offset) { index, quote in
          let corners = index == quotes.count - 1 ? trailingCorners : .round
          QuoteCard(
            text: quote.text,
            comment: quote.comment,
            offersComment: false,
            corners: corners,
            identifier: "transcript-quote-\(index)"
          ) {
            opened = OpenedQuote(id: index, quote: quote)
          }
        }
      }
    }
    .scrollIndicators(.hidden)
    .defaultScrollAnchor(.trailing, for: .alignment)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .sheet(item: $opened) { item in
      NavigationStack {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            QuotePreview(text: item.quote.text)
            if let comment = item.quote.comment {
              Text(comment)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .textSelection(.enabled)
          .padding(20)
        }
        .navigationTitle("Quote")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") { opened = nil }
          }
        }
      }
      .presentationDetents([.medium, .large])
    }
  }
}

/// Keeps a view mounted in the responder chain while collapsing its layout size to zero.
struct CollapsedWhenHidden: Layout {
  var isHidden: Bool

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard !isHidden, let first = subviews.first else { return .zero }
    return first.sizeThatFits(proposal)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard let first = subviews.first else { return }
    let childProposal = isHidden ? ProposedViewSize(width: proposal.width, height: nil) : proposal
    first.place(at: bounds.origin, proposal: childProposal)
  }
}

/// Replaces the composer's contents inside its glass while editing a quote's optional comment.
struct QuoteCommentComposer: View {
  let quote: ComposerQuote?
  let onKeep: (_ id: String, _ comment: String) -> Void
  let onSave: (_ id: String, _ comment: String) -> Void
  let onCancel: () -> Void

  @State private var shown: ComposerQuote?
  @State private var draft = ""
  @FocusState private var isFocused: Bool
  @ScaledMetric(relativeTo: .body) private var buttonDiameter: CGFloat = 34

  private var isOpen: Bool { quote != nil }

  private var tunedDiameter: CGFloat {
    min(buttonDiameter * (ComposerTunables.buttonDiameter.value / 34), 44)
  }

  var body: some View {
    Group {
      if let current = shown {
        CollapsedWhenHidden(isHidden: !isOpen) {
          editor(for: current)
        }
        .opacity(isOpen ? 1 : 0)
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
      }
    }
    .onAppear {
      if let quote {
        shown = quote
        draft = quote.comment ?? ""
        isFocused = true
      }
    }
    .onChange(of: quote?.id) { oldID, _ in
      guard let next = quote else { return }
      if oldID != nil, let previous = shown, previous.id != next.id {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = (previous.comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if typed != saved {
          onKeep(previous.id, draft)
        }
      }
      shown = next
      draft = next.comment ?? ""
      Task { @MainActor in
        if quote?.id == next.id { isFocused = true }
      }
    }
    // Stay mounted until the message field takes first responder so closing does not drop the keyboard.
    .task(id: CloseKey(isOpen: isOpen, isFocused: isFocused)) {
      guard !isOpen, shown != nil else { return }
      if isFocused {
        // motion-allow: sleep-visual-timer -- fallback unmount if the message field cannot take first responder
        try? await Task.sleep(for: .milliseconds(300))
      }
      guard !Task.isCancelled, !isOpen else { return }
      shown = nil
      draft = ""
    }
  }

  private struct CloseKey: Equatable {
    var isOpen: Bool
    var isFocused: Bool
  }

  private func editor(for current: ComposerQuote) -> some View {
    let saved = current.comment ?? ""
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasText = !trimmed.isEmpty
    let changed = trimmed != saved.trimmingCharacters(in: .whitespacesAndNewlines)
    let emphasized = hasText || changed
    let saveLabel = if !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      "Save"
    } else if hasText {
      "Add Comment"
    } else {
      "Done"
    }

    return VStack(alignment: .leading, spacing: 4) {
      QuotePreview(text: current.text, maxLines: 4)
        .padding(.trailing, 12)
        .padding(.bottom, 2)
        .accessibilityIdentifier("quote-comment-preview")

      HStack(alignment: .bottom, spacing: 0) {
        TextField("Add an optional comment…", text: $draft, axis: .vertical)
          .font(.body)
          .lineLimit(1...4)
          .textInputAutocapitalization(.sentences)
          .submitLabel(.done)
          .focused($isFocused)
          .onSubmit {
            if isOpen { onSave(current.id, draft) }
          }
          .onKeyPress(.return, phases: .down) { press in
            guard isOpen, !press.modifiers.contains(.shift) else { return .ignored }
            onSave(current.id, draft)
            return .handled
          }
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .accessibilityLabel("Add an optional comment…")
          .accessibilityIdentifier("quote-comment-field")

        Button {
          if isOpen { onCancel() }
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.secondary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel")
        .accessibilityIdentifier("quote-comment-cancel")

        Button {
          if isOpen { onSave(current.id, draft) }
        } label: {
          Image(systemName: "checkmark")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(emphasized ? Color.primary : Color.secondary)
            .frame(width: tunedDiameter, height: tunedDiameter)
            .background(Color(.secondarySystemFill), in: Circle())
            .overlay {
              if emphasized {
                Circle().strokeBorder(Color(.separator), lineWidth: 1)
              }
            }
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(saveLabel)
        .accessibilityRemoveTraits(.isSelected)
        .accessibilityIdentifier("quote-comment-save")
      }
    }
    .padding(.leading, 18)
    .padding(.trailing, 6)
    .padding(.top, 14)
    .padding(.bottom, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
