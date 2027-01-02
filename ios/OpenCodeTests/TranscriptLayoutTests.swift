import SwiftUI
import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct TranscriptLayoutTests {
  @Test func keyboardLandingGlidesOverLateAttachmentHeight() throws {
    let clock = TestMotionClock()
    let (controller, _, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "keyboard-late-attachment", reduceMotion: false)
    }
    defer { window.isHidden = true }
    controller.stopBottomSpring()
    controller.hasLaidOutContent = true
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound)
    let before = list.contentOffset.y
    // This height never joined the keyboard animation; landing must not snap.
    controller.targetComposerHeight = controller.composerHeight + 60
    controller.keyboardMove = KeyboardMove(
      from: controller.bottomObstruction, to: controller.bottomObstruction,
      curve: KeyboardCurve(probe: controller.keyboardProbe, duration: 0.25, curve: 0),
      generation: 1, landsOnArrival: true, writes: controller.bottomObstruction,
      shift: 0, shiftFrom: 0, follows: true
    )
    controller.landKeyboardMove(at: nil)
    #expect(abs(list.contentOffset.y - before) < 1)
    #expect(controller.visit.bottomSpring != nil)
    let frames = MotionFrameSampler(controller, list, clock: clock)
    _ = frames.waitUntilSettledOnBottom()
    #expect(abs(list.contentOffset.y - controller.contentOffsetBounds.upperBound) < 1)
  }

  /// A layout callback delivered synchronously during an offset write must
  /// not issue another offset write. Bound the injected changes so a
  /// regression fails instead of exhausting the test runner's stack.
  @Test func layoutDuringScrollCommandDoesNotRecursivelyScroll() throws {
    let (controller, configuration, list, window) = try makeTranscriptListHarness(id: "layout", snapshot: false)
    defer { window.isHidden = true }
    list.contentOffset.y = -list.adjustedContentInset.top
    var depth = 0
    var maximumDepth = 0
    var changingViewport = false
    let observation = list.observe(\.contentOffset, options: [.old, .new]) { list, change in
      MainActor.assumeIsolated {
        guard !changingViewport, change.oldValue != change.newValue else { return }
        depth += 1
        defer { depth -= 1 }
        maximumDepth = max(maximumDepth, depth)
        guard depth < 20 else { return }
        // Model the hosting boundary changing the viewport during a layout
        // (for example a composer safe-area measurement settling).
        changingViewport = true
        list.bounds.size.height -= 1
        changingViewport = false
        (list.next as? UIViewController)?.viewDidLayoutSubviews()
      }
    }
    defer { observation.invalidate() }
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 1)
    #expect(maximumDepth > 0, "The probe must observe a real scroll command")
    #expect(maximumDepth == 1, "Layout recursively scrolled \(maximumDepth) levels deep")
  }

  @Test func reconfiguredTableSettlesAtFractionalOffsets() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    let layout = UICollectionViewCompositionalLayout.list(using: .init(appearance: .plain))
    let list = UICollectionView(frame: scene.screen.bounds, collectionViewLayout: layout)
    controller.view = list
    var count = 1
    let registration = UICollectionView.CellRegistration<TranscriptHostingCell, Int> { cell, _, _ in
      cell.layoutProbe.rowKind = "table"
      cell.contentConfiguration = UIHostingConfiguration {
        MarkdownTable(header: ["Agent", "Status", "Next action"], rows: (0..<count).map { i in
          [AttributedString("Agent \(i)"), AttributedString("A long wrapped status with several words that fills the capped column"), AttributedString("Continue")]
        })
        .padding(.horizontal, 20)
      }.margins(.all, 0)
    }
    let source = UICollectionViewDiffableDataSource<Int, Int>(collectionView: list) { list, path, id in
      list.dequeueConfiguredReusableCell(using: registration, for: path, item: id)
    }
    var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
    snapshot.appendSections([0])
    snapshot.appendItems([0])
    source.apply(snapshot, animatingDifferences: false, completion: nil)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for iteration in 0..<300 {
      count = 1 + iteration % 30
      var update = source.snapshot()
      if iteration % 17 == 0 { update.reloadItems([0]) } else { update.reconfigureItems([0]) }
      source.apply(update, animatingDifferences: false, completion: nil)
      list.layoutIfNeeded()
      list.contentOffset.y = CGFloat(iteration % 200) + 0.13
      try await Task.sleep(for: .milliseconds(5))
    }
    list.layoutIfNeeded()
    let height = list.contentSize.height
    let cell = try #require(list.cellForItem(at: IndexPath(item: 0, section: 0)) as? TranscriptHostingCell)
    try await Task.sleep(for: .milliseconds(500))
    #expect(list.contentSize.height == height)
    #expect(height.isFinite && height > 1000)
    #expect(cell.layoutProbe.maximumDepth < 4)
  }

  /// A row growing by a line (streamed text wrapping) fades in only what
  /// the growth brings: the soft edge never reaches above the height the
  /// row already showed, which dimmed the line above for a few frames.
  @Test func growthSoftEdgeNeverDimsWhatTheRowAlreadyShowed() throws {
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 28))
    cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: 45) }.margins(.all, 0)
    var shown: CGFloat = 28
    cell.fittedHeight = { measured, _ in min(measured, shown) }
    func grow(to height: CGFloat) -> CAGradientLayer? {
      shown = height
      let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
      attributes.frame = CGRect(x: 0, y: 0, width: 400, height: height)
      cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      return cell.contentView.layer.mask as? CAGradientLayer
    }
    // The growth starts where the row stood: nothing new yet, a hard edge.
    #expect(grow(to: 28) == nil)
    for height: CGFloat in [30, 34, 38, 42] {
      let mask = try #require(grow(to: height))
      let opaque = CGFloat(truncating: try #require(mask.locations?[1])) * height
      #expect(opaque >= 28 - 0.01, "the line already shown keeps full strength at \(height) pt")
    }
    // Grown to its full height: no mask.
    #expect(grow(to: 45) == nil)
  }

  /// On screen, a new line arriving mid-growth never widens the soft edge
  /// faster than the row grows, and a growth that lands with its edge still
  /// soft eases it away rather than dropping it in one frame.
  @Test func growthSoftEdgeWidensWithTheRowAndEasesAway() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    window.isHidden = false
    defer { window.isHidden = true }
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 28))
    window.addSubview(cell)
    func content(_ height: CGFloat) {
      cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: height) }.margins(.all, 0)
    }
    content(34)
    var shown: CGFloat = 28
    cell.fittedHeight = { measured, _ in min(measured, shown) }
    func grow(to height: CGFloat) -> CGFloat {
      shown = height
      let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
      attributes.frame = CGRect(x: 0, y: 0, width: 400, height: height)
      cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      return cell.drawnGrowthFade
    }
    #expect(grow(to: 28) == 0)
    #expect(abs(grow(to: 31) - 3) < 0.01)
    // Nearly there, the edge narrows to what is left.
    #expect(abs(grow(to: 33) - 1) < 0.01)
    // A new line arrives: a point of growth widens the edge by a point, not
    // to everything since the growth began (which would dim what was shown).
    content(200)
    #expect(abs(grow(to: 34) - 2) < 0.01)
    // Landed (the row reached its content) with the edge still soft: it stays, easing away.
    cell.fittedHeight = { measured, _ in measured }
    let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
    attributes.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
    cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
    cell.layoutIfNeeded()
    let mask = try #require(cell.contentView.layer.mask as? CAGradientLayer)
    // The edge keeps its size in points, however much taller the row lands.
    let leave = try #require(mask.animation(forKey: "transcript.growth.leave") as? CABasicAnimation)
    let from = try #require(leave.fromValue as? [NSNumber])
    #expect(abs((1 - from[1].doubleValue) * 200 - 2) < 0.01)
  }

  private func fit(_ cell: TranscriptHostingCell, width: CGFloat = 400) {
    let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
    attributes.frame = CGRect(x: 0, y: 0, width: width, height: cell.frame.height)
    cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
    cell.layoutIfNeeded()
  }

  /// #433: a height measured before a row's content changed never answers for
  /// the row again, even while the list has its rows reuse their measurements.
  @Test func aMeasurementAnswersOnlyForTheContentItMeasured() throws {
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 120))
    func content(_ height: CGFloat) {
      cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: height) }.margins(.all, 0)
    }
    cell.fittedHeight = { measured, _ in measured }
    content(120)
    fit(cell)
    #expect(cell.frame.height == 120)
    #expect(!cell.needsMeasurement)

    cell.reusesMeasurement = true
    let measured = cell.swiftUIMeasurementsForTesting
    fit(cell)
    #expect(cell.swiftUIMeasurementsForTesting == measured, "unchanged, it answers from what it measured")

    let revision = cell.contentRevision
    content(360)
    cell.invalidateMeasurement()
    #expect(cell.contentRevision > revision)
    #expect(cell.needsMeasurement)
    fit(cell)
    #expect(cell.frame.height == 360, "the new content is measured")
    #expect(cell.swiftUIMeasurementsForTesting == measured + 1)
    #expect(!cell.needsMeasurement)
    fit(cell)
    #expect(cell.swiftUIMeasurementsForTesting == measured + 1, "and answers from then on")
  }

  /// #433: content taller than its cell never draws over the row below, and
  /// a cell at its content's height clips nothing (pressed glass and
  /// selection handles draw past it).
  @Test func aCellClipsOnlyWhileItsContentIsTaller() throws {
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 120))
    var height: CGFloat = 120
    func content() {
      cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: height) }.margins(.all, 0)
    }
    var requests = 0
    cell.fittedHeight = { measured, _ in measured }
    cell.onNaturalHeightMismatch = { requests += 1 }
    content()
    fit(cell)
    cell.rowHost.laidOut(at: 120)
    #expect(!cell.clipsToBounds)
    #expect(requests == 0, "laid out as it was measured")
    let previousRow = cell.rowHost

    // An image lands: SwiftUI lays the row out taller before the list knows.
    height = 360
    content()
    cell.rowHost.laidOut(at: 360)
    #expect(cell.clipsToBounds)
    #expect(requests == 1)
    #expect(cell.needsMeasurement)
    cell.setNeedsLayout()
    cell.layoutIfNeeded()
    #expect(cell.clipsToBounds)
    #expect(!cell.hasGrowthMask, "not growing: a hard edge, no soft one left behind")

    fit(cell)
    #expect(cell.frame.height == 360)
    #expect(!cell.clipsToBounds)
    #expect(!cell.hasGrowthMask)

    // Shrunk by itself: nothing to clip, but the list still has to know.
    height = 200
    content()
    cell.rowHost.laidOut(at: 200)
    #expect(!cell.clipsToBounds)
    #expect(requests == 2)
    fit(cell)
    #expect(cell.frame.height == 200)

    // Reused, it hears nothing more from the row it held.
    cell.prepareForReuse()
    #expect(!cell.clipsToBounds)
    previousRow.laidOut(at: 900)
    #expect(!cell.clipsToBounds)
    #expect(cell.naturalHeight == 0)
  }

  /// A row whose content changes its own height, as an image landing in a
  /// reply does: an image, then text, then another image.
  @Observable final class SelfSizingContent {
    nonisolated deinit {}
    var upper: CGFloat
    var lower: CGFloat
    @ObservationIgnored let text: CGFloat
    @ObservationIgnored let upperImage = AgentImageRowAnchor()
    @ObservationIgnored let lowerImage = AgentImageRowAnchor()

    init(upper: CGFloat, text: CGFloat, lower: CGFloat) {
      self.upper = upper
      self.text = text
      self.lower = lower
    }

    var height: CGFloat { upper + text + lower }
  }

  private struct SelfSizingRow: View {
    let content: SelfSizingContent

    var body: some View {
      TopAnchoredRow {
        VStack(spacing: 0) {
          Color.red.frame(height: content.upper).background { AgentImageRowAnchor.Placement(anchor: content.upperImage) }
          Color.white.frame(height: content.text)
          Color.blue.frame(height: content.lower).background { AgentImageRowAnchor.Placement(anchor: content.lowerImage) }
        }
        .reportsRowHeight()
      }
    }
  }

  /// Hosts `content` in the row's cell, wired as the list wires its own.
  private func host(
    _ content: SelfSizingContent, in item: TranscriptListViewController.ItemID, of controller: TranscriptListViewController
  ) async throws -> TranscriptHostingCell {
    let cell = try #require(controller.visibleCell(for: item) as? TranscriptHostingCell)
    cell.invalidateMeasurement()
    cell.contentConfiguration = UIHostingConfiguration {
      SelfSizingRow(content: content).environment(\.transcriptRowHost, cell.rowHost)
    }
    .margins(.all, 0)
    controller.scheduleRowResize(for: item)
    #expect(await eventually { cell.naturalHeight == content.height && cell.measuredHeight == content.height })
    return cell
  }

  /// A following reader's list, at rest on its end, past the opening.
  private func makeFollowingList(id: String) throws -> (
    controller: TranscriptListViewController, configuration: TranscriptListViewController.Configuration,
    list: UICollectionView, window: UIWindow, frames: MotionFrameSampler
  ) {
    let clock = TestMotionClock()
    let (controller, configuration, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: id, count: 20, reduceMotion: false)
    }
    let frames = MotionFrameSampler(controller, list, clock: clock)
    frames.waitUntilSettledOnBottom()
    clock.now += 1
    controller.visit.arrivalsGlideAfter = 0
    controller.visit.catchUpLandsUntil = 0
    return (controller, configuration, list, window, frames)
  }

  /// #433: an image lands in one row while the row below it is still growing.
  /// The growth's next frame asks every row for its height, before SwiftUI has
  /// taken the image on: the row must not answer, or keep, the height it had.
  @Test func anImageLandingWhileAnotherRowGrowsKeepsItsHeight() async throws {
    let (controller, configuration, list, window, frames) = try makeFollowingList(id: "lost-height")
    defer { window.isHidden = true }
    let messages = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var next = configuration
    next.isRunning = true
    func stream(_ text: String) {
      next.entries = TranscriptEntry.build(
        from: messages + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))]
      )
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    }
    stream("The reply starts.")
    frames.waitUntilSettledOnBottom()

    func item(_ entryID: String) -> TranscriptListViewController.ItemID {
      .message(controller.visit.entryStableIDs[entryID] ?? entryID)
    }
    let growing = item("reply"), imageItem = item(next.entries[19].id), plainItem = item(next.entries[18].id)
    let content = SelfSizingContent(upper: 60, text: 20, lower: 0)
    let imageCell = try await host(content, in: imageItem, of: controller)
    /// Every growth ended, and nothing waits to be sized.
    func rests() -> Bool {
      if !controller.visit.growths.isEmpty { frames.stepFrame() }
      return controller.visit.growths.isEmpty && controller.visit.pendingResizeItems.isEmpty
    }
    #expect(await eventually(step: .milliseconds(1)) { rests() })
    #expect(imageCell.bounds.height == 80)
    let plainCell = try #require(controller.visibleCell(for: plainItem) as? TranscriptHostingCell)

    stream("The reply starts. " + String(repeating: "Then it carries on across several more lines. ", count: 12))
    #expect(controller.visit.growths[growing] != nil, "the row below grows")
    let imageMeasured = imageCell.swiftUIMeasurementsForTesting, plainMeasured = plainCell.swiftUIMeasurementsForTesting
    controller.imageContentRevised(in: imageCell.contentView, delta: 240)
    frames.stepFrame()
    #expect(imageCell.swiftUIMeasurementsForTesting > imageMeasured, "a row about to change is measured")
    #expect(plainCell.swiftUIMeasurementsForTesting == plainMeasured, "the others still aren't")

    // The image reaches SwiftUI in the middle of a growth's frame.
    content.upper = 300
    frames.stepFrame()
    #expect(await eventually { imageCell.naturalHeight == 320 })
    #expect(await eventually(step: .milliseconds(1)) { rests() })
    list.layoutIfNeeded()
    #expect(abs(imageCell.bounds.height - 320) < 0.5, "the row is as tall as its content")
    #expect(!imageCell.clipsToBounds)
  }

  /// #433: every image landing in one turn shares one pass, which measures
  /// only their rows; a row prepared ahead of the scroll, with no place in
  /// the list yet, still forgets its height; and nothing outlives the session.
  @Test func imagesLandingTogetherShareOnePass() async throws {
    let (controller, configuration, list, window, _) = try makeFollowingList(id: "one-pass")
    defer { window.isHidden = true }
    let cells = list.visibleCells.compactMap { $0 as? TranscriptHostingCell }
    let revised = try #require(cells.first)
    #expect(cells.count > 2)
    #expect(cells.allSatisfy { !$0.needsMeasurement })
    let others = cells.dropFirst().map(\.swiftUIMeasurementsForTesting)
    let before = revised.swiftUIMeasurementsForTesting
    for _ in 0..<20 { controller.imageContentRevised(in: revised.contentView, delta: 0) }
    #expect(controller.visit.pendingResizeItems.count == 1)
    #expect(controller.visit.isRowResizeScheduled)
    #expect(await eventually { !controller.visit.isRowResizeScheduled })
    #expect(controller.visit.pendingResizeItems.isEmpty)
    #expect(!revised.needsMeasurement)
    #expect((1...3).contains(revised.swiftUIMeasurementsForTesting - before), "one pass, not twenty")
    #expect(cells.dropFirst().map(\.swiftUIMeasurementsForTesting) == others)

    let prepared = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 120))
    prepared.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: 120) }.margins(.all, 0)
    prepared.fittedHeight = { measured, _ in measured }
    fit(prepared)
    #expect(!prepared.needsMeasurement)
    controller.imageContentRevised(in: prepared.contentView, delta: 240)
    #expect(prepared.needsMeasurement)
    #expect(controller.visit.pendingResizeItems.isEmpty)

    controller.imageContentRevised(in: revised.contentView, delta: 0)
    var other = configuration
    other.sessionID = "one-pass-other"
    controller.update(configuration: other, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    #expect(controller.visit.pendingResizeItems.isEmpty)
    #expect(!controller.visit.isRowResizeScheduled)
    #expect(controller.visit.aboveReadingDeltas.isEmpty)
  }

  /// #433: reading inside a reply taller than the screen, an image landing
  /// above the line being read moves the view with it at once, and one below
  /// the line leaves the view where it is.
  @Test func imagesInTheReplyBeingReadKeepTheLineBeingRead() async throws {
    let (controller, _, list, window, _) = try makeFollowingList(id: "sub-row-anchor")
    defer { window.isHidden = true }
    let item = try #require(controller.dataSource.itemIdentifier(for: IndexPath(item: 10, section: 0)))
    // Browse into it by hand.
    controller.scrollViewWillBeginDragging(list)
    list.scrollToItem(at: IndexPath(item: 10, section: 0), at: .top, animated: false)
    list.layoutIfNeeded()
    let content = SelfSizingContent(upper: 120, text: 2_400, lower: 120)
    let cell = try await host(content, in: item, of: controller)
    // Start a drag lower inside the newly grown reply and pull up past
    // `leaveDistance` so `TranscriptScrollBehavior` enters `.browsing`.
    let itemMinY = try #require(controller.layoutFrame(for: item)).minY
    list.contentOffset.y = itemMinY + 1_100
    list.layoutIfNeeded()
    controller.scrollViewWillBeginDragging(list)
    list.contentOffset.y = itemMinY + 700
    list.layoutIfNeeded()
    let dragging = DraggingListScrollView(frame: list.bounds)
    dragging.contentOffset = list.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    #expect(await eventually { !controller.isUserScrolling })
    list.layoutIfNeeded()
    #expect(controller.visit.behavior.mode == .browsing)
    #expect(controller.readingStableID().map(TranscriptListViewController.ItemID.message) == item, "the reply is its own anchor")

    /// Where the text between the two images is on screen.
    func textY() throws -> CGFloat {
      try #require(controller.layoutFrame(for: item)).minY + content.upper - list.contentOffset.y
    }
    let line = try textY()
    content.upperImage.revised(delta: 240)
    #expect(controller.visit.aboveReadingDeltas[item] == 240)
    content.upper = 360
    #expect(await eventually { cell.bounds.height == content.height })
    #expect(abs(try textY() - line) <= 1, "the line being read stays put")
    #expect(controller.visit.growths[item] == nil, "nothing below the line is left to ease")
    #expect(controller.visit.aboveReadingDeltas.isEmpty)
    let anchor = try #require(controller.visit.prependLayoutAnchor)
    #expect(abs(anchor.screenY - (anchor.minY - list.contentOffset.y)) <= 1, "held from there")
    controller.view.setNeedsLayout()
    controller.view.layoutIfNeeded()
    #expect(abs(try textY() - line) <= 1, "later layouts don't undo it")

    content.lowerImage.revised(delta: 180)
    #expect(controller.visit.aboveReadingDeltas[item] == 0)
    content.lower = 300
    #expect(await eventually { cell.measuredHeight == content.height })
    #expect(abs(try textY() - line) <= 1, "nor does what grows below it")

    // One above closes (its file is missing) as one below opens further.
    controller.finishGrowths()
    content.upperImage.revised(delta: -240)
    content.lowerImage.revised(delta: 300)
    content.upper = 120
    content.lower = 600
    #expect(await eventually { cell.measuredHeight == content.height })
    #expect(abs(try textY() - line) <= 1, "each side of the line is told apart")
  }

  /// #433: of a change both above and below the line being read, the part
  /// above lands with the view and only the rest eases, never more than the
  /// row changed by; a snapshot landing at that moment leaves it to the pass after.
  @Test func onlyWhatChangedBelowTheLineBeingReadEases() async throws {
    let (controller, _, list, window, _) = try makeFollowingList(id: "sub-row-split")
    defer { window.isHidden = true }
    controller.handleBehavior(.userLeftBottom)
    let item = try #require(controller.readingStableID().map(TranscriptListViewController.ItemID.message))
    let frame = try #require(controller.layoutFrame(for: item))
    func revise(expecting delta: CGFloat) {
      controller.visit.growths[item] = nil
      controller.visit.settledHeights[item] = frame.height
      controller.visit.revisedRows[item] = CACurrentMediaTime()
      controller.visit.aboveReadingDeltas[item] = delta
      controller.visit.readingRowDeltas[item] = nil
      controller.visit.aboveScreenResize = 0
      controller.visit.readingRowResize = nil
    }

    revise(expecting: 240)
    #expect(controller.fittedHeight(for: item, measured: frame.height, frame: frame) == frame.height, "still the old content")
    #expect(controller.visit.aboveReadingDeltas[item] == 240)
    #expect(controller.fittedHeight(for: item, measured: frame.height + 340, frame: frame) == frame.height + 240)
    #expect(controller.visit.aboveScreenResize == 240)
    #expect(controller.visit.readingRowResize == 240)
    let growth = try #require(controller.visit.growths[item])
    #expect(growth.height == frame.height + 240)
    #expect(growth.target == frame.height + 340)

    revise(expecting: 240)
    #expect(controller.fittedHeight(for: item, measured: frame.height + 100, frame: frame) == frame.height + 100)
    #expect(controller.visit.aboveScreenResize == 100, "no more than the row changed by")

    revise(expecting: 240)
    controller.isApplyingSnapshot = true
    #expect(controller.fittedHeight(for: item, measured: frame.height + 240, frame: frame) == frame.height)
    controller.isApplyingSnapshot = false
    #expect(controller.visit.aboveScreenResize == 0)
    #expect(controller.visit.aboveReadingDeltas[item] == 240)
    #expect(controller.visit.pendingResizeItems.contains(item))
    controller.clearImagePreviewState()
    list.layoutIfNeeded()
  }

  /// A burst of images (or a fast reply) that leaves a growing row more than a
  /// screen behind lands it, rather than laying it out again on every frame.
  @Test func aGrowingRowMoreThanAScreenBehindLands() throws {
    let (controller, configuration, list, window, _) = try makeFollowingList(id: "behind")
    defer { window.isHidden = true }
    let messages = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var next = configuration
    next.isRunning = true
    next.entries = TranscriptEntry.build(
      from: messages + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: "One\n\nTwo\n\nThree"))]
    )
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    let item = TranscriptListViewController.ItemID.message(controller.visit.entryStableIDs["reply"] ?? "reply")
    let growth = try #require(controller.visit.growths[item])
    let frame = try #require(controller.layoutFrame(for: item))
    let screen = list.bounds.height
    #expect(controller.fittedHeight(for: item, measured: growth.height + screen - 1, frame: frame) == growth.height)
    #expect(controller.visit.growths[item] != nil, "within a screen, it keeps growing")
    let far = growth.height + screen + 1
    #expect(controller.fittedHeight(for: item, measured: far, frame: frame) == far)
    #expect(controller.visit.growths[item] == nil)
    #expect(controller.visit.settledHeights[item] == far)
  }

  /// What landed at once above the line being read is no longer held below
  /// its image, whether the image said it grew before or after.
  @Test func growthThatLandedAtOnceHoldsNothing() {
    let growth = AgentImageRowGrowth()
    growth.add(block: 1, delta: 240)
    growth.add(block: 4, delta: 100)
    #expect(growth.lift(before: 9) == 340)
    growth.land(240)
    #expect(growth.lift(before: 4) == 0)
    #expect(growth.lift(before: 9) == 100, "what's below the line still eases")

    let late = AgentImageRowGrowth()
    late.land(240)
    late.add(block: 1, delta: 240)
    #expect(late.lift(before: 9) == 0)
    late.add(block: 4, delta: 100)
    #expect(late.lift(before: 9) == 100)
  }

  /// Inline media hears where it is from the list's own pass: once per
  /// change, on a later turn, and that it's gone once its view is.
  @Test func mediaHearsWhenItComesNearAndIntoView() async throws {
    final class Viewport: AgentImageViewport {
      let imageViewportView = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
      var imageViewportVisibleRect: CGRect { CGRect(x: 0, y: 0, width: 400, height: 600) }
      var imageViewportIsSettling = false
      func imageContentRevised(in view: UIView, delta: CGFloat) {}
    }
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.isHidden = false
    defer { window.isHidden = true }
    let visibility = AgentImageVisibility(previews: AgentImagePreviews(sizes: .inMemory))
    let viewport = Viewport()
    window.addSubview(viewport.imageViewportView)
    visibility.register(viewport)
    let marker = MediaVisibilityMarkerView(visibility: visibility)
    marker.frame = CGRect(x: 0, y: 2_000, width: 400, height: 200)
    var heard: [[Bool]] = []
    marker.onChange = { heard.append([$0, $1]) }
    viewport.imageViewportView.addSubview(marker)
    func move(to y: CGFloat) async {
      marker.frame.origin.y = y
      visibility.update()
      let before = heard.count
      await eventually { heard.count > before }
    }
    visibility.update()
    #expect(heard.isEmpty, "far below: nothing to say")
    marker.frame.origin.y = 700
    visibility.update()
    #expect(heard.isEmpty, "never inside the pass itself")
    #expect(await eventually { heard == [[false, true]] })
    await move(to: 100)
    #expect(heard == [[false, true], [true, true]])
    visibility.update()
    marker.dismantle()
    #expect(heard.count == 2)
    #expect(await eventually { heard.last == [false, false] })
    #expect(heard.count == 3)
  }

  /// Motion suite (`height-snap msg_lab_reply_7-text-0 code +190 pt`): a
  /// browsing reader's on-screen row whose Markdown is revised grows to its
  /// new height instead of snapping, the reading row holding still; rows
  /// revised above it and below the screen just take their height.
  @Test func aBrowsingReadersRevisedRowGrowsWhileTheReadingRowHolds() async throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "browsing-revise", count: 1, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let paragraph = (1...4).map { "Line \($0) of a reply long enough to wrap across the row more than once." }
      .joined(separator: "\n")
    func reply(_ index: Int, code: Bool = false) -> OpenCodeTranscriptItem {
      let extra = code ? "\n\n```swift\n" + (1...10).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n```" : ""
      return .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(paragraph)\(extra)"))
    }
    var items = (0..<30).flatMap { [OpenCodeTranscriptItem.userText(id: "u\($0)", text: "Prompt \($0)"), reply($0)] }
    func isReply(_ index: Int) -> Bool { items[index].id.hasPrefix("m") }
    func revised(_ index: Int) -> OpenCodeTranscriptItem { reply(Int(items[index].id.dropFirst())!, code: true) }
    var config = baseConfig
    config.entries = TranscriptEntry.build(from: items)
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    _ = controller.view.snapshotView(afterScreenUpdates: true)

    // Browse to the middle by hand.
    controller.scrollViewWillBeginDragging(list)
    list.scrollToItem(at: IndexPath(item: 12, section: 0), at: .top, animated: false)
    list.layoutIfNeeded()
    let dragging = DraggingListScrollView(frame: list.bounds)
    dragging.contentOffset = list.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    list.layoutIfNeeded()
    #expect(controller.visit.behavior.mode == .browsing)
    controller.visit.arrivalsGlideAfter = 0
    controller.visit.catchUpLandsUntil = 0

    let anchorID = try #require(controller.readingStableID())
    func screenY(_ id: String) throws -> CGFloat {
      try #require(controller.layoutFrame(for: .message(id))).minY - list.contentOffset.y
    }
    let anchorY = try screenY(anchorID)
    let anchorIndex = try #require(items.firstIndex { $0.id == anchorID })
    let visibleBottom = list.contentOffset.y + list.bounds.height - list.adjustedContentInset.bottom
    let below = try #require(items.indices.first { index in
      guard index > anchorIndex, isReply(index), let frame = controller.layoutFrame(for: .message(items[index].id)) else { return false }
      return frame.minY < visibleBottom - 40
    })
    let above = try #require((0..<anchorIndex).last(where: isReply))
    let offScreen = try #require(items.indices.last)
    let belowItem = TranscriptListViewController.ItemID.message(items[below].id)
    let heightBefore = try #require(controller.layoutFrame(for: belowItem)).height

    for index in [above, below, offScreen] { items[index] = revised(index) }
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    #expect(abs(try screenY(anchorID) - anchorY) <= 1, "the reading row holds")
    #expect(controller.visit.growths[belowItem] != nil, "the on-screen row grows")
    #expect(controller.visit.growths[.message(items[above].id)] == nil, "a row above lands")
    #expect(controller.visit.growths[.message(items[offScreen].id)] == nil, "a row below the screen lands")
    var height = try #require(controller.layoutFrame(for: belowItem)).height
    #expect(height - heightBefore < 10, "no snap on the revision's frame")

    let frames = MotionFrameSampler(controller, list, clock: clock)
    var largestStep: CGFloat = 0
    for _ in 0..<90 where controller.visit.growths[belowItem] != nil {
      frames.stepFrame()
      let next = try #require(controller.layoutFrame(for: belowItem)).height
      largestStep = max(largestStep, abs(next - height))
      height = next
      #expect(abs(try screenY(anchorID) - anchorY) <= 1, "the reading row holds while the row grows")
    }
    #expect(controller.visit.growths[belowItem] == nil, "the growth finishes")
    #expect(height - heightBefore > 100, "the row reaches its new height")
    #expect(largestStep < 20, "grows over frames: \(largestStep) pt in one")
  }

  @Test func hairlineSnapsWithoutMovingItsMeasurement() {
    for scale: CGFloat in [2, 3] {
      for y in stride(from: CGFloat(-100), through: 100, by: 0.13) {
        let offset = HairlineRule.pixelOffset(y: y, scale: scale)
        #expect(abs(offset) <= 0.5 / scale + 0.000001)
        #expect(abs((y + offset) * scale - ((y + offset) * scale).rounded()) < 0.000001)
      }
    }
  }

  @Test func sessionSwitchInsideActiveUIViewAnimateLeavesZeroCellOrImageAnimations() throws {
    let imageCache = DecodedImageCache()
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let png = try #require(
      UIGraphicsImageRenderer(size: CGSize(width: 64, height: 40), format: format).image { ctx in
        UIColor.systemIndigo.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
      }.pngData()
    )
    let attachments = (0..<4).map { index in
      OpenCodeImageAttachment(id: "mosaic-img-\(index)", data: png, name: "shot-\(index).png", mime: "image/png")
    }
    let longEdge = ToolImageMosaic.thumbnailLongEdge(forImageCount: attachments.count)

    try withDependencies {
      $0.transcriptImageCache = imageCache
    } operation: {
      // Pre-warm tile thumbnails so MediaZoomImageViews mount synchronously on Frame 1.
      for attachment in attachments {
        #expect(MediaReferenceResolver.thumbnail(for: attachment, maxLongEdge: longEdge) != nil)
      }

      let (controller, _, list, window) = try makeTranscriptListHarness(id: "session-a", count: 30, reduceMotion: false)
      defer { window.isHidden = true }

      let call = OpenCodeToolCall(
        callID: "call-mosaic",
        name: "screenshot",
        status: .completed,
        input: .object(["path": .string("shots")]),
        output: [],
        error: nil,
        metadata: [:],
        images: attachments
      )
      var items = (0..<18).map { OpenCodeTranscriptItem.userText(id: "b-\($0)", text: "Message \($0)") }
      items.append(.tool(id: "tool-mosaic", call: call))
      let nextConfig = TranscriptListViewController.Configuration(
        sessionID: "session-b",
        historyGeneration: 0,
        entries: TranscriptEntry.build(from: items),
        hasEarlierItems: false,
        isLoadingEarlier: false,
        earlierHistoryError: nil,
        isLoading: false,
        isRunning: false,
        hasPendingRequests: false,
        isDraft: false,
        queuedInputs: [],
        sentItemID: nil,
        sendGeneration: 0
      )

      UIView.animate(withDuration: 0.4) {
        controller.update(
          configuration: nextConfig,
          composerHeight: 80,
          top: .init(),
          reduceMotion: false,
          jumpRequest: 0
        )
      }

      #expect(!list.visibleCells.isEmpty)
      let listAnimationKeys = list.layer.animationKeys() ?? []
      #expect(listAnimationKeys.isEmpty)
      let mountedImages = list.visibleCells.flatMap { descendantImageViews(in: $0) }
      #expect(mountedImages.count >= 4)
      for cell in list.visibleCells {
        #expect(collectAnimationKeys(in: cell.layer).isEmpty)
      }
    }
  }

  @Test func sessionSwitchIgnoresSendGenerationChangeAndSkipsFallbackImageFlight() async throws {
    let (controller, _, list, window) = try makeTranscriptListHarness(id: "session-a", count: 8, reduceMotion: false)
    defer { window.isHidden = true }
    controller.scrollEdgeBridge.composerFrame = CGRect(x: 12, y: 700, width: 350, height: 52)
    let initialWindowSubviews = window.subviews.count

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let png = try #require(
      UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48), format: format).image { ctx in
        UIColor.systemGreen.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
      }.pngData()
    )
    let sentAttachment = OpenCodeImageAttachment(id: "u-img-0", data: png, name: "photo.png", mime: "image/png")
    let items: [OpenCodeTranscriptItem] = [
      .userImages(id: "msg-sent-images", images: [sentAttachment]),
      .userText(id: "msg-sent", text: "Look at this", source: nil),
    ]
    let nextConfig = TranscriptListViewController.Configuration(
      sessionID: "session-b",
      historyGeneration: 0,
      entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false,
      isLoadingEarlier: false,
      earlierHistoryError: nil,
      isLoading: false,
      isRunning: false,
      hasPendingRequests: false,
      isDraft: false,
      queuedInputs: [],
      sentItemID: "msg-sent",
      sendGeneration: 3
    )

    controller.update(
      configuration: nextConfig,
      composerHeight: 80,
      top: .init(),
      reduceMotion: false,
      jumpRequest: 0
    )

    // Incoming session's sent row must never be hidden waiting for a flight.
    #expect(list.visibleCells.allSatisfy { $0.contentView.alpha == 1 })

    // Drain the next turn of the main queue where `scheduleSendLanding` would run.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }

    #expect(!controller.scrollEdgeBridge.sendTransition.isPrepared)
    #expect(!controller.scrollEdgeBridge.sendTransition.images.isSending)
    #expect(window.subviews.count == initialWindowSubviews)
  }
}

struct JustifiedImageRowsTests {
  private let width: CGFloat = 402

  @Test func aLoneImageFillsTheWidthAtItsOwnShape() {
    let rows = JustifiedImageRows(aspects: [16.0 / 9], width: width)
    #expect(rows.frames.count == 1)
    #expect(abs(rows.frames[0].width - width) < 0.01)
    #expect(abs(rows.frames[0].height - width * 9 / 16) < 0.01)
  }

  @Test func aLoneTallScreenshotStopsAtTheCapWithoutCropping() {
    let aspect: CGFloat = 1179.0 / 2556
    let rows = JustifiedImageRows(aspects: [aspect], width: width)
    let frame = rows.frames[0]
    #expect(frame.height == JustifiedImageRows.singleMaxHeight)
    #expect(abs(frame.width / frame.height - aspect) < 0.001, "same shape, just smaller")
    #expect(frame.minX == 0)
  }

  @Test func everyImageKeepsItsShapeAndFullRowsFillTheWidth() {
    let aspects: [CGFloat] = [1, 1179.0 / 2556, 4.0 / 3, 4, 1, 0.75, 16.0 / 9]
    let rows = JustifiedImageRows(aspects: aspects, width: width)
    #expect(rows.frames.count == aspects.count, "nothing hidden")
    for (frame, aspect) in zip(rows.frames, aspects) {
      #expect(abs(frame.width / frame.height - aspect) < 0.001)
      #expect(frame.maxX <= width + 0.01)
    }
    // Rows: frames sharing a y. Each fills the width, unless capped.
    let byRow = Dictionary(grouping: rows.frames, by: { ($0.minY * 100).rounded() })
    for row in byRow.values {
      let right = row.map(\.maxX).max() ?? 0
      let height = row[0].height
      #expect(row.allSatisfy { abs($0.height - height) < 0.01 }, "a row shares one height")
      #expect(abs(right - width) < 0.01 || height >= width * 0.9 - 0.01)
    }
    #expect(abs(rows.height - ((rows.frames.map(\.maxY).max() ?? 0))) < 0.01)
  }

  @Test func aPanoramaTakesARowToItself() {
    // The four images one step read in the image test session.
    let rows = JustifiedImageRows(aspects: [4.0 / 3, 4, 1, 0.75], width: width)
    let panorama = rows.frames[1]
    #expect(abs(panorama.width - width) < 0.01)
    #expect(rows.frames[2].minY == rows.frames[3].minY, "icon and portrait share a row")
  }

  @Test func aMediaTileWithoutDimensionsTakesItsShapeOnceLoaded() {
    let hash = String(repeating: "a1", count: 32)
    let images = [
      OpenCodeImageAttachment(id: "inline"),
      OpenCodeImageAttachment(id: "sized", mediaHash: hash, pixelWidth: 400, pixelHeight: 300),
      OpenCodeImageAttachment(id: "unsized", mediaHash: hash),
    ]
    let decoded: [CGSize?] = [CGSize(width: 1179, height: 2556), nil, nil]
    let phone: CGFloat = 1179.0 / 2556
    let sized: CGFloat = 4.0 / 3
    let wide: CGFloat = 16.0 / 9
    let before = ToolImageMosaic.aspects(images, decoded: decoded, loaded: [:])
    #expect(before == [phone, sized, 1])
    let after = ToolImageMosaic.aspects(images, decoded: decoded, loaded: ["unsized": wide, "inline": 3])
    #expect(after == [phone, sized, wide])
  }

  @Test func aTilesNewShapeRevisesItsRowOnlyWhenTheLayoutChanges() {
    let size = CGSize(width: 1600, height: 900)
    let wide: CGFloat = 16.0 / 9
    // Loaded cold, laid out square: remember it and revise the row.
    let cold = ToolImageMosaic.change(for: size, known: nil, laidOutAt: 1)
    #expect(cold.record == wide)
    #expect(cold.revisesRow)
    // Shown warm at its shape: remember it for after a purge, nothing moves.
    let warm = ToolImageMosaic.change(for: size, known: nil, laidOutAt: wide)
    #expect(warm.record == wide)
    #expect(!warm.revisesRow)
    // Reloaded after a purge, laid out at the remembered shape: nothing at all.
    let reloaded = ToolImageMosaic.change(for: size, known: wide, laidOutAt: wide)
    #expect(reloaded.record == nil)
    #expect(!reloaded.revisesRow)
    // Reported again before the mosaic re-laid out: already known, nothing moves.
    let again = ToolImageMosaic.change(for: size, known: wide, laidOutAt: 1)
    #expect(again.record == nil)
    #expect(!again.revisesRow)
    #expect(ToolImageMosaic.change(for: .zero, known: nil, laidOutAt: 1).record == nil)
  }

  @Test func toolImageMosaicCapsOversizedGridsAndPreservesSmallOnes() {
    let cap = ToolImageMosaic.maxVisibleTiles
    #expect(cap == 12)
    #expect(ToolImageMosaic.visibleCount(for: 0) == 0)
    #expect(ToolImageMosaic.overflowCount(for: 0) == 0)
    #expect(ToolImageMosaic.visibleCount(for: 1) == 1)
    #expect(ToolImageMosaic.overflowCount(for: 1) == 0)
    #expect(ToolImageMosaic.visibleCount(for: 4) == 4)
    #expect(ToolImageMosaic.overflowCount(for: 4) == 0)
    #expect(ToolImageMosaic.visibleCount(for: cap) == cap)
    #expect(ToolImageMosaic.overflowCount(for: cap) == 0)
    #expect(ToolImageMosaic.visibleCount(for: cap + 1) == cap)
    #expect(ToolImageMosaic.overflowCount(for: cap + 1) == 1)
    #expect(ToolImageMosaic.visibleCount(for: 30) == cap)
    #expect(ToolImageMosaic.overflowCount(for: 30) == 30 - cap)
    #expect(ToolImageMosaic.visibleCount(for: 10, limit: 4) == 4)
    #expect(ToolImageMosaic.overflowCount(for: 10, limit: 4) == 6)

    // Lone image keeps full 1,600 px thumbnail sharpness; multi-image grids use 640 px tiles.
    #expect(ToolImageMosaic.thumbnailLongEdge(forImageCount: 1) == ImageDownsampling.thumbnailLongEdge)
    #expect(ToolImageMosaic.thumbnailLongEdge(forImageCount: 2) == ImageDownsampling.mosaicThumbnailLongEdge)
    #expect(ToolImageMosaic.thumbnailLongEdge(forImageCount: 30) == ImageDownsampling.mosaicThumbnailLongEdge)

    // Accessibility labels stay unchanged below the cap and announce overflow counts above it.
    #expect(ToolImageMosaicTile.accessibilityLabel(index: 0, total: 4, overflowCount: 0) == "Open tool image 1 of 4")
    #expect(ToolImageMosaicTile.accessibilityLabel(index: 11, total: 13, overflowCount: 1) == "Show 1 more image")
    #expect(ToolImageMosaicTile.accessibilityLabel(index: 11, total: 30, overflowCount: 18) == "Show 18 more images")
  }

  @Test func markdownImageAndMermaidDiagramReviseRowsOnAsyncHeightChanges() {
    // Cached Markdown images laid out on Frame 0 do not revise the row when `.task` runs.
    #expect(!MarkdownImage.revisesRow(hadImage: true, wasFailed: false, nextImage: true, nextFailed: false))
    // Cold placeholder (120 pt) -> loaded image or failed card (44 pt) revises the row.
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: false, nextImage: true, nextFailed: false))
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: false, nextImage: false, nextFailed: true))
    // Retrying from failed card -> loading placeholder revises the row.
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: true, nextImage: false, nextFailed: false))

    // Mermaid cards with synchronous JSC sizing do not revise when WKWebView confirms the same size.
    let preloaded = CGSize(width: 320, height: 180)
    #expect(!MermaidDiagramCard.revisesRow(laidOutSize: preloaded, renderedSize: preloaded))
    // Uncached placeholder or changed diagram dimensions revise the row.
    #expect(MermaidDiagramCard.revisesRow(laidOutSize: nil, renderedSize: preloaded))
    #expect(MermaidDiagramCard.revisesRow(laidOutSize: preloaded, renderedSize: CGSize(width: 320, height: 240)))
  }

  @MainActor
  @Test func imageLayoutsPlaceZeroAndTinyWidthsWithoutUnclippedOverflow() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let tinyCG = try #require(
      UIGraphicsImageRenderer(size: CGSize(width: 16, height: 10), format: format).image { ctx in
        UIColor.systemBlue.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 10))
      }.cgImage
    )
    // Logical point size 2000x1250 without allocating a 10 MB bitmap.
    let huge = UIImage(cgImage: tinyCG, scale: 16.0 / 2000.0, orientation: .up)
    #expect(abs(huge.size.width - 2000) < 0.01)
    #expect(abs(huge.size.height - 1250) < 0.01)

    let aspects: [CGFloat] = [1.6, 1.6, 1.6, 1.6]
    #expect(JustifiedImageRows(aspects: aspects, width: 0).frames.isEmpty)
    let narrowJustified = JustifiedImageRows(aspects: aspects, width: 8)
    #expect(narrowJustified.frames.count == 4)
    #expect(narrowJustified.frames.allSatisfy { $0.width >= 0 && $0.height >= 0 })

    #expect(AgentImageBento(aspects: aspects, width: 0).tiles.isEmpty)
    let narrowBento = AgentImageBento(aspects: aspects, width: 8)
    #expect(narrowBento.tiles.count == 4)
    #expect(narrowBento.frames.allSatisfy { $0.width >= 0 && $0.height >= 0 })

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    func verifyHosted<V: View>(_ view: V, width: CGFloat, expectZero: Bool) {
      let host = UIHostingController(rootView: view)
      host.view.frame = CGRect(x: 0, y: 0, width: width, height: 200)
      window.addSubview(host.view)
      defer { host.view.removeFromSuperview() }
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      let imageViews = descendantImageViews(in: host.view)
      #expect(imageViews.count == 4)
      for imageView in imageViews {
        let size = imageView.bounds.size
        #expect(size.width >= 0 && size.height >= 0)
        #expect(size.width < 100 && size.height < 100)
        if expectZero {
          #expect(size == .zero)
        }
      }
    }

    let justifiedView = JustifiedImagesLayout(aspects: aspects) {
      ForEach(0..<4, id: \.self) { index in
        MediaThumbnail(image: huge, ids: ["j-\(index)"], fits: true)
      }
    }
    verifyHosted(justifiedView, width: 0, expectZero: true)
    verifyHosted(justifiedView, width: 8, expectZero: false)

    let bentoView = AgentImageBentoLayout(aspects: aspects) {
      ForEach(0..<4, id: \.self) { index in
        MediaThumbnail(image: huge, ids: ["b-\(index)"], fits: true)
      }
    }
    verifyHosted(bentoView, width: 0, expectZero: true)
    verifyHosted(bentoView, width: 8, expectZero: false)

    // Extra subviews beyond aspect count are placed at .zero instead of .unspecified (2000x1250).
    let extraJustified = UIHostingController(
      rootView: JustifiedImagesLayout(aspects: [1.6]) {
        MediaThumbnail(image: huge, ids: ["ej-0"], fits: true)
        MediaThumbnail(image: huge, ids: ["ej-1"], fits: true)
      }
    )
    extraJustified.view.frame = CGRect(x: 0, y: 0, width: 320, height: 300)
    window.addSubview(extraJustified.view)
    defer { extraJustified.view.removeFromSuperview() }
    extraJustified.view.layoutIfNeeded()
    let extraViews = descendantImageViews(in: extraJustified.view)
    #expect(extraViews.count == 2)
    #expect(extraViews.contains { $0.bounds.size == .zero })
    #expect(extraViews.allSatisfy { $0.bounds.width <= 320.5 && $0.bounds.height <= 300.5 })
  }
}

@MainActor
private func descendantImageViews(in root: UIView) -> [UIImageView] {
  var result: [UIImageView] = []
  var stack = [root]
  while let view = stack.popLast() {
    if let imageView = view as? UIImageView { result.append(imageView) }
    stack.append(contentsOf: view.subviews)
  }
  return result
}

@MainActor
private func collectAnimationKeys(in root: CALayer) -> [String] {
  var keys: [String] = []
  var stack = [root]
  while let layer = stack.popLast() {
    if let current = layer.animationKeys() { keys.append(contentsOf: current) }
    if let sublayers = layer.sublayers { stack.append(contentsOf: sublayers) }
  }
  return keys
}

private final class DraggingListScrollView: UIScrollView {
  override var isDragging: Bool { true }
}
