import SwiftUI

/// The dictation error row inside the composer: tap the message to expand or
/// collapse it, Retry when a cached recording can be retried, and × to dismiss.
struct DictationErrorBanner: View {
  let message: String
  let canRetry: Bool
  let isRetrying: Bool
  let onRetry: () -> Void
  let onDismiss: () -> Void

  @State private var isExpanded = false

  var body: some View {
    HStack(alignment: .top, spacing: 6) {
      Button {
        isExpanded.toggle()
      } label: {
        Text(message)
          .font(.footnote)
          .foregroundStyle(.red)
          .lineLimit(isExpanded ? 8 : 1)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .openCodeTapTarget()
      .accessibilityLabel(message)
      .accessibilityHint(isExpanded ? "Show less" : "Show more")
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

      if canRetry {
        Button(action: onRetry) {
          if isRetrying {
            ProgressView().controlSize(.small)
          } else {
            Text("Retry").font(.footnote.weight(.semibold))
          }
        }
        .disabled(isRetrying)
        .openCodeTapTarget()
        .accessibilityLabel(isRetrying ? "Retrying dictation" : "Retry dictation")
        .accessibilityIdentifier("dictation-error-retry")
      }

      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.caption.weight(.semibold))
          .accessibilityHidden(true)
      }
      .buttonStyle(.plain)
      .openCodeTapTarget()
      .accessibilityLabel("Dismiss dictation error")
      .accessibilityIdentifier("dictation-error-dismiss")
    }
    .padding(.horizontal, 14)
    .composerFolds()
  }
}
