import UIKit

/// A session opened from the drawer (with Quick Session Opening) shows the rows that fill the screen first, and gets the rows above
/// them on the next frame, which hold the text in place. Every other change is put in place at once.
extension TranscriptListViewController {
  /// What rows shown ahead of their session report: the store still has the old one.
  struct HeldActions {
    let identity: TranscriptIdentity?
    var actions: [SessionFeature.Action] = []
    /// Where the screen sends its own.
    let send: (SessionFeature.Action) -> Void
  }

  /// Another session's rows ahead of the screen that will hand them over (`SessionScrollEdgeBridge.holdsRows`), or the
  /// ones the screen has again (with its own `send` when the store moved before SwiftUI updated this view).
  func showRows(_ next: Configuration, send currentSend: ((SessionFeature.Action) -> Void)? = nil) {
    let screenSend = currentSend ?? heldActions?.send ?? send
    if scrollEdgeBridge.holdsRows {
      if heldActions == nil || heldActions?.identity != next.transcriptIdentity {
        heldActions = HeldActions(identity: next.transcriptIdentity, send: screenSend)
      }
      send = { [weak self] in self?.heldActions?.actions.append($0) }
    } else {
      send = screenSend
    }
    update(
      configuration: next, composerHeight: targetComposerHeight, top: top, reduceMotion: reduceMotion,
      layoutTuning: layoutTuning, jumpRequest: lastJumpRequest
    )
    if !scrollEdgeBridge.holdsRows {
      if currentSend != nil { releaseHeldActions() } else { heldActions = nil }
    }
    view.alpha = 1
  }

  /// Drops buffered early-row actions and restores the screen's own `send` closure.
  func dropHeldActions() {
    guard let held = heldActions else { return }
    heldActions = nil
    send = held.send
  }

  /// The screen has handed its rows over: what they reported ahead of it goes to their session, or nowhere when another
  /// one opened. After this update, as the first frame's work does.
  func releaseHeldActions() {
    guard let held = heldActions else { return }
    heldActions = nil
    guard let identity = held.identity, identity == configuration.transcriptIdentity, !held.actions.isEmpty else { return }
    let generation = sessionChangeGeneration
    let target = send
    DispatchQueue.main.async { [weak self] in
      guard let self, sessionChangeGeneration == generation, heldActions == nil, !scrollEdgeBridge.holdsRows else { return }
      held.actions.forEach(target)
    }
  }

  func opensInSteps(_ next: Configuration) -> Bool {
    next.opensInSteps && next.sessionID != nil && !next.entries.isEmpty
      && view.window != nil && motionClock.schedulesDisplayLink() && !readSceneInBackground()
  }

  /// The rows from the end that fill the screen, or all of them when there are few.
  func showScreenful(of next: Configuration, previousConfiguration: Configuration?, isInitial: Bool) {
    guard let start = screenfulStart(in: next) else {
      configuration = next
      applySnapshot(from: next, previousConfiguration: previousConfiguration, isInitial: isInitial)
      return
    }
    var screen = next
    screen.entries = Array(next.entries[start...])
    screen.hasEarlierItems = false
    configuration = screen
    // Before applying the tail snapshot so configured cells read the full transcript's media fallback paths.
    heldConfiguration = next
    applySnapshot(from: screen, previousConfiguration: previousConfiguration, isInitial: isInitial)
    // Guessed too short: the rows above are needed on this frame.
    if !hasLaidOutContent || collectionView.contentOffset.y <= contentOffsetBounds.lowerBound + 1 {
      finishOpening()
    } else {
      scheduleOpeningStep()
    }
  }

  /// Puts everything held back in place now.
  func finishOpening() {
    guard let next = heldConfiguration else { return }
    dropOpening()
    let shown = configuration
    configuration = next
    if shown.isRunning, !next.isRunning { textReveal.settleAll() }
    applySnapshot(from: next, previousConfiguration: shown, isInitial: false)
    if visit.pendingRowRedraw, !isAnimatingDisclosure, !isPromoting {
      visit.pendingRowRedraw = false
      redrawMessageRows()
    }
  }

  func dropOpening() {
    heldConfiguration = nil
    openingLink?.isEnabled = false
    openingLink = nil
  }

  private func scheduleOpeningStep() {
    openingLink?.isEnabled = false
    let generation = sessionChangeGeneration
    openingLink = .afterCommit(in: view) { [weak self] in
      guard let self, sessionChangeGeneration == generation, heldConfiguration != nil else { return }
      finishOpening()
      refreshReplySelection()
      if perfRows != nil {
        perfRenderPending = true
        reportRenderedSnapshot()
      }
    }
  }

  private func screenfulStart(in next: Configuration) -> Int? {
    guard next.entries.count > 4 else { return nil }
    func index(reaching height: CGFloat, above end: Int) -> Int? {
      var reached: CGFloat = 0
      return next.entries[..<end].indices.last { index in
        reached += Self.roughHeight(of: next.entries[index])
        return reached >= height
      }
    }
    guard var start = index(reaching: collectionView.bounds.height, above: next.entries.endIndex) else { return nil }
    // The reader lands on what is new when it doesn't fit, with only what the header covers above it.
    if let mark = next.newMessages {
      guard let new = next.entries.firstIndex(where: { $0.id == mark.entryID }),
            let above = index(reaching: 64, above: new) else { return nil }
      start = min(start, above)
    }
    return start > 1 ? start : nil
  }

  /// Low rather than high: too few rows are noticed and corrected on the same frame.
  private static func roughHeight(of entry: TranscriptEntry) -> CGFloat {
    guard case let .single(.assistantMarkdown(_, blocks, _)) = entry else { return 32 }
    return blocks.reduce(0) { height, block in
      switch block.kind {
      case let .paragraph(text), let .blockquote(text), let .heading(_, text), let .numberedItem(_, text), let .listItem(_, _, text):
        height + 22 * CGFloat(1 + text.characters.count / 50)
      default: height + 44
      }
    }
  }
}
