import ComposableArchitecture
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct ComposerTextSyncTests {
  @Test
  func choosingASuggestionAtTheEndPlacesTheCaretAfterTheChip() async {
    let fixture = ComposerAutocompleteTests()
    let store = fixture.makeStore(configureState: {
      $0.draft = "@kit"
      $0.autocomplete.activeTrigger = .init(mode: .mention, query: "kit", key: "at:0", utf16Start: 0, utf16End: 4)
      $0.autocomplete.rows = [.skill(fixture.sampleSkills[0])]
      $0.autocomplete.selectedRowID = "skill:kit-motion"
    })
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.resignFirstResponder(); view.removeFromSuperview(); window.isHidden = true }
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    let input = ComposerTextInput(
      text: .constant(store.state.draft), currentText: { store.state.draft },
      isFocused: .constant(true), expanded: true, onImagePaste: { _ in }, autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 4, length: 0)

    let chip = fixture.chip(0, .skill(fixture.sampleSkills[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "@kit-motion "
      $0.autocomplete.chips = [chip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = chip
      $0.autocomplete.closePopover()
    }
    #expect(store.state.autocomplete.caretUTF16Offset == nil, "nil means end, not preserve")
    bridge.caretUTF16Offset = store.state.autocomplete.caretUTF16Offset
    bridge.chips = store.state.autocomplete.chips
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 12, length: 0))
    view.insertText("x")
    #expect(view.text == "@kit-motion x")
  }

  @Test
  func dictationIntoAFocusedComposerPlacesTheCaretAfterTheInsertedWords() {
    let fixture = ComposerAutocompleteTests()
    var state = SessionFeature.State(server: fixture.server, session: fixture.session, cachedItems: [])
    state.draft = "Existing draft"
    state.dictationPhase = .recording
    state.dictationBase = "Existing draft "
    state.autocomplete.setCaret(offset: 3, draftLength: (state.draft as NSString).length)
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.resignFirstResponder(); view.removeFromSuperview(); window.isHidden = true }
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    bridge.caretUTF16Offset = state.autocomplete.caretUTF16Offset
    let input = ComposerTextInput(
      text: .init(get: { state.draft }, set: { state.draft = $0 }), currentText: { state.draft },
      isFocused: .constant(true), expanded: true, onImagePaste: { _ in }, autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 3, length: 0)

    state.showDictation("dictated words")
    #expect(state.composerFocusRequest == 0)
    #expect(state.autocomplete.caretUTF16Offset == nil)
    bridge.caretUTF16Offset = state.autocomplete.caretUTF16Offset
    input.configure(view, coordinator: coordinator)
    #expect(view.text == "Existing draft dictated words")
    #expect(view.selectedRange == NSRange(location: 29, length: 0))
    view.insertText("!")
    #expect(view.text == "Existing draft dictated words!")
  }

  @Test(arguments: [false, true])
  func replacingAMiddleWordSurvivesALaggingLayoutSnapshot(autocomplete: Bool) {
    var presented = "the quick brown fox"
    var published = presented
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = autocomplete
    let input = ComposerTextInput(
      text: .init(get: { presented }, set: { published = $0 }),
      currentText: { published },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in },
      autocompleteBridge: autocomplete ? bridge : nil
    )
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 160, height: 80))
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)

    // Double-tapping "quick" selects this UTF-16 range. UIKit replaces it
    // before SwiftUI has delivered the binding's new snapshot to layout.
    view.selectedRange = NSRange(location: 4, length: 5)
    view.insertText("s")
    #expect(published == "the s brown fox")
    _ = input.measureSize(width: 160, uiView: view, animatesHeight: true)
    input.configure(view, coordinator: coordinator)
    #expect(view.text == "the s brown fox")
    #expect(view.selectedRange == NSRange(location: 5, length: 0))

    presented = published
    input.configure(view, coordinator: coordinator)
    view.insertText("low")
    #expect(view.text == "the slow brown fox")
    #expect(published == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))

    // A still-retained layout snapshot cannot undo a later edit either.
    _ = input.measureSize(width: 160, uiView: view)
    #expect(view.text == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))

    // Real reducer replacements, including returning to an earlier value,
    // still apply; we don't blacklist strings that were once typed.
    published = "the quick brown fox"
    input.configure(view, coordinator: coordinator)
    #expect(view.text == published)
    published = ""
    input.configure(view, coordinator: coordinator)
    #expect(view.text.isEmpty)
    #expect(view.selectedRange == NSRange(location: 0, length: 0))
  }

  @Test
  func layoutReenteringBeforeTheBindingCommitsCannotOverwriteTheEdit() {
    var draft = "the quick brown fox"
    var reenter: (() -> Void)?
    let input = ComposerTextInput(
      text: .init(get: { draft }, set: { newText in
        reenter?()
        draft = newText
      }),
      currentText: { draft },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in }
    )
    let view = ImagePasteTextView()
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    reenter = { _ = input.measureSize(width: 160, uiView: view, animatesHeight: true) }
    view.selectedRange = NSRange(location: 4, length: 5)
    view.insertText("s")
    view.insertText("low")
    #expect(view.text == "the slow brown fox")
    #expect(draft == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))
  }

  @Test
  func focusedProgrammaticChangesPreserveAndClampSelectionUnlessFocusWasRequested() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer {
      view.resignFirstResponder()
      view.removeFromSuperview()
      window.isHidden = true
    }
    var draft = "🐈 quick brown fox"
    var input = ComposerTextInput(
      text: .init(get: { draft }, set: { draft = $0 }),
      currentText: { draft },
      isFocused: .constant(true),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 3, length: 5)

    // Echoing equal text does not collapse a selection, even with an old
    // autocomplete caret value (a selection is represented there as zero).
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    bridge.caretUTF16Offset = 0
    input.autocompleteBridge = bridge
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 5))
    input.autocompleteBridge = nil

    draft += "!"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 5))
    #expect(!view.pinsToEnd)
    draft = "🐈 hi"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 2))
    draft = "🐈"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 2, length: 0))

    // Quote/restore's explicit focus request places the caret at the end.
    draft = "Quoted text"
    input.autocompleteBridge = bridge
    input.focusRequest += 1
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 11, length: 0))
    #expect(view.pinsToEnd)
  }
  @Test
  func programmaticClearEndsActiveInputSessionAndClampsStaleDictationRanges() throws {
    var draft = "Dictated sentence before tapping send"
    var focusChanges = 0
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
    root.view.addSubview(view)
    defer {
      _ = view.resignFirstResponder()
      view.removeFromSuperview()
      window.isHidden = true
      window.rootViewController = nil
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
          UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
        ]
      )
    }

    let input = ComposerTextInput(
      text: .init(get: { draft }, set: { draft = $0 }),
      currentText: { draft },
      isFocused: .init(get: { true }, set: { _ in focusChanges += 1 }),
      expanded: true,
      onImagePaste: { _ in },
      autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())

    // Simulate active dictation placeholder + marked composition + stale range captured before clear.
    let staleRange = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument)
    let placeholder = view.insertDictationResultPlaceholder
    #expect(view.hasDictationPlaceholder)
    view.removeDictationResultPlaceholder(placeholder, willInsertResult: false)
    view.setMarkedText("listening", selectedRange: NSRange(location: 9, length: 0))

    // applyTextStyling skips rewriting storage while markedTextRange != nil.
    let genBefore = bridge.stylingGeneration
    bridge.applyTextStyling(in: view)
    #expect(bridge.stylingGeneration == genBefore)

    // End active dictation/composition session on Send, then clear draft.
    view.finishInputSessionForProgrammaticSend(keepingFocus: true)
    draft = ""
    input.configure(view, coordinator: coordinator)
    #expect(view.text.isEmpty)
    #expect(view.markedTextRange == nil)
    #expect(!view.hasDictationPlaceholder)
    #expect(view.undoManager?.canUndo != true)
    #expect(view.isFirstResponder)
    #expect(focusChanges == 0, "Focus binding never flickers during input-session reset")

    // Late stale range / dictation callbacks after clear clamp safely instead of throwing NSRangeException.
    if let staleRange {
      view.selectedTextRange = staleRange
      #expect(view.selectedRange == NSRange(location: 0, length: 0))
      view.replace(staleRange, withText: "late")
      #expect(view.text == "late")
    }
    view.text = ""
    #expect(view.selectedRange == NSRange(location: 0, length: 0))
  }

  @Test
  func onLineGrowthFiresOnlyWhenTypedEditChangesFittedHeight() {
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 280, height: 24))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.removeFromSuperview(); window.isHidden = true }
    let state = ComposerLineGrowthState()
    var draft = "hi"
    var returnKeySends = false
    func makeInput() -> ComposerTextInput {
      ComposerTextInput(
        text: Binding(get: { draft }, set: { draft = $0 }),
        currentText: { draft },
        isFocused: .constant(true),
        expanded: true,
        onImagePaste: { _ in },
        onLineGrowth: { state.trigger($0) },
        returnKeySends: returnKeySends
      )
    }
    var input = makeInput()
    let coordinator = input.makeCoordinator()
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    #expect(state.generation == 0)

    // Same-line edit stays quiet.
    view.text = "hi!"
    coordinator.textViewDidChange(view)
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    #expect(state.generation == 0)

    // Adding a line emits the growth spring once.
    view.text = "hi!\nline 2"
    coordinator.textViewDidChange(view)
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    #expect(state.generation == 1)
    #expect(state.animation != nil)

    // Reduce Motion skips the spring.
    coordinator.reduceMotion = true
    view.text = "hi!\nline 2\nline 3"
    coordinator.textViewDidChange(view)
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    #expect(state.generation == 1)

    // A single appended newline when Return sends skips the spring.
    coordinator.reduceMotion = false
    returnKeySends = true
    input = makeInput()
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    view.text = draft + "\n"
    coordinator.textViewDidChange(view)
    #expect(state.generation == 1)

    // A non-send trailing newline (Shift-Return or paste) still animates growth.
    draft = "hi!\nline 2\nline 3"
    view.text = draft
    input = makeInput()
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 280, uiView: view)
    view.performNonSendEdit {
      view.text = draft + "\n"
      coordinator.textViewDidChange(view)
    }
    #expect(state.generation == 2)
  }

  @Test
  func sizeThatFitsCachesAlternatingWidthsUntilContentChanges() {
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 360, height: 40))
    view.font = .systemFont(ofSize: 17)
    view.text = "Can you check why the drawer stutters when four sessions stream at once?"
    let narrow = CGSize(width: 140, height: CGFloat.greatestFiniteMagnitude)
    let wide = CGSize(width: 520, height: CGFloat.greatestFiniteMagnitude)
    let a1 = view.sizeThatFits(narrow)
    let b1 = view.sizeThatFits(wide)
    #expect(a1.height > b1.height, "Narrow width wraps taller than wide width")
    #expect(view.sizeThatFitsMeasurementsForTesting == 2)

    for _ in 0..<3 {
      #expect(view.sizeThatFits(narrow) == a1)
      #expect(view.sizeThatFits(wide) == b1)
    }
    #expect(view.sizeThatFitsMeasurementsForTesting == 2, "Alternating probe widths hit the cache")

    // Filling past the 4-size LRU keeps the refreshed narrow width and evicts wide (unlike FIFO or unbounded).
    _ = view.sizeThatFits(CGSize(width: 200, height: CGFloat.greatestFiniteMagnitude))
    _ = view.sizeThatFits(CGSize(width: 300, height: CGFloat.greatestFiniteMagnitude))
    #expect(view.sizeThatFits(narrow) == a1) // refresh narrow above wide
    #expect(view.sizeThatFitsMeasurementsForTesting == 4)
    _ = view.sizeThatFits(CGSize(width: 420, height: CGFloat.greatestFiniteMagnitude)) // evicts wide
    #expect(view.sizeThatFitsMeasurementsForTesting == 5)
    #expect(view.sizeThatFits(narrow) == a1)
    #expect(view.sizeThatFitsMeasurementsForTesting == 5, "Refreshed narrow entry remains cached")
    #expect(view.sizeThatFits(wide) == b1)
    #expect(view.sizeThatFitsMeasurementsForTesting == 6, "Least-recently-used wide entry was evicted")

    // Changing text drops resident cached sizes (narrow is still resident) and measures fresh.
    view.text = "Short"
    let short = view.sizeThatFits(narrow)
    #expect(short.height < a1.height)
    #expect(view.sizeThatFitsMeasurementsForTesting == 7)
  }
}
