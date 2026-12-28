import QuartzCore
import UIKit

extension TranscriptListViewController {
  /// Whether a row's new height grows in now rather than landing: only for
  /// a following reader at rest, as arrivals glide, and never off screen.
  /// A promotion's two steps and its spring: rows take their height at once.
  var isPromoting: Bool { AnimationTimeScale.shared.now() < visit.promotionMotionUntil }

  var growsRows: Bool {
    (glidesArrivals || growsUnderKeyboard) && rowsMayGrow
  }

  /// The keyboard moving under a following reader changes the viewport, but
  /// a streaming line still grows in: the ride moves the model offset beneath
  /// the keyboard's additive animation. Landed, it pops a line in one frame.
  private var growsUnderKeyboard: Bool {
    guard let move = keyboardMove, move.follows, let pinned = visit.pinnedGeometry else { return false }
    let geometry = currentPinGeometry
    return !reduceMotion && hasLaidOutContent && CACurrentMediaTime() >= visit.arrivalsGlideAfter && !isUserScrolling
      && geometry.width == pinned.width && geometry.height == pinned.height && !timelineGate.isPaused
  }

  /// A row whose content changed after it was drawn (`revisedRows`) grows
  /// even while the opening settles: only the first frame's own rows sizing
  /// themselves land then. A catch-up still lands. With Image Previews a
  /// browsing reader's grows too: the view holds while the text below eases down.
  private var growsChangedRows: Bool {
    !reduceMotion && hasLaidOutContent && CACurrentMediaTime() >= visit.catchUpLandsUntil
      && currentPinGeometry == visit.pinnedGeometry
      && !isUserScrolling && !timelineGate.isPaused
      && (rowsMayGrow || visit.behavior.mode == .browsing && !isAnimatingDisclosure
        && !isApplyingAnimatedDifferences && !isHandlingExplicitJump && !isJumpGliding && !isPromoting)
  }

  /// Whether every inserted row joins just above a row on screen (a reply's
  /// tool row its settlement adds above the text already streaming). Those
  /// grow in like rows at the end; landed, all above them jumps at once.
  func joinOnScreen(_ inserted: Set<ItemID>, in items: [ItemID]) -> Bool {
    guard !inserted.isEmpty else { return false }
    let visible = collectionView.bounds
    return inserted.allSatisfy { item in
      guard let index = items.firstIndex(of: item),
            let next = items[(index + 1)...].first(where: { !inserted.contains($0) }),
            let frame = layoutFrame(for: next) else { return false }
      return frame.intersects(visible)
    }
  }

  /// How long a row's content revision waits for its new height.
  static let revisionWindow: CFTimeInterval = 1

  private var rowsMayGrow: Bool {
    visit.behavior.mode == .following && !isAnimatingDisclosure && !isApplyingAnimatedDifferences
      && !isHandlingExplicitJump && !isJumpGliding && !isPromoting
  }


