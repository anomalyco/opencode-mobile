import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct Wave2SessionTranscriptTests {
  private let server = OpenCodeServer(url: "https://wave2.example", username: "", password: "")
  private let project = OpenCodeProject(id: "p1", name: "one", directory: "/tmp/wave2")
  private let pick = OpenCodeModelRef(id: "picked", providerID: "example")

  private func makeSession(_ id: String = "ses_w2") -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: "Wave 2",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
  }

  private func makePending(_ id: String, text: String, chips: [ComposerAutocompleteChip] = []) -> SessionFeature.PendingPrompt {
    SessionFeature.PendingPrompt(
      messageID: id,
      text: text,
      attachments: [],
      requestEpoch: 1,
      chips: chips
    )
  }

  private func makeShellView() -> UITextView {
    let view = UITextView(usingTextLayoutManager: false)
    view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
    view.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 24, right: 16)
    view.textContainer.lineFragmentPadding = 0
    view.layoutManager.allowsNonContiguousLayout = false
    return view
  }

  private func visibleLine(in view: UITextView) -> String {
    let point = CGPoint(
      x: view.textContainerInset.left,
      y: view.contentOffset.y + view.adjustedContentInset.top - view.textContainerInset.top
    )
    let glyph = view.layoutManager.glyphIndex(for: point, in: view.textContainer)
    let index = view.layoutManager.characterIndexForGlyph(at: glyph)
    let string = view.textStorage.string as NSString
    return string.substring(with: string.lineRange(for: NSRange(location: index, length: 0)))
  }

  private func lineTop(_ index: Int, in view: UITextView) -> CGFloat {
    let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
    return view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer).minY
  }

  private static func jpeg(width: Int, height: Int) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
      .jpegData(withCompressionQuality: 0.8) { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
      }
  }

  // MARK: - s10-01: returnToComposer chip ordering

  @Test func returnToComposerAppendsChipsWhenAppendingTextAndPrependsOtherwise() {
    let firstChip = ComposerAutocompleteChip(item: .skill(.init(id: "first", name: "first", description: nil)))
    let secondChip = ComposerAutocompleteChip(item: .skill(.init(id: "second", name: "second", description: nil)))

    var appending = SessionFeature.State(server: server, draftProject: project, projects: [project])
    appending.applySessionComposer { composer in
      composer.text = "@first"
      composer.chips = [firstChip]
    }
    SessionFeature().returnToComposer(makePending("m1", text: "@second", chips: [secondChip]), appendText: true, in: &appending)
    #expect(appending.autocomplete.chips.map(\.id) == [firstChip.id, secondChip.id])
    #expect(
      AutocompleteTrigger.resolvedChipRanges(in: appending.draft, chips: appending.autocomplete.chips).map(\.chip.id)
        == [firstChip.id, secondChip.id]
    )

    var prepending = SessionFeature.State(server: server, draftProject: project, projects: [project])
    prepending.applySessionComposer { composer in
      composer.text = "@first"
      composer.chips = [firstChip]
    }
    SessionFeature().returnToComposer(makePending("m2", text: "@second", chips: [secondChip]), appendText: false, in: &prepending)
    #expect(prepending.autocomplete.chips.map(\.id) == [secondChip.id, firstChip.id])
    #expect(
      AutocompleteTrigger.resolvedChipRanges(in: prepending.draft, chips: prepending.autocomplete.chips).map(\.chip.id)
        == [secondChip.id, firstChip.id]
    )
  }

  // MARK: - s10-02: ShellOutputView prepended UTF-16 scroll anchor

  @Test func loadingEarlierMultibyteOutputKeepsVisibleLineAnchored() {
    let earlier = (0..<30).map { "\($0) café résumé 🚀🚀🚀\n" }.joined()
    let laterLines = (30..<260).map { "\($0) line \(String(repeating: "x", count: 40))\n" }
    let later = laterLines.joined()
    #expect(earlier.utf8.count > earlier.utf16.count)

    let view = makeShellView()
    let coordinator = ShellOutputTextView.Coordinator()
    coordinator.render(text: later, startCursor: earlier.utf8.count, in: view)
    coordinator.isFollowing = false

    let line100 = laterLines[..<70].joined().utf16.count
    view.setContentOffset(CGPoint(x: 0, y: lineTop(line100, in: view) + view.textContainerInset.top), animated: false)
    let before = visibleLine(in: view)
    #expect(before.hasPrefix("100 "), "\(before)")

    coordinator.render(text: earlier + later, startCursor: 0, in: view)
    #expect(coordinator.rebuilds == 2)
    #expect(visibleLine(in: view) == before)

    // Jumping past the end or rendering empty text clamps safely without crashing.
    coordinator.render(text: "tail\n", startCursor: earlier.utf8.count + later.utf8.count + 50, in: view)
    coordinator.render(text: "", startCursor: earlier.utf8.count + later.utf8.count + 100, in: view)
    #expect(view.textStorage.length == 0)
  }

  // MARK: - s10-03: restorePersistedPick runs after adoptCreatedSession

  @Test func restorePersistedDraftRestoresModelPickAfterAdoptingCreatedSession() {
    @Shared(.lastViewedSessionIDs) var lastViewed: [String: String]
    let serverID = server.persistenceID
    defer { $lastViewed.withLock { $0[serverID] = nil } }

    let created = makeSession("ses_adopted")
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    var home = withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = PromptOutbox()
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [], activeSessionIDs: [])
      )
    }

    persistence.recordOutbox(
      serverID,
      nil,
      "msg_1",
      project.directory,
      "msg_1",
      created,
      makePending("msg_1", text: "Created before crash"),
      false,
      "\(serverID)|draft:msg_1"
    )
    persistence.scheduleSessionState(serverID, created.id, .init(pendingModel: pick, requests: nil))

    var detail = SessionFeature.State(server: server, draftProject: project, projects: [project])
    withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = PromptOutbox()
    } operation: {
      home.restorePersistedDraft(into: &detail)
    }

    #expect(detail.session?.id == created.id)
    #expect(detail.pendingModel == pick)
    #expect(detail.currentModel == pick)
  }

  // MARK: - s10-04: reconcilePersistedSession on draft-to-created transition

  @Test func reconcilePersistedSessionSavesNonEmptyDraftTransitionWithoutClobbering() {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let created = makeSession("ses_created")
    let existing = OpenCodeModelRef(id: "existing", providerID: "example")

    withDependencies { $0.composerPersistence = persistence } operation: {
      var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
      let old = state.persistedSessionWatch
      state.session = created
      state.pendingModel = pick
      #expect(old != state.persistedSessionWatch)
      _ = SessionFeature().reconcilePersistedSession(from: old, in: &state)
      #expect(persistence.loadSessionState(server.persistenceID, created.id)?.pendingModel == pick)

      // An empty draft transition must not overwrite an already-saved pick for that session.
      var emptyDraft = SessionFeature.State(server: server, draftProject: project, projects: [project])
      let oldEmpty = emptyDraft.persistedSessionWatch
      emptyDraft.session = created
      emptyDraft.pendingModel = nil
      _ = SessionFeature().reconcilePersistedSession(from: oldEmpty, in: &emptyDraft)
      #expect(persistence.loadSessionState(server.persistenceID, created.id)?.pendingModel == pick)

      // Switching between two distinct non-nil sessions must not write across them.
      let other = makeSession("ses_other")
      persistence.scheduleSessionState(server.persistenceID, other.id, .init(pendingModel: existing, requests: nil))
      var switching = SessionFeature.State(server: server, session: created, cachedItems: [])
      switching.pendingModel = pick
      let oldSwitch = switching.persistedSessionWatch
      switching.session = other
      switching.pendingModel = nil
      _ = SessionFeature().reconcilePersistedSession(from: oldSwitch, in: &switching)
      #expect(persistence.loadSessionState(server.persistenceID, other.id)?.pendingModel == existing)
    }
  }

  // MARK: - s10-12: ShellPromptGlyph decays toward cruise while coasting without a home

  @Test func shellPromptGlyphDecaysAndLandsWhenCoastingWithoutReachableHome() {
    var tuning = ShellGlyphTuning.glide
    tuning.quad = 0
    tuning.impulse = 30
    let glyph = ShellPromptGlyph(.output, tuning: tuning)
    glyph.event(10)

    let dt = 1.0 / 60.0
    var coastStartVelocity: Double?
    var coastFrames = 0
    var decayedDuringCoast = false
    for _ in 0..<(60 * 30) {
      glyph.step(dt)
      if glyph.phase == .coast {
        if let startV = coastStartVelocity {
          coastFrames += 1
          if coastFrames == 10, glyph.v < startV {
            decayedDuringCoast = true
          }
        } else {
          coastStartVelocity = glyph.v
        }
      }
      if coastStartVelocity != nil, glyph.phase == .rest { break }
    }

    #expect(decayedDuringCoast)
    #expect(glyph.phase == .rest)
    #expect(glyph.v == 0)
  }

  // MARK: - s10-13: MathSyntax unmatched `\(` avoids O(n^2) rescanning

  @Test func mathSyntaxHandlesManyUnmatchedParenOpenersWithoutDroppingLaterMath() {
    let unmatched = String(repeating: #"\( "#, count: 10_000)
    let plain = MathSyntax.extractInline(unmatched)
    #expect(plain.masked == unmatched)
    #expect(plain.spans.isEmpty)

    let mixed = #"\(a\) \( \( \( \( "#
    let mixedResult = MathSyntax.extractInline(mixed)
    #expect(mixedResult.spans == [MathSyntax.InlineSpan(source: "a", delimiter: .parenthesis)])

    // A whitespace-only pair still has a closing `\)`, so a later real span is still parsed.
    let emptyThenValid = #"\(   \) \(x\)"#
    let emptyResult = MathSyntax.extractInline(emptyThenValid)
    #expect(emptyResult.spans == [MathSyntax.InlineSpan(source: "x", delimiter: .parenthesis)])
  }

  // MARK: - s10-14: MotionAudit lookup dictionary matches first row and finds snaps

  @Test func motionAuditUsesFirstMatchingPreviousRowAndDetectsSnap() {
    func makeRow(_ id: String, y: Double, h: Double = 40) -> MotionFrame.Row {
      MotionFrame.Row(id: id, y: y, h: h, alpha: 1.0, kind: "markdown", animated: false, key: nil)
    }
    func makeFrame(_ index: Int, wall: Int, rows: [MotionFrame.Row], events: [MotionFrame.Event] = []) -> MotionFrame {
      MotionFrame(
        launch: "L1",
        index: index,
        sequence: index,
        elapsed: 1,
        wall: wall,
        offset: 100,
        insetTop: 80,
        insetBottom: 90,
        contentHeight: 30_000,
        height: 956,
        cardX: 0,
        width: 440,
        gesture: false,
        motions: [],
        phase: "live",
        reduceMotion: false,
        session: "ses_w2",
        rows: rows,
        events: events
      )
    }

    var firstRows = [makeRow("dup", y: 120), makeRow("dup", y: 300)]
    var secondRows = [makeRow("dup", y: 120)]
    for i in 0..<200 {
      let y = 400 + Double(i) * 50
      firstRows.append(makeRow("r\(i)", y: y))
      secondRows.append(makeRow("r\(i)", y: i == 0 ? y + 40 : y))
    }

    let open = makeFrame(
      1,
      wall: 1_000,
      rows: firstRows,
      events: [MotionFrame.Event(name: "apply", inserted: firstRows.map(\.id), order: firstRows.map(\.id), isInitial: true)]
    )
    let next = makeFrame(2, wall: 1_016, rows: secondRows)
    let snaps = MotionAuditDetector.findings(in: [open, next]).filter { $0.kind == .snap }
    #expect(snaps.count == 1)
    #expect(snaps.first?.rows == ["r0"])
  }

  // MARK: - s10-15: ComposerPhotoViewer.detail uses cached data size when byteCount is nil

  @Test func composerPhotoViewerDetailFallsBackToCachedDataCount() {
    let bytes = Self.jpeg(width: 24, height: 16)
    let hash = String(repeating: "b", count: 64)
    let cachedAttachment = OpenCodeOutgoingAttachment(data: Data(), mime: "image/jpeg", mediaHash: hash, byteCount: nil)
    let explicitAttachment = OpenCodeOutgoingAttachment(data: Data(), mime: "image/jpeg", mediaHash: hash, byteCount: 9_999)

    let (cachedDetail, explicitDetail) = withDependencies {
      $0.mediaReferenceClient.cachedData = { $0 == hash ? bytes : nil }
    } operation: {
      (
        ComposerPhotoViewer.detail(for: cachedAttachment, image: nil),
        ComposerPhotoViewer.detail(for: explicitAttachment, image: nil)
      )
    }

    let expectedCached = ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file)
    let expectedExplicit = ByteCountFormatter.string(fromByteCount: 9_999, countStyle: .file)
    #expect(cachedDetail == "JPEG · 24 × 16 · \(expectedCached)")
    #expect(explicitDetail == "JPEG · 24 × 16 · \(expectedExplicit)")
  }
}
