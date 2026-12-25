import ComposableArchitecture
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// A long paste (`PastedText`) as a card: its name and length over its first
/// lines. In the composer it sits with images and files; on a sent message,
/// where its images go. A tap opens the whole text (and lets the user edit a
/// pending composer paste when `onSave` is supplied).
struct PastedTextCard: View {
  /// The whole text, read only when the card is opened.
  let text: String
  /// What the card shows, computed once with the text.
  let summary: PastedTextSummary
  /// Its zoom source, so the viewer opens out of the card.
  let id: String
  var width: CGFloat = 240
  var height: CGFloat? = nil
  var fill: Color = Color(.secondarySystemBackground)
  var cornerRadius: CGFloat = TranscriptMetrics.cardCornerRadius
  /// Tight trailing corners where a sent card meets another surface of its run.
  var corners = UserSurfaceCorners.round
  /// Room on the header's trailing end for a remove button over the corner.
  var headerTrailingInset: CGFloat = 0
  /// Saves edits made in the viewer and returns whether the draft accepted
  /// them; nil keeps the viewer read-only.
  var onSave: ((String) -> Bool)? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isEditable: Bool { onSave != nil && summary.isEditable }

  var body: some View {
    Button(action: open) { face }
      .buttonStyle(.plain)
      .transcriptDragSource(
        .pastedText(text: text, name: PastedText.name),
        cornerRadius: cornerRadius
      )
      .accessibilityLabel(PastedText.name)
      .accessibilityValue(summary.summary)
      .accessibilityHint(isEditable ? "Opens the text to view or edit" : "Opens the text")
      .accessibilityIdentifier("pasted-text-card")
  }

  private var face: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "doc.plaintext")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(PastedText.name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer(minLength: 6)
        Text(summary.length)
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .lineLimit(1)
      }
      .padding(.trailing, headerTrailingInset)
      VStack(alignment: .leading, spacing: 1) {
        ForEach(Array(summary.preview.enumerated()), id: \.offset) { _, line in
          Text(line)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      // The text goes on past the card.
      .mask(LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .black.opacity(0.25), location: 1)], startPoint: .top, endPoint: .bottom))
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(width: width, alignment: .topLeading)
    .frame(minHeight: height ?? 0, alignment: .top)
    .background(fill, in: corners.shape(radius: cornerRadius))
    .contentShape(corners.shape(radius: cornerRadius))
    .mediaZoomSource(id: id, cornerRadius: cornerRadius)
  }

  private func open() {
    let text = text
    let summary = summary
    let onSave = onSave
    MediaPresenter.present(sourceID: id, isMedia: false, reducesMotion: reduceMotion, screenName: "Pasted Text Viewer") { _ in
      PastedTextViewer(text: text, summary: summary, onSave: onSave)
    }
  }
}

/// The whole paste, with Copy and Share. Pending composer pastes (with
/// `onSave` and lines within `PastedTextSummary.plainLineBytes`) open directly
/// in an editable TextKit 2 text view without focusing the keyboard on open.
/// Read-only pastes show numbered and wrapped lines in the code viewer, built
/// off the main actor, or a read-only text view past 2 MB or a 16 KB line.
struct PastedTextViewer: View {
  let text: String
  let summary: PastedTextSummary
  var onSave: ((String) -> Bool)? = nil
  @State private var document: AgentTextDocument?
  @State private var wrapsLines = true
  @State private var copied = false
  @State private var isDirty = false
  @State private var isEditing = false
  @State private var isConfirmingDiscard = false
  @State private var saveFailed = false
  @State private var editor = PastedTextEditorBuffer()
  @Dependency(\.haptics) private var haptics
  @Dependency(\.pasteboard) private var pasteboard
  @Environment(\.dismiss) private var dismiss
  @Environment(\.mediaViewer) private var viewer

  var isEditable: Bool { onSave != nil && summary.isEditable }
  private var blocksInteractiveDismiss: Bool { isEditable && (isDirty || isEditing) }