  /// The height a row takes for its measured one (see `TranscriptHostingCell`).
  func fittedHeight(for item: ItemID, measured: CGFloat, frame: CGRect) -> CGFloat {
    // Image Previews: a row above the screen (or above a browsing reader's
    // reading row) whose images changed its height lands at once, and the
    // offset takes the change on after the pass.
    if case let .message(stableID) = item, visit.heldHeights[item] == nil, isRevised(item),
       hasLaidOutContent, abs(measured - frame.height) > 0.5, isAboveReadingAnchor(item: item, frame) {
      traceLanding(item, from: frame.height, to: measured, frame: frame, "revised-above")
      visit.revisedRows[item] = nil
      forgetReadingRowDeltas(of: item)
      visit.growths[item] = nil
      visit.settledHeights[item] = measured
      imageRowGrowth[stableID]?.settle()
      if compensatesAboveScreen {
        noteAboveScreenResize(measured - frame.height)
      }
      return measured
    }
    if let held = visit.heldHeights[item] {
      if abs(measured - held) > 0.5 { visit.heldResizedItems[item] = measured }
      return held
    }
    if case let .message(stableID) = item, visit.aboveReadingDeltas[item] != nil,
       let landed = landAboveReadingLine(item, stableID: stableID, measured: measured, frame: frame) {
      return landed
    }
    // A row resized only by its place in a run of user messages (a margin
    // closing as another message joins it) isn't new content: it lands,
    // unless it is also absorbing a removed neighbour's height.
    let runResized = visit.runResizedItems.remove(item) != nil
    if runResized, visit.removedHeights[item] == nil {
      traceLanding(item, from: visit.settledHeights[item], to: measured, frame: frame, "run")
      visit.growths[item] = nil
      visit.settledHeights[item] = measured
      if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
      return measured
    }
    if var growth = visit.growths[item] {
      // A disclosure takes over the row's edge, and a jump, the keyboard, a
      // new width, or the reader browsing again end the ease: it lands at
      // once. Under the reader's finger it carries on; the finger owns the offset.
      guard !isAnimatingDisclosure,
            growth.continues(atWidth: frame.width),
            growsRows || growth.changedRow && growsChangedRows || isUserScrolling else {
        traceLanding(item, from: growth.height, to: measured, frame: frame, "cut")
        visit.growths[item] = nil
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
        visit.settledHeights[item] = measured
        return measured
      }
      let removed = visit.removedHeights.removeValue(forKey: item) ?? 0
      if removed > 0.5 { growth.absorb(removed, to: measured) }
      // More than a screen behind, what has arrived is a catch-up too: it
      // lands. At the glide's speed a fast reply or a burst of images would go
      // on opening long after its end, laid out again on every frame.
      let behind = measured - growth.height
      if collectionView.bounds.height > 0, abs(behind) > collectionView.bounds.height {
        traceLanding(item, from: growth.height, to: measured, frame: frame, "behind")
        visit.growths[item] = nil
        visit.growthEdges[item] = nil
        visit.settledHeights[item] = measured
        answerRevision(of: item)
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
        if isApplyingSnapshot {
          visit.appliedGrowth += max(0, behind)
        } else if visit.growths.isEmpty {
          visit.ride.reset()
        }
        return measured
      }
      if removed > 0.5 {
        visit.growths[item] = growth
        // The growth changed course: image holds re-base on it, as on a retarget.
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
        return growth.height
      }
      if abs(measured - growth.target) > 0.25 {
        growth.retarget(measured)
        visit.growths[item] = growth
        answerRevision(of: item)
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
      } else if case let .message(stableID) = item {
        // The target holds: changes that cancel out never get a growth of their own.
        imageRowGrowth[stableID]?.measuredUnchanged()
      }
      return growth.height
    }
    // A new row taller than the screen is a catch-up: it lands. Others
    // start a pixel tall: a row of no height may lose its cell.
    let entering = visit.enteringItems.remove(item) != nil && measured <= collectionView.bounds.height
    // A browsing reader's row its snapshot just revised (`markBrowsingRevisions`).
    let browsingRevised = visit.browsingRevisedRows[item].map { CACurrentMediaTime() - $0 < Self.revisionWindow } ?? false
    // A row on screen changing from the height it was drawn at.
    let changedFrom: CGFloat? = if !entering, !runResized, let settled = visit.settledHeights[item], abs(measured - settled) > 0.5,
              abs(measured - settled) <= collectionView.bounds.height,
              frame.minY < collectionView.contentOffset.y + collectionView.bounds.height,
              growsRows || growsChangedRows && (visit.revisedRows[item] != nil || browsingRevised),
              !isAboveReadingAnchor(item: item, frame) {
      settled
    } else {
      nil
    }
    var from: CGFloat? = entering ? min(displayPixel, measured) : changedFrom
    // A row that left beside it: this one starts with its height, so the
    // rows below close up instead of jumping.
    if let removed = visit.removedHeights.removeValue(forKey: item) {
      from = (from ?? (runResized ? measured : visit.settledHeights[item]) ?? measured) + removed
    }
    // Only a row its content marked as changed (`imageContentRevised`), just now,
    // or one a browsing reader's snapshot revised on screen.
    let imageRevised = (changedFrom != nil || entering) && isRevised(item)
    if imageRevised { answerRevision(of: item) }
    let changedRow = imageRevised || changedFrom != nil && browsingRevised
    if changedFrom != nil { visit.browsingRevisedRows[item] = nil }
    guard let from, abs(from - measured) > 0.5, growsRows || changedRow && growsChangedRows else {
      let previous = visit.settledHeights[item]
      traceLanding(item, from: previous ?? frame.height, to: measured, frame: frame,
                   previous == nil ? "unsettled" : growsRows ? "above" : "still")
      visit.settledHeights[item] = measured
      if case let .message(stableID) = item, let growth = imageRowGrowth[stableID] {
        // A new height landing at once leaves nothing to hold below an image;
        // the same height leaves a change it hasn't grown for yet held.
        if let previous, abs(previous - measured) > 0.5 { growth.settle() } else { growth.measuredUnchanged() }
      }
      return measured
    }
    visit.growthEdges[item] = nil
    var growth = RowGrowth(
      from: from, to: measured, at: AnimationTimeScale.shared.now(at: motionClock.now()), width: frame.width,
      // An image or link row opens to its content on `Motion.layout`.
      springDuration: imageRevised ? Motion.layout.curve().duration : nil
    )
    growth.changedRow = changedRow
    visit.growths[item] = growth
    if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
    syncImageGrowth()
#if DEBUG
    LabMarks.mark("row_growth_started", sessionID: configuration.sessionID)
#endif
    if isApplyingSnapshot { visit.appliedGrowth += max(0, measured - from) }
    startMotionLink()
    return from
  }

