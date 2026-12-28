import UIKit

// MARK: - Image previews

/// Image previews: the list says which previews the reader
/// sees, and eases a row whose image changes its height.
extension TranscriptListViewController: AgentImageViewport {
  var imageViewportView: UIView { collectionView }

  /// Nothing while a session opens: what previews read and redraw would
  /// change cells while the list lands. Then between the header and the composer.
  var imageViewportVisibleRect: CGRect {
    guard visit.imagesMayShow || !imageViewportIsSettling else { return .zero }
    visit.imagesMayShow = true
    AgentImagePreviews.shared.holdEntrances(self, false)
    return visiblePart
  }

  var imageViewportOpeningRect: CGRect { hasLaidOutContent ? visiblePart : .zero }

  private var visiblePart: CGRect {
    let insets = collectionView.adjustedContentInset
    return collectionView.bounds.inset(by: UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
  }

  var imageViewportIsSettling: Bool {
    !visit.imagesMayShow && (!hasLaidOutContent || CACurrentMediaTime() < visit.arrivalsGlideAfter)
  }

  func imageContentRevised(in view: UIView, delta: CGFloat) {
    guard let cell = sequence(first: view, next: \.superview).first(where: { $0 is UICollectionViewCell }) as? UICollectionViewCell
    else { return }
    // Its new height is measured, even mid-growth (`reusesMeasurement`).
    // Before asking where it is: a cell prepared ahead of the scroll, or in
    // the middle of an update, has no index path yet.
    (cell as? TranscriptHostingCell)?.invalidateMeasurement()
    guard let item = collectionView.indexPath(for: cell).flatMap(dataSource.itemIdentifier(for:)) else { return }
    if !isRevised(item) { forgetReadingRowDeltas(of: item) }
    visit.revisedRows[item] = CACurrentMediaTime()
    if abs(delta) > 0.5, isReadingRow(item) {
      let isAboveLine = view.convert(view.bounds, to: collectionView).maxY <= readingTop
      visit.aboveReadingDeltas[item, default: 0] += isAboveLine ? delta : 0
      visit.readingRowDeltas[item, default: 0] += delta
    }
    scheduleRowResize(for: item)
  }

  /// Whether the line a browsing reader reads is inside this row. (A row
  /// wholly above it is compensated whole, one below it can't move it.)
  private func isReadingRow(_ item: ItemID) -> Bool {
    guard case .message = item, hasLaidOutContent, visit.behavior.mode == .browsing || isUserScrolling,
          let frame = layoutFrame(for: item) else { return false }
    return frame.minY < readingTop && !isAboveReadingAnchor(item: item, frame)
  }

  func forgetReadingRowDeltas(of item: ItemID) {
    visit.aboveReadingDeltas[item] = nil
    visit.readingRowDeltas[item] = nil
  }

  /// Whether the row's content changed by itself just now (`imageContentRevised`).
  func isRevised(_ item: ItemID, at now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
    visit.revisedRows[item].map { now - $0 < Self.revisionWindow } ?? false
  }

  /// Another session: no row keeps image state.
  func clearImagePreviewState() {
    AgentImagePreviews.shared.holdEntrances(self, false)
    imageRowGrowth.values.forEach { $0.settle() }
    imageRowGrowth = [:]
    visit.revisedRows = [:]
    visit.pendingLinkPreviewRepaints = []
    visit.aboveScreenResize = 0
    visit.aboveScreenResizeBase = nil
    visit.aboveScreenResizeOffset = nil
    visit.readingRowResize = nil
    visit.aboveReadingDeltas = [:]
    visit.readingRowDeltas = [:]
    visit.pendingResizeItems = []
    visit.isRowResizeScheduled = false
  }

  /// After the list's layout pass: rows above the screen that changed height
  /// move the offset by as much, so what's on screen stays put. Returns how
  /// far that took the reader.
  @discardableResult
  func takeAboveScreenResize() -> CGFloat {
    // `resizeGrowingRows` and `resizePendingRows` take it after their layout.
    guard !isResizingRows else { return 0 }
    let delta = visit.aboveScreenResize, inReadingRow = visit.readingRowResize
    guard abs(delta) > 0.5 || inReadingRow != nil, let base = visit.aboveScreenResizeBase,
          abs(collectionView.contentSize.height - base) > 0.5 else {
      // Still to come, from wherever the view is by then. The row being read
      // easing to its new height moved nothing.
      visit.aboveScreenResizeOffset = nil
      if inReadingRow == 0 { visit.readingRowResize = nil }
      if delta == 0 { visit.aboveScreenResizeBase = nil }
      return 0
    }
    let start = visit.aboveScreenResizeOffset ?? collectionView.contentOffset.y
    visit.aboveScreenResize = 0
    visit.aboveScreenResizeBase = nil
    visit.aboveScreenResizeOffset = nil
    visit.readingRowResize = nil
    let target = max(contentOffsetBounds.lowerBound, start + delta)
    let anchor = visit.prependLayoutAnchor
    scrollTrace?.expectOffsetChange("above-screen-resize")
    handleBehavior(.viewportRode(by: target - start))
    if abs(collectionView.contentOffset.y - target) > 0.01 { moveOffset(to: target) }
    // The row being read keeps its top in the list, so
    // `stabilizePrependLayoutAnchor` can't tell it changed: the row goes up
    // the screen by what changed above the line, and is held there from now on.
    if visit.prependLayoutAnchor != nil {
      let raised = (inReadingRow ?? 0) + target - start - delta
      visit.prependLayoutAnchor = anchor.map { ($0.stableID, $0.minY, $0.screenY - raised) }
    }
    return target - start
  }

  func noteAboveScreenResize(_ delta: CGFloat, inReadingRow: Bool = false) {
    if visit.aboveScreenResizeBase == nil {
      visit.aboveScreenResizeBase = collectionView.contentSize.height
      visit.aboveScreenResizeOffset = collectionView.contentOffset.y
    }
    visit.aboveScreenResize += delta
    if inReadingRow { visit.readingRowResize = (visit.readingRowResize ?? 0) + delta }
  }

  func imageGrowth(for stableID: String) -> AgentImageRowGrowth {
    if let growth = imageRowGrowth[stableID] { return growth }
    let growth = AgentImageRowGrowth()
    imageRowGrowth[stableID] = growth
    return growth
  }

  /// Each growing row's growth still to come, for the blocks below its
  /// images. A row that lands lets go where it lands (`fittedHeight`).
  func syncImageGrowth() {
    guard !imageRowGrowth.isEmpty else { return }
    // Rows that left the transcript keep nothing.
    if imageRowGrowth.count > visit.messageRowsByStableID.count {
      imageRowGrowth = imageRowGrowth.filter { visit.messageRowsByStableID[$0.key] != nil }
    }
    for (stableID, rowGrowth) in imageRowGrowth {
      guard let growth = visit.growths[.message(stableID)] else { continue }
      rowGrowth.update(remaining: growth.target - growth.height)
    }
  }

  // MARK: - Media availability & fallback paths

  func bindMediaFallbackProviders() {
    let provider: @MainActor () -> [String] = { [weak self] in
      self?.mediaFallbackPaths() ?? []
    }
    inlineAudioPlayer.fallbackPathsProvider = provider
    inlineVideoPlayer.fallbackPathsProvider = provider
  }

  /// Cached tool/transcript path candidates for bare-name resolution, so cell
  /// dequeues during scrolling stay O(1) even in 1,000-item sessions.
  func mediaFallbackPaths() -> [String] {
    let source = heldConfiguration ?? configuration
    let key = MediaFallbackKey(
      count: source.entries.count,
      firstID: source.entries.first?.id,
      lastID: source.entries.last?.id,
      directory: source.directory,
      completedTools: lastCompletedToolCount
    )
    if cachedFallbackKey == key, let cachedFallbackPaths { return cachedFallbackPaths }
    var items: [OpenCodeTranscriptItem] = []
    items.reserveCapacity(source.entries.count)
    for entry in source.entries {
      switch entry {
      case let .single(item): items.append(item)
      case let .userGroup(_, group, _): items.append(contentsOf: group)
      case let .toolGroup(_, tools): items.append(contentsOf: tools)
      case .toolGroupMedia, .replyEnd: break
      }
    }
    let paths = AgentFileLookup.transcriptCandidates(from: items, directory: source.directory)
    cachedFallbackKey = key
    cachedFallbackPaths = paths
    return paths
  }

  func resetMediaFallbackCache() {
    cachedFallbackKey = nil
    cachedFallbackPaths = nil
    lastCompletedToolCount = 0
  }

  /// Re-checks previously missing/unready media when a run settles, a tool
  /// finishes, or the app returns to the foreground.
  func recheckMissingMedia() {
    let serverID = configuration.server.persistenceID
    let directory = configuration.directory
    mediaAvailability.bumpGeneration(serverID: serverID, directory: directory)
    AgentImagePreviews.shared.recheckMissing(serverID: serverID, directory: directory)
    markdownImageLoader.recheckMissing(serverID: serverID)
  }

  func noteMediaChanges(from old: Configuration, to next: Configuration, sessionChanged: Bool) {
    let completed = Self.completedToolCount(in: next.entries)
    let previousCompleted = lastCompletedToolCount
    lastCompletedToolCount = completed
    guard !sessionChanged else { return }
    let runSettled = old.isRunning && !next.isRunning
    // Ignore older history prepends, which only add already-finished tools.
    let sameHead = old.entries.first?.id == next.entries.first?.id
    let toolFinished = sameHead && completed > previousCompleted
    if runSettled || toolFinished {
      cachedFallbackPaths = nil
      recheckMissingMedia()
    }
  }

  static func completedToolCount(in entries: [TranscriptEntry]) -> Int {
    var count = 0
    for entry in entries {
      switch entry {
      case let .single(.tool(_, call)) where call.status == .completed:
        count += 1
      case let .toolGroup(_, tools):
        for item in tools {
          if case let .tool(_, call) = item, call.status == .completed { count += 1 }
        }
      default:
        break
      }
    }
    return count
  }
}