  var body: some View {
    NavigationStack {
      content
        .background(Color(.systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
              Text(PastedText.name).font(.headline)
              Text(isDirty ? "Edited" : summary.summary).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
          }
          ToolbarItem(placement: .cancellationAction) {
            if isDirty {
              Button("Cancel", role: .cancel) { cancelTapped() }
                .accessibilityIdentifier("pasted-text-cancel")
                // Anchor to Cancel so iOS 26+ presents the popover from the button, not over the bar.
                .confirmationDialog("Discard changes?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                  Button("Discard Changes", role: .destructive) { close() }
                  Button("Keep Editing", role: .cancel) {}
                }
            } else {
              Button("Done") { close() }
                .accessibilityIdentifier("pasted-text-done")
            }
          }
          if isDirty {
            // Fold Copy and Share into a menu while dirty so Done sits apart and the title stays untruncated.
            ToolbarItem(placement: .primaryAction) {
              Menu("More", systemImage: "ellipsis") {
                copyAndShareActions
              }
              .accessibilityIdentifier("pasted-text-more")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { save() }
                .accessibilityIdentifier("pasted-text-done")
            }
          } else {
            ToolbarItemGroup(placement: .primaryAction) {
              if !isEditable, !summary.opensAsPlainText {
                Button(wrapsLines ? "Don’t Wrap Lines" : "Wrap Lines", systemImage: wrapsLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing") {
                  wrapsLines.toggle()
                }
              }
              copyAndShareActions
            }
          }
        }
        .onChange(of: isDirty) { _, dirty in
          if !dirty { isConfirmingDiscard = false }
        }
        .alert("Couldn’t Save Changes", isPresented: $saveFailed) {
          Button("Copy Text") { copyCurrentText() }
          Button("OK", role: .cancel) {}
        } message: {
          Text("This pasted text can no longer be edited in the draft. Copy your edits before closing to keep them.")
        }
        .task(id: copied) {
          guard copied else { return }
          // motion-allow: sleep-visual-timer -- Copied's 1.5 s hold, a dwell
          try? await Task.sleep(for: .seconds(1.5))
          copied = false
        }
        .task {
          guard !isEditable, document == nil else { return }
          document = await Self.document(for: text)
        }
    }
    .interactiveDismissDisabled(blocksInteractiveDismiss)
    .onAppear { syncViewerDismissGuard() }
    .onChange(of: blocksInteractiveDismiss) { _, _ in syncViewerDismissGuard() }
    .onDisappear {
      viewer?.setInteractiveDismissDisabled(false)
      viewer?.onEscape = nil
    }
    .accessibilityIdentifier("pasted-text-viewer")
  }

  @ViewBuilder
  private var copyAndShareActions: some View {
    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
      copyCurrentText()
      copied = true
    }
    .contentTransition(.symbolEffect(.replace))
    .accessibilityIdentifier("pasted-text-copy")
    if isEditable {
      let editor = editor
      let fallback = text
      ShareLink(
        item: PastedTextShareItem { editor.currentText(fallback: fallback) },
        preview: SharePreview(PastedText.name)
      )
    } else {
      ShareLink(item: text)
    }
  }

  @ViewBuilder
  private var content: some View {
    if isEditable {
      // Load the raw text rather than `AgentTextDocument`, which folds lines
      // over 4 KB with hard newlines for display.
      PastedPlainTextView(
        text: text,
        isEditable: true,
        buffer: editor,
        onDirtyChange: { isDirty = $0 },
        onEditingChange: { isEditing = $0 }
      )
      .ignoresSafeArea(.container, edges: .bottom)
      .accessibilityIdentifier("pasted-text-plain")
    } else if let document {
      if summary.opensAsPlainText {
        PastedPlainTextView(text: document.text)
          .ignoresSafeArea(edges: .bottom)
          .accessibilityIdentifier("pasted-text-plain")
      } else {
        AgentCodeView(document: document, wrapsLines: wrapsLines)
      }
    } else {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func syncViewerDismissGuard() {
    guard let viewer else { return }
    viewer.setInteractiveDismissDisabled(blocksInteractiveDismiss)
    viewer.onEscape = isEditable ? { cancelTapped() } : nil
  }

  private func cancelTapped() {
    guard isDirty else {
      close()
      return
    }
    // Past the per-keystroke comparison cap, undo can return the buffer to the
    // exact original text while `isDirty` stays true; check once before asking.
    if !editor.hasMarkedText, editor.currentText(fallback: text).utf8.elementsEqual(text.utf8) {
      close()
      return
    }
    isConfirmingDiscard = true
  }

  private func copyCurrentText() {
    haptics.play(.tap)
    let pasteboard = pasteboard
    let current = isEditable ? editor.currentText(fallback: text) : text
    Task { await pasteboard.setString(current) }
  }

  private func save() {
    guard editor.commit(original: text, onSave: onSave) else {
      saveFailed = true
      return
    }
    close()
  }

  private func close() {
    editor.endEditing()
    if let viewer { viewer.dismiss() } else { dismiss() }
  }

  /// Plain lines, never highlighted: built off the main actor.
  @concurrent
  static func document(for text: String) async -> AgentTextDocument {
    AgentTextDocument(plainText: text)
  }
}

/// Holds the live `UITextView` reference so edits stay in UIKit's text storage
/// instead of copying a potentially multi-megabyte string into SwiftUI state on
/// every keystroke.
@MainActor
final class PastedTextEditorBuffer {
  weak var textView: UITextView?

  var hasMarkedText: Bool { textView?.markedTextRange != nil }

  func currentText(fallback: String, committingMarkedText: Bool = false) -> String {
    guard let textView else { return fallback }
    if committingMarkedText, textView.markedTextRange != nil {
      textView.unmarkText()
    }
    return textView.text ?? fallback
  }

  /// Commits marked text and invokes `onSave` when the UTF-8 bytes differ from
  /// `original`. Returns `false` (leaving the live buffer intact) when `onSave`
  /// rejects the edit.
  func commit(original: String, onSave: ((String) -> Bool)?) -> Bool {
    let current = currentText(fallback: original, committingMarkedText: true)
    guard !current.utf8.elementsEqual(original.utf8), let onSave else { return true }
    return onSave(current)
  }

  func endEditing() {
    textView?.resignFirstResponder()
  }
}

/// Reads the live editor buffer only when the share sheet asks for it.
nonisolated struct PastedTextShareItem: Transferable, Sendable {
  let load: @MainActor @Sendable () -> String

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .utf8PlainText) { item in
      Data((await item.load()).utf8)
    }
  }
}