  /// Whether what a row above the reader changed by is taken on after this
  /// layout. A snapshot's apply holds the reader by its own anchor instead.
  private var compensatesAboveScreen: Bool { !isApplyingSnapshot || isResizingRows }

  /// The row has its new height, unless more is on its way above the line
  /// being read: its revision is answered.
  private func answerRevision(of item: ItemID) {
    if visit.aboveReadingDeltas[item] == nil { visit.revisedRows[item] = nil }
  }

  /// Images above the line being read changed the height of the row being
  /// read: that part of the change lands at once and the view takes it on
  /// (`takeAboveScreenResize`), so the line stays put. Only what changed below
  /// it is left to ease, from there. Returns the row's height when nothing is.
  private func landAboveReadingLine(_ item: ItemID, stableID: String, measured: CGFloat, frame: CGRect) -> CGFloat? {
    guard let expected = visit.aboveReadingDeltas[item] else { return nil }
    guard isRevised(item), hasLaidOutContent, visit.behavior.mode == .browsing || isUserScrolling else {
      forgetReadingRowDeltas(of: item)
      return nil
    }
    let before = visit.growths[item]?.target ?? visit.settledHeights[item] ?? frame.height
    // Measured before SwiftUI took the change on: it's still to come.
    let change = measured - before
    guard abs(change) > 0.5 else { return nil }
    guard expected != 0 else {
      // Only below the line: the row's top is what holds it. A snapshot's
      // apply and a growth's frame see to that themselves.
      forgetReadingRowDeltas(of: item)
      if !isApplyingSnapshot { noteAboveScreenResize(0, inReadingRow: true) }
      return nil
    }
    guard compensatesAboveScreen else {
      // A snapshot's anchor holds the row's top, not a line inside it: the
      // row keeps its height until the pass right after, which can.
      scheduleRowResize(for: item)
      return visit.growths[item]?.height ?? before
    }
    // Every image's change is in: the part above the line is what they said it
    // is, even as one below makes up for it. Otherwise it's at most the change.
    let all = visit.readingRowDeltas[item] ?? expected
    let shift = abs(change - all) <= 0.5 ? expected : Self.part(of: expected, in: change)
    // Another image above the line may not have reached SwiftUI yet.
    if abs(shift) > 0.5, abs(expected - shift) > 0.5 {
      visit.aboveReadingDeltas[item] = expected - shift
      visit.readingRowDeltas[item] = all - change
    } else {
      forgetReadingRowDeltas(of: item)
    }
    guard abs(shift) > 0.5 else { return nil }
    noteAboveScreenResize(shift, inReadingRow: true)
    imageRowGrowth[stableID]?.land(shift)
    if var growth = visit.growths[item] {
      growth.absorb(shift, to: growth.target + shift)
      visit.growths[item] = growth
      return nil
    }
    visit.settledHeights[item] = before + shift
    guard abs(measured - before - shift) <= 0.5 else { return nil }
    traceLanding(item, from: before, to: measured, frame: frame, "above-line")
    visit.settledHeights[item] = measured
    answerRevision(of: item)
    imageRowGrowth[stableID]?.measuredUnchanged()
    return measured
  }

  /// How much of an expected change is in the change there was, never more
  /// and never the other way.
  static func part(of expected: CGFloat, in change: CGFloat) -> CGFloat {
    expected > 0 ? min(expected, max(0, change)) : max(expected, min(0, change))
  }

  /// A browsing reader's rows this apply reconfigured: one on screen below
  /// the reading row grows to its new height in `fittedHeight`; above it, the
  /// apply's anchor holds the view; off screen, it just lays out.
  func markBrowsingRevisions(_ items: Set<ItemID>, isRepaint: Bool) {
    guard visit.behavior.mode == .browsing, !isRepaint, hasLaidOutContent else { return }
    let now = CACurrentMediaTime()
    visit.browsingRevisedRows = visit.browsingRevisedRows.filter { now - $0.value < Self.revisionWindow }
    for item in items {
      if case .message = item { visit.browsingRevisedRows[item] = now }
    }
  }

  /// Advances every growing row one frame. Growing, the rows below it stay
  /// where they are on screen and the rows above glide up: the view rides
  /// the growth. Shrinking, the rows below close up and the reader settles
  /// onto the new end like any end that shrank.
  func stepGrowths(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    let rawFrame = min(max(targetTimestamp - timestamp, 1.0 / 240.0), 1.0 / 30.0)
    frameDuration = AnimationTimeScale.shared.scaledDelta(rawFrame)
    let virtualTarget = AnimationTimeScale.shared.now(at: targetTimestamp)
    // Each growing row's cell, and the rows whose growth ends this frame: a
    // growth's last frame measures, so the row lands on its real height.
    var cells: [UICollectionViewCell] = []
    var finishing: Set<ItemID> = []
    var offscreen: [IndexPath] = []
    for (item, var growth) in visit.growths {
      guard let indexPath = dataSource.indexPath(for: item) else {
        visit.growths[item] = nil
        continue
      }
      let cell = collectionView.cellForItem(at: indexPath)
      let onScreen = layoutFrame(at: indexPath)?.insetBy(dx: 0, dy: -1).intersects(collectionView.bounds) == true
      if cell == nil, !onScreen {
        // Off screen: it takes its full height when it's next measured. Above
        // the screen (Image Previews), the offset takes the rest on.
        if let frame = layoutFrame(at: indexPath), isAboveReadingAnchor(item: item, frame) {
          if !isApplyingSnapshot {
            noteAboveScreenResize(growth.target - growth.height)
          }
          visit.revisedRows[item] = nil
        }
        visit.growths[item] = nil
        visit.settledHeights[item] = nil
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
        offscreen.append(indexPath)
        continue
      }
      // A hitch is not caught up in one leap: at most a frame's motion per frame.
      growth.advance(by: frameDuration, upTo: virtualTarget)
      if growth.isFinished {
        visit.growths[item] = nil
        visit.growthEdges[item] = nil
        visit.settledHeights[item] = growth.target
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.growthFinished() }
      } else {
        visit.growths[item] = growth
        visit.growthEdges[item] = (cell as? TranscriptHostingCell)?.growthEdge ?? visit.growthEdges[item]
      }
      if growth.isFinished { finishing.insert(item) }
      if let cell { cells.append(cell) }
    }
    // Nothing a row shows changes in a growth's frame, only the height a
    // growing row is given: every row on screen answers from what SwiftUI
    // already measured (a row whose growth ends here measures once), and no
    // row gets a new content configuration.
    let reusing = reuseMeasurements(except: finishing)
    resizeGrowingRows(rides: true) {
      for cell in cells {
        cell.contentView.invalidateIntrinsicContentSize()
        cell.invalidateIntrinsicContentSize()
      }
      if !offscreen.isEmpty {
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateItems(at: offscreen)
        collectionView.collectionViewLayout.invalidateLayout(with: context)
      }
    }
    for cell in reusing { cell.reusesMeasurement = false }
    syncImageGrowth()
    // A row that landed mid-frame, screens taller: too far to glide.
    if visit.ride.deficit > collectionView.bounds.height * BottomSpring.arrivalReach,
       visit.behavior.mode == .following, !isUserScrolling, !springActive {
      landArrivals()
      UIView.performWithoutAnimation {
        landOnLastItem()
        settleAtEnd()
      }
      return
    }
    guard visit.growths.isEmpty else { return }
    if visit.ride.deficit > 0.5, visit.behavior.mode == .following, !isUserScrolling, !reduceMotion, !springActive {
      // What the rows grew beyond the ride's speed: the follower takes it on
      // at the speed the ride had, rather than from rest.
      visit.ride.reset()
      springToBottom(kind: .arrival)
      let initialVelocity = visit.bottomSpring?.speed ?? BottomSpring.arrivalSpeed
      visit.bottomSpring?.velocity = initialVelocity
    } else {
      visit.ride.reset()
      settleShrunkEnd()
    }
  }

  /// Has every row on screen answer from what SwiftUI last measured while a
  /// batch update asks it for its size, except `measuring` and any row whose
  /// content just changed by itself: asked before SwiftUI takes the change
  /// on, it would answer with (and keep) the height it had. The caller clears
  /// `reusesMeasurement` on the cells returned once the layout is done.
  private func reuseMeasurements(except measuring: Set<ItemID>) -> [TranscriptHostingCell] {
    let now = CACurrentMediaTime()
    return collectionView.visibleCells.compactMap { cell in
      guard let cell = cell as? TranscriptHostingCell, !cell.reusesMeasurement else { return nil }
      if let item = collectionView.indexPath(for: cell).flatMap(dataSource.itemIdentifier(for:)),
         measuring.contains(item) || visit.pendingResizeItems.contains(item) || isRevised(item, at: now) { return nil }
      cell.reusesMeasurement = true
      return cell
    }
  }

  /// Sizes a row whose content changed by itself again on the next turn of
  /// the main queue, once for everything that changed in this one. SwiftUI
  /// changing a row's size makes UIKit ask for it in the same frame; this is
  /// for a row UIKit didn't ask, or asked too early.
  func scheduleRowResize(for item: ItemID) {
    visit.pendingResizeItems.insert(item)
    guard !visit.isRowResizeScheduled else { return }
    visit.isRowResizeScheduled = true
    let generation = sessionChangeGeneration
    DispatchQueue.main.async { [weak self] in
      guard let self, self.sessionChangeGeneration == generation, self.visit.isRowResizeScheduled else { return }
      self.visit.isRowResizeScheduled = false
      self.resizePendingRows()
    }
  }

  private func resizePendingRows() {
    guard let first = visit.pendingResizeItems.first else { return }
    // Never inside another layout, which compensates for its own changes.
    guard !isApplyingSnapshot, !isAnimatingDisclosure, !isExecutingCommands, !isInLayoutSubviews else {
      scheduleRowResize(for: first)
      return
    }
    // A row that changes again during this pass gets one of its own.
    let pending = visit.pendingResizeItems
    visit.pendingResizeItems = []
    // Off screen, a row is measured as it comes back (`willDisplay`).
    let cells = pending.compactMap { item -> TranscriptHostingCell? in
      guard let cell = visibleCell(for: item) as? TranscriptHostingCell else { return nil }
      // Changed since it was measured, or measured and not given that height.
      let isHeldBack = cell.measuredHeight > 0 && visit.growths[item] == nil && abs(cell.measuredHeight - cell.bounds.height) > 0.5
      guard cell.needsMeasurement || isHeldBack else { return nil }
      if case .message = item, !isRevised(item) { visit.revisedRows[item] = CACurrentMediaTime() }
      return cell
    }
    guard hasLaidOutContent, !cells.isEmpty else { return }
    let offsetBefore = collectionView.contentOffset.y
    let holdsReader = visit.behavior.mode == .browsing || isUserScrolling
    if holdsReader, visit.prependLayoutAnchor == nil { captureBrowsingLayoutAnchor() }
    let reusing = reuseMeasurements(except: pending)
    layoutResizedRows(compensates: true) {
      for cell in cells {
        cell.contentView.invalidateIntrinsicContentSize()
        cell.invalidateIntrinsicContentSize()
      }
    }
    for cell in reusing { cell.reusesMeasurement = false }
    if visit.growths.isEmpty { visit.ride.reset() }
    // As after any layout pass, once UIKit's own move is undone.
    if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
    takeAboveScreenResize()
    if holdsReader { stabilizePrependLayoutAnchorToConvergence() }
    if visit.revealGlide == nil, layoutMetricsChanged(viewport) { reportLayoutChanged() }
  }

  /// Every growing row lands at its height: a jump measuring its way, a
  /// catch-up, the session leaving the screen. The caller places the view.
  func finishGrowths() {
    visit.ride.reset()
    guard !visit.growths.isEmpty else { return }
    let items = Array(visit.growths.keys)
    visit.growths = [:]
    visit.growthEdges = [:]
    imageRowGrowth.values.forEach { $0.settle() }
    let cells = items.compactMap(visibleCell(for:))
    resizeGrowingRows(rides: false) {
      cells.forEach {
        if let configuration = $0.contentConfiguration {
          $0.contentConfiguration = configuration
        }
        $0.contentView.invalidateIntrinsicContentSize()
        $0.invalidateIntrinsicContentSize()
      }
    }
  }

  /// A promotion takes over the rows still growing in on screen: each one's
  /// height as drawn now, for the promotion's spring to carry on from. Landed
  /// at once, they'd push the rows below down a whole row in one frame.
  func handGrowthsToPromotion() -> [ItemID: CGFloat] {
    let cells = visit.growths.keys.compactMap { item in visibleCell(for: item).map { (item, $0) } }
    guard !reduceMotion, !cells.isEmpty else {
      finishGrowths()
      return [:]
    }
    let drawn = Dictionary(uniqueKeysWithValues: cells.compactMap { item, _ in visit.growths[item].map { (item, $0.height) } })
    visit.ride.reset()
    visit.growths = [:]
    visit.growthEdges = [:]
    imageRowGrowth.values.forEach { $0.settle() }
    // Measured again in the promotion's held layout.
    for (_, cell) in cells {
      if let configuration = cell.contentConfiguration { cell.contentConfiguration = configuration }
      cell.contentView.invalidateIntrinsicContentSize()
      cell.invalidateIntrinsicContentSize()
    }
    return drawn
  }

  /// Lays the rows out again at once, without animation. The caller puts the
  /// view back: `viewDidLayoutSubviews` reports nothing meanwhile, and with
  /// `compensates` what changed above the reader is noted for it to take on.
  private func layoutResizedRows(compensates: Bool, _ invalidate: () -> Void) {
    let wasApplying = isApplyingSnapshot, wasResizing = isResizingRows
    isApplyingSnapshot = true
    isResizingRows = compensates
    defer {
      isApplyingSnapshot = wasApplying
      isResizingRows = wasResizing
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    UIView.performWithoutAnimation {
      invalidate()
      collectionView.performBatchUpdates(nil)
      collectionView.layoutIfNeeded()
      collectionView.layoutIfNeeded()
    }
    CATransaction.commit()
  }

  private func resizeGrowingRows(rides: Bool, _ invalidate: () -> Void) {
    var offsetBefore = collectionView.contentOffset.y
    var endBefore = contentOffsetBounds.upperBound
    var heightBefore = collectionView.contentSize.height
    let holdsReader = visit.behavior.mode == .browsing || isUserScrolling
    if rides, holdsReader, visit.prependLayoutAnchor == nil { captureBrowsingLayoutAnchor() }
    layoutResizedRows(compensates: rides, invalidate)
    var taken: CGFloat = 0
    if rides, visit.aboveScreenResize != 0 || visit.readingRowResize != nil {
      // A row above the reader changed in this frame: the view takes that at
      // once, and rides only what grew below. A browsing reader's anchor puts
      // right what a row off screen only estimated; a follower has none.
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
      if !holdsReader {
        visit.aboveScreenResize = Self.part(of: visit.aboveScreenResize, in: collectionView.contentSize.height - heightBefore)
      }
      taken = takeAboveScreenResize()
      offsetBefore += taken
      endBefore += taken
      heightBefore += taken
    }
    let delta = collectionView.contentSize.height - heightBefore
    guard abs(delta) > 0.001 || taken != 0 || visit.ride.deficit > 0.5 || abs(collectionView.contentOffset.y - offsetBefore) > 0.01 else { return }
    // The layout ran synchronously here, so any offset change in it was
    // UIKit's (keeping a row above the screen in place), never the reader's.
    guard rides, visit.behavior.mode == .following, !isUserScrolling else {
      visit.ride.reset()
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
      if rides, abs(delta) > 0.001 || taken != 0, holdsReader, visit.prependLayoutAnchor != nil {
        stabilizePrependLayoutAnchor()
      }
      visit.lastLayoutViewport = viewport
      return
    }
    guard abs(delta) > 0.001 || visit.ride.deficit > 0.5 else { return }
    // A follower already on its way carries on; the ride only pins the end.
    if isJumpGliding {
      visit.ride.reset()
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
      visit.lastLayoutViewport = viewport
      return
    }
    if springActive { visit.ride.reset() }
    let rideSpeed = visit.bottomSpring?.speed ?? visit.growths.values.first?.capturedSpeed ?? BottomSpring.arrivalSpeed
    let minFrame = (1.0 / 120.0) * min(1.0, AnimationTimeScale.shared.scale)
    let step = CGFloat(rideSpeed) * CGFloat(max(frameDuration, minFrame))
    // A spring carries the reader onto an end that moved (the chrome, or a
    // send's new row below). Rows growing meanwhile are ridden on top of it,
    // so the spring's lag never adds theirs and the rows at the end don't
    // sink before rising (a line typed, or a steer sent, while a reply streams).
    if let kind = visit.bottomSpring?.kind, kind == .viewport || kind == .keyboard || kind == .arrival {
      // A reader past the end (the end coming down) lets the growth fill in.
      let grown = offsetBefore <= endBefore + 0.5 ? contentOffsetBounds.upperBound - endBefore : 0
      let offset = offsetBefore + min(max(0, grown), step)
      if abs(collectionView.contentOffset.y - offset) > 0.01 {
        scrollTrace?.expectOffsetChange("grow")
        moveOffset(to: offset)
      }
      visit.lastLayoutViewport = viewport
      return
    }
    let offset = visit.ride.offset(from: offsetBefore, endBefore: endBefore, end: contentOffsetBounds.upperBound, step: step)
    if abs(collectionView.contentOffset.y - offset) > 0.01 {
      scrollTrace?.expectOffsetChange("grow")
      moveOffset(to: offset)
    }
    if abs(offset - contentOffsetBounds.upperBound) < 0.5 { visit.pinnedGeometry = currentPinGeometry }
    visit.lastLayoutViewport = viewport
    if offset > contentOffsetBounds.upperBound + 0.5 { settleShrunkEnd() }
  }
}