/// A TextKit 2 text view for editing pending pastes and for reading text too
/// big for SwiftUI rows.
struct PastedPlainTextView: UIViewRepresentable {
  let text: String
  var isEditable = false
  var buffer: PastedTextEditorBuffer? = nil
  var onDirtyChange: ((Bool) -> Void)? = nil
  var onEditingChange: ((Bool) -> Void)? = nil

  func makeCoordinator() -> Coordinator {
    Coordinator(initialText: text, onDirtyChange: onDirtyChange, onEditingChange: onEditingChange)
  }

  func makeUIView(context: Context) -> BoundedPlainTextView {
    makeTextView(coordinator: context.coordinator)
  }

  func makeTextView(coordinator: Coordinator) -> BoundedPlainTextView {
    let view = BoundedPlainTextView(usingTextLayoutManager: true)
    view.isEditable = isEditable
    view.isSelectable = true
    view.dataDetectorTypes = []
    view.alwaysBounceVertical = true
    view.backgroundColor = .clear
    view.font = AgentTextDocument.codeUIFont
    view.adjustsFontForContentSizeCategory = true
    view.textColor = ThemePalette.uiText
    view.textContainer.lineFragmentPadding = 0
    view.textContainerInset = UIEdgeInsets(top: TranscriptMetrics.standard, left: TranscriptMetrics.standard, bottom: TranscriptMetrics.standard, right: TranscriptMetrics.standard)
    view.isFindInteractionEnabled = true
    view.text = text
    if isEditable {
      // Keep pasted code, JSON, and CLI flags verbatim while leaving prose
      // autocorrection and spell checking at system defaults like the composer.
      view.smartQuotesType = .no
      view.smartDashesType = .no
      view.smartInsertDeleteType = .no
      view.keyboardDismissMode = .interactive
      coordinator.initialUTF16Length = view.textStorage.length
      view.delegate = coordinator
      buffer?.textView = view
    }
    return view
  }

  func updateUIView(_ view: BoundedPlainTextView, context: Context) {
    // Never overwrite `view.text` here: doing so jumps the caret and clears undo.
    context.coordinator.onDirtyChange = onDirtyChange
    context.coordinator.onEditingChange = onEditingChange
    if isEditable {
      buffer?.textView = view
    }
  }

  @MainActor
  final class Coordinator: NSObject, UITextViewDelegate {
    /// Above this UTF-16 length, avoid scanning the whole buffer on every
    /// keystroke when the length matches; `Cancel` and `Done` compare once.
    static let exactCompareUTF16Limit = 64 * 1024

    private let initialText: String
    var initialUTF16Length: Int
    var onDirtyChange: ((Bool) -> Void)?
    var onEditingChange: ((Bool) -> Void)?
    private(set) var isDirty = false

    init(
      initialText: String,
      onDirtyChange: ((Bool) -> Void)?,
      onEditingChange: ((Bool) -> Void)?
    ) {
      self.initialText = initialText
      self.initialUTF16Length = initialText.utf16.count
      self.onDirtyChange = onDirtyChange
      self.onEditingChange = onEditingChange
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
      onEditingChange?(true)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
      onEditingChange?(false)
    }

    func textViewDidChange(_ textView: UITextView) {
      let dirty: Bool
      if textView.markedTextRange != nil {
        dirty = true
      } else if textView.textStorage.length != initialUTF16Length {
        dirty = true
      } else if initialUTF16Length <= Self.exactCompareUTF16Limit {
        dirty = !(textView.textStorage.string as NSString).isEqual(to: initialText)
      } else {
        dirty = true
      }
      guard dirty != isDirty else { return }
      isDirty = dirty
      onDirtyChange?(dirty)
    }
  }

  final class BoundedPlainTextView: UITextView {
    override var accessibilityValue: String? {
      get {
        let storage = textStorage
        guard storage.length > 4_096 else { return super.accessibilityValue }
        let nsString = storage.string as NSString
        let range = nsString.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: 4_096))
        return nsString.substring(with: range)
      }
      set { super.accessibilityValue = newValue }
    }
  }
}
