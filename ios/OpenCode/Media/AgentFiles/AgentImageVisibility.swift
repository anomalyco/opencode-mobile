import SwiftUI
import UIKit

/// A scrolling view image previews live in (the transcript list): what part
/// of it the reader sees, and the rows to ease when an image's shape changes.
@MainActor
protocol AgentImageViewport: AnyObject {
  var imageViewportView: UIView { get }
  /// The part of `imageViewportView` the reader sees, in its coordinates.
  var imageViewportVisibleRect: CGRect { get }
  /// The same, already while it opens, once its rows are laid out.
  var imageViewportOpeningRect: CGRect { get }
  /// Still opening: nothing counts as on screen yet; ask again shortly.
  var imageViewportIsSettling: Bool { get }
  /// `view`, inside one of the rows, is about to change the row's height by
  /// `delta` where it stands (0 when it can't tell how much).
  func imageContentRevised(in view: UIView, delta: CGFloat)
  func imageContentRevised(in view: UIView)
}

extension AgentImageViewport {
  // A viewport implements one of these two, whichever it needs.
  func imageContentRevised(in view: UIView) { imageContentRevised(in: view, delta: 0) }
  func imageContentRevised(in view: UIView, delta: CGFloat) { imageContentRevised(in: view) }
  var imageViewportOpeningRect: CGRect { imageViewportVisibleRect }

  /// Covered session roots stay mounted: hidden ancestors don't hold previews.
  var imageViewportIsVisible: Bool {
    let view = imageViewportView
    return view.window != nil && !sequence(first: view, next: \.superview).contains {
      $0.isHidden || $0.alpha <= 0.01
    }
  }
}

/// Which image previews are on screen. Reply blocks are laid out eagerly in
/// one cell, so a view being mounted says nothing: each preview carries a
/// marker (`AgentImageMarkerView`), and after every scroll and layout (on
/// the next turn of the run loop, never inside one: previews change state the
/// list's cells observe) its viewport says which markers lie inside the part
/// the reader sees (with some
/// margin, so a read starts just before it scrolls in). Only those hold a
/// read and show pixels.
@MainActor
final class AgentImageVisibility {
  static let shared = AgentImageVisibility()
  /// Screens beyond the visible part that still count as on screen.
  nonisolated static let margin: CGFloat = 0.5

  private let viewports = NSHashTable<AnyObject>.weakObjects()
  private let markers = NSHashTable<AgentImageMarkerView>.weakObjects()
  /// The markers showing each image: a result asks only its own.
  private var markersByKey: [AgentImagePreviews.Key: NSHashTable<AgentImageMarkerView>] = [:]
  /// Inline media that only needs to know where it is (`MediaVisibilityMarker`).
  private let mediaMarkers = NSHashTable<MediaVisibilityMarkerView>.weakObjects()
  private var reportScheduled = false
  /// Bumped when a viewport comes or goes: markers look for theirs again.
  private var viewportGeneration = 0
  private var scheduled = false
  private var settleScheduled = false
  private let previews: AgentImagePreviews

  init(previews: AgentImagePreviews = .shared) {
    self.previews = previews
    previews.onLayoutChange = { [weak self] key in self?.revised(key) }
  }

  func register(_ viewport: AgentImageViewport) {
    viewports.add(viewport)
    viewportGeneration += 1
    setNeedsUpdate()
  }

  /// The viewport left: its markers go off screen and its opening hold ends.
  func unregister(_ viewport: AgentImageViewport) {
    viewports.remove(viewport)
    viewportGeneration += 1
    previews.holdEntrances(viewport, false)
    update()
  }

#if DEBUG
  var viewportCount: Int { viewports.allObjects.count }
#endif
  /// Every preview's marker (the motion trace draws their frames).
  var markerViews: [AgentImageMarkerView] { markers.allObjects }
  /// Settle rechecks scheduled, for tests.
  private(set) var settleChecks = 0

  func add(_ marker: AgentImageMarkerView) {
    markers.add(marker)
    setNeedsUpdate()
  }

  fileprivate func add(_ marker: MediaVisibilityMarkerView) {
    mediaMarkers.add(marker)
    setNeedsUpdate()
  }

  /// `marker` shows another image, or none.
  fileprivate func move(_ marker: AgentImageMarkerView, from old: AgentImagePreviews.Key?, to new: AgentImagePreviews.Key?) {
    guard old != new else { return }
    if let old, let showing = markersByKey[old] {
      showing.remove(marker)
      if showing.allObjects.isEmpty { markersByKey[old] = nil }
    }
    guard let new else { return }
    if let showing = markersByKey[new] {
      showing.add(marker)
      return
    }
    // Markers let go without being dismantled leave their key behind.
    if markersByKey.count > 64, markersByKey.count > 2 * markers.allObjects.count {
      markersByKey = markersByKey.filter { !$0.value.allObjects.isEmpty }
    }
    let showing = NSHashTable<AgentImageMarkerView>.weakObjects()
    showing.add(marker)
    markersByKey[new] = showing
  }

  /// Updates on the next turn of the run loop, once for many requests.
  func setNeedsUpdate() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.update()
    }
  }

  /// Marks every marker on or off screen now.
  func update() {
    // Where each viewport stands is worked out once, for all its markers.
    let passes = viewports.allObjects.compactMap { $0 as? AgentImageViewport }.map(ViewportPass.init)
    let currentMarkers = markers.allObjects, currentMedia = mediaMarkers.allObjects
    // Only an opening viewport with mounted images can hold an entrance.
    // Text-only, covered, and settled viewports release even without a marker
    // calling imageViewportVisibleRect; weak holders disappear on deallocation.
    var waiting = false
    for pass in passes {
      let isOpening = pass.isVisible && pass.viewport.imageViewportIsSettling
      let hold = isOpening && currentMarkers.contains { $0.window != nil && locate($0).viewport === pass.viewport }
      previews.holdEntrances(pass.viewport, hold)
      waiting = waiting || hold
        || isOpening && currentMedia.contains { $0.window != nil && locate($0).viewport === pass.viewport }
    }
    previews.refreshEntranceHolds()
    // Every placement first; then what's in view comes on screen before the
    // margin, so its reads take the free slots first.
    let placed = currentMarkers.map { ($0, placement($0, in: passes)) }
    let placedMedia = currentMedia.map { ($0, placement($0, in: passes)) }
    for (marker, place) in placed { marker.isInView = place.inView }
    for (marker, place) in placed where !place.onScreen { marker.isOnScreen = false }
    for (marker, place) in placed where place.inView { marker.isOnScreen = true }
    for (marker, place) in placed where place.onScreen && !place.inView { marker.isOnScreen = true }
    for (marker, place) in placedMedia {
      marker.visibility = MediaVisibility(isVisible: place.inView, isNearViewport: place.onScreen)
    }
    if placedMedia.contains(where: { $0.0.owesReport }) { scheduleReports() }
    // A viewport still opening, with previews in it, is asked again once it
    // may have settled; one without any (an empty draft) is left alone.
    if waiting, !settleScheduled {
      settleScheduled = true
      settleChecks += 1
      // motion-allow: sleep-visual-timer -- asks an opening list again whether it has settled; nothing on screen is timed by it
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        self?.settleScheduled = false
        self?.setNeedsUpdate()
      }
    }
  }

  /// Media hears where it is on a turn of its own, once for everything that
  /// moved: it answers by changing view state, never inside a layout or while
  /// SwiftUI takes a view apart.
  private func scheduleReports() {
    guard !reportScheduled else { return }
    reportScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.reportScheduled = false
      for marker in self.mediaMarkers.allObjects { marker.report() }
    }
  }

  /// A viewport during one update.
  private final class ViewportPass {
    let viewport: AgentImageViewport
    let view: UIView
    let isVisible: Bool
    /// Asked for only when it has a marker to place: asking an opening list
    /// that has settled is what ends its hold.
    private lazy var visibleRect = viewport.imageViewportVisibleRect
    private lazy var openingRect = viewport.imageViewportOpeningRect
    private var rowsNearby: [NearbyKey: Bool] = [:]
    // Explicit and nonisolated (swiftlang/swift#88036; see `ConnectionMonitor`).
    nonisolated deinit {}

    init(_ viewport: AgentImageViewport) {
      self.viewport = viewport
      view = viewport.imageViewportView
      isVisible = viewport.imageViewportIsVisible
    }

    private struct NearbyKey: Hashable {
      let row: ObjectIdentifier
      let countsWhileOpening: Bool
    }

    /// What the reader sees, as far as `marker` is concerned.
    func visibleRect(for marker: ViewportPlacedView) -> CGRect {
      marker.countsWhileOpening ? openingRect : visibleRect
    }

    /// Whether anything in `row` can be on screen: a row far from it (one
    /// prepared ahead of the scroll) answers once for all its markers of a kind.
    func isNearby(_ row: UICollectionViewCell, for marker: ViewportPlacedView) -> Bool {
      let key = NearbyKey(row: ObjectIdentifier(row), countsWhileOpening: marker.countsWhileOpening)
      if let known = rowsNearby[key] { return known }
      let isNearby = AgentImageVisibility.isOnScreen(
        row.convert(row.bounds, to: view).insetBy(dx: -1, dy: -1), visible: visibleRect(for: marker)
      )
      rowsNearby[key] = isNearby
      return isNearby
    }
  }

  /// The viewport and the row `marker` is in. Its ancestors are walked once
  /// for as long as it stays there.
  private func locate(_ marker: ViewportPlacedView) -> (viewport: AgentImageViewport?, row: UICollectionViewCell?) {
    if marker.placeGeneration == viewportGeneration {
      return (marker.placedViewport, marker.placedRow)
    }
    var viewport: AgentImageViewport?
    var row: UICollectionViewCell?
    let known = viewports.allObjects.compactMap { $0 as? AgentImageViewport }
    for view in sequence(first: marker as UIView, next: \.superview) {
      if let found = known.first(where: { $0.imageViewportView === view }) {
        viewport = found
        break
      }
      if row == nil { row = view as? UICollectionViewCell }
    }
    marker.placedViewport = viewport
    marker.placedRow = viewport == nil ? nil : row
    marker.placeGeneration = viewportGeneration
    return (viewport, marker.placedRow)
  }

  /// On screen (within the margin), and in view (inside what's visible).
  private func placement(_ marker: ViewportPlacedView, in passes: [ViewportPass]) -> (onScreen: Bool, inView: Bool) {
    guard marker.window != nil else { return (false, false) }
    let place = locate(marker)
    guard let viewport = place.viewport, let pass = passes.first(where: { $0.viewport === viewport }) else {
      let shows = marker.showsOutsideViewports
      return (shows, shows)
    }
    guard pass.isVisible, place.row.map({ pass.isNearby($0, for: marker) }) ?? true else { return (false, false) }
    // A held image's marker has no height: it's where its image will be.
    let frame = marker.convert(marker.bounds, to: pass.view).insetBy(dx: 0, dy: -0.5)
    let visible = pass.visibleRect(for: marker)
    return (Self.isOnScreen(frame, visible: visible), !visible.isEmpty && frame.intersects(visible))
  }

  /// Whether a marker at `frame` counts as on screen for `visible`.
  nonisolated static func isOnScreen(_ frame: CGRect, visible: CGRect) -> Bool {
    guard !visible.isEmpty else { return false }
    return frame.intersects(visible.insetBy(dx: 0, dy: -visible.height * margin))
  }

  /// An entry is about to change its layout: the rows showing it ease.
  private func revised(_ key: AgentImagePreviews.Key) {
    for marker in markersByKey[key]?.allObjects ?? [] {
      locate(marker).viewport?.imageContentRevised(in: marker)
    }
  }

  /// The row holding `view` is about to change height by `delta` where `view` stands.
  func revised(_ view: UIView, delta: CGFloat = 0) {
    let viewport = (view as? ViewportPlacedView).map { locate($0).viewport } ?? viewports.allObjects.lazy
      .compactMap { $0 as? AgentImageViewport }.first { view.isDescendant(of: $0.imageViewportView) }
    viewport?.imageContentRevised(in: view, delta: delta)
  }
}

/// A marker that remembers which viewport and row it's in, until it moves.
class ViewportPlacedView: UIView {
  fileprivate weak var placedViewport: AgentImageViewport?
  fileprivate weak var placedRow: UICollectionViewCell?
  /// The viewports it was looked up among; nil looks again.
  fileprivate var placeGeneration: Int?
  /// Outside every viewport (a page that isn't the transcript), whether it
  /// counts as on screen: nothing there would ever say when it is.
  fileprivate var showsOutsideViewports: Bool { false }
  /// Its media reads can start while the list still opens.
  var countsWhileOpening = false

  override func didMoveToWindow() {
    super.didMoveToWindow()
    placeGeneration = nil
  }

  override func didMoveToSuperview() {
    super.didMoveToSuperview()
    placeGeneration = nil
  }
}

/// Where inline media is: in what the reader sees, and within half a screen
/// of it (time to get ready before it scrolls in).
nonisolated struct MediaVisibility: Equatable, Sendable {
  var isVisible = false
  var isNearViewport = false
}

/// Tells inline media when it comes into and leaves what the reader sees, on
/// the transcript's own viewport pass: no display link or scroll observer of
/// its own. It's called on a later turn of the main queue, only on a change
/// (the first from neither), and with neither once the view is gone. On a
/// page with no transcript around it, media in a window counts as visible.
struct MediaVisibilityMarker: UIViewRepresentable {
  let onChange: (_ isVisible: Bool, _ isNearViewport: Bool) -> Void

  func makeUIView(context: Context) -> MediaVisibilityMarkerView { MediaVisibilityMarkerView() }

  func updateUIView(_ view: MediaVisibilityMarkerView, context: Context) { view.onChange = onChange }

  static func dismantleUIView(_ view: MediaVisibilityMarkerView, coordinator: ()) { view.dismantle() }
}

extension View {
  /// `MediaVisibilityMarker` behind this view, over its whole frame.
  func onMediaVisibilityChange(_ action: @escaping (_ isVisible: Bool, _ isNearViewport: Bool) -> Void) -> some View {
    background { MediaVisibilityMarker(onChange: action).allowsHitTesting(false).accessibilityHidden(true) }
  }
}

final class MediaVisibilityMarkerView: ViewportPlacedView {
  var onChange: ((_ isVisible: Bool, _ isNearViewport: Bool) -> Void)?
  fileprivate var visibility = MediaVisibility()
  private var reported = MediaVisibility()
  private var isDismantled = false
  private let owner: AgentImageVisibility

  init(visibility: AgentImageVisibility = .shared) {
    owner = visibility
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    owner.add(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  fileprivate override var showsOutsideViewports: Bool { !isDismantled }

  fileprivate var owesReport: Bool { visibility != reported }

  fileprivate func report() {
    guard owesReport else { return }
    reported = visibility
    onChange?(visibility.isVisible, visibility.isNearViewport)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    owner.setNeedsUpdate()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    owner.setNeedsUpdate()
  }

  /// SwiftUI took the view apart: what it held (a player) hears it's gone, on
  /// the next turn.
  func dismantle() {
    isDismantled = true
    DispatchQueue.main.async { [self] in
      visibility = MediaVisibility()
      report()
      onChange = nil
    }
  }
}

/// An invisible view in an image row, for a SwiftUI layout that changes the
/// row's height itself (`ToolImageMosaic`): `revised()` marks the row before
/// it does. Held in `@State`, never observed.
@MainActor
final class AgentImageRowAnchor {
  // Explicit and nonisolated (swiftlang/swift#88036; see `ConnectionMonitor`).
  nonisolated deinit {}
  fileprivate weak var view: UIView?

  /// `delta` is how much taller the view this sits behind is about to be, so
  /// a browsing reader reading below it in the same row stays on their line.
  func revised(delta: CGFloat = 0) {
    if let view { AgentImageVisibility.shared.revised(view, delta: delta) }
  }

  struct Placement: UIViewRepresentable {
    let anchor: AgentImageRowAnchor

    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      anchor.view = view
      return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
  }
}

/// What a row's images still have to grow, block by block, while the list
/// eases the row (`RowGrowth`). Each gallery reports its own height change
/// (`add`); the list scales them all to the growth still to come each frame
/// (`update`). A block below an image is drawn up by what the images above
/// it still have to grow, and an image's block is clipped by its own, so
/// everything below an image holds still on screen while the row's edge
/// eases, as the rows below do. Block IDs run in reading order within a row.
@MainActor
@Observable
final class AgentImageRowGrowth {
  /// Growth still to come per image block, as drawn: the shares following
  /// the row's growth, plus changes it hasn't measured yet.
  private(set) var pending: [Int: CGFloat] = [:]
  /// Shares following the row's current growth, as they were when it was
  /// last rebased, and how much it had still to grow then: each eases by the
  /// row's own progress, whatever its sign.
  @ObservationIgnored private var following: [Int: CGFloat] = [:]
  @ObservationIgnored private var followingNow: [Int: CGFloat] = [:]
  @ObservationIgnored private var baseRemaining: CGFloat?
  /// Changes reported that no growth of the row has taken up yet: held whole.
  @ObservationIgnored private var unmeasured: [Int: CGFloat] = [:]
  @ObservationIgnored private var unmeasuredSince: TimeInterval?
  @ObservationIgnored private var growthBegan: TimeInterval = -.infinity
  /// Growth the row took at once before the block that grew said so, and when.
  @ObservationIgnored private var landed: (amount: CGFloat, at: TimeInterval)?

  /// A report this soon after a growth began belongs to it.
  static let joinWindow: TimeInterval = 0.1
  /// A change no growth takes up in this long lets go.
  static let unmeasuredLifetime: TimeInterval = 1

#if DEBUG
  var isAwaitingGrowth: Bool { !unmeasured.isEmpty }
#endif

  /// A block's layout grew (or shrank) by `delta` just now.
  func add(block: Int, delta reported: CGFloat) {
    let now = Date.timeIntervalSinceReferenceDate
    var delta = reported
    if let landed, landed.amount.sign == delta.sign, now - landed.at <= Self.joinWindow {
      // Part of what already landed: nothing is left to hold for it.
      let done = abs(landed.amount) < abs(delta) ? landed.amount : delta
      delta -= done
      self.landed = (landed.amount - done, landed.at)
      guard abs(delta) >= 0.5 else { return }
    }
    if now - growthBegan <= Self.joinWindow {
      // The list measured first: it's part of the growth already under way.
      following = followingNow
      following[block, default: 0] += delta
      if abs(following[block] ?? 0) < 0.5 { following[block] = nil }
      followingNow = following
      baseRemaining = nil
    } else {
      unmeasured[block, default: 0] += delta
      if abs(unmeasured[block] ?? 0) < 0.5 { unmeasured[block] = nil }
      if unmeasuredSince == nil { unmeasuredSince = now }
      let since = unmeasuredSince
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.unmeasuredLifetime) { [weak self] in
        guard let self, self.unmeasuredSince == since, since != nil else { return }
        self.clearUnmeasured()
      }
    }
    publish()
  }

  /// The row took `amount` of its change at once, all of it above the line
  /// being read (`landAboveReadingLine`): the first blocks' shares, from the
  /// top, are done. A block that hasn't reported its share yet does so soon.
  func land(_ amount: CGFloat) {
    following = followingNow
    baseRemaining = nil
    let left = Self.take(Self.take(amount, from: &unmeasured), from: &following)
    followingNow = following
    if unmeasured.isEmpty { unmeasuredSince = nil }
    landed = abs(left) >= 0.5 ? (left, Date.timeIntervalSinceReferenceDate) : nil
    publish()
  }

  /// Takes `amount` out of the shares going its way, first block first, and
  /// returns what they didn't have.
  private static func take(_ amount: CGFloat, from shares: inout [Int: CGFloat]) -> CGFloat {
    var left = amount
    for block in shares.keys.sorted() where abs(left) >= 0.5 {
      guard let share = shares[block], share.sign == left.sign else { continue }
      let taken = abs(share) < abs(left) ? share : left
      left -= taken
      shares[block] = abs(share - taken) < 0.5 ? nil : share - taken
    }
    return left
  }

  /// The list started (or retargeted) the row's growth to its new height:
  /// everything held now follows it.
  func beginGrowth() {
    growthBegan = Date.timeIntervalSinceReferenceDate
    following = pending
    followingNow = following
    unmeasured = [:]
    unmeasuredSince = nil
    baseRemaining = nil
  }

  /// The row has `remaining` still to grow: every following share eases by
  /// the same fraction of the way. Changes it hasn't measured stay whole.
  func update(remaining: CGFloat) {
    guard !following.isEmpty else { return }
    let start = baseRemaining ?? remaining
    baseRemaining = start
    guard abs(start) >= 0.5, abs(remaining) >= 0.5, remaining.sign == start.sign else { return endFollowing() }
    let fraction = min(1, remaining / start)
    followingNow = following.mapValues { ($0 * fraction * 2).rounded() / 2 }
    publish()
  }

  /// The row's growth ended: its shares are done; changes it never measured
  /// still wait for their own.
  func growthFinished() {
    endFollowing()
  }

  /// The row was measured without a new height (at rest, or confirming the
  /// target of the growth under way). Changes that add up to nothing (one
  /// image growing as another shrinks) never get a growth: they let go.
  func measuredUnchanged() {
    if abs(unmeasured.values.reduce(0, +)) < 0.5 { clearUnmeasured() }
  }

  /// The row landed at its new height: nothing is held.
  func settle() {
    growthBegan = -.infinity
    following = [:]
    followingNow = [:]
    baseRemaining = nil
    unmeasured = [:]
    unmeasuredSince = nil
    landed = nil
    publish()
  }

  private func endFollowing() {
    // A report after this belongs to no growth: it waits for its own.
    growthBegan = -.infinity
    following = [:]
    followingNow = [:]
    baseRemaining = nil
    publish()
  }

  private func clearUnmeasured() {
    unmeasured = [:]
    unmeasuredSince = nil
    publish()
  }

  private func publish() {
    let drawn = followingNow.merging(unmeasured, uniquingKeysWith: +).filter { abs($0.value) >= 0.5 }
    if drawn != pending { pending = drawn }
  }

  /// How far a block (or bubble) starting at `block` is drawn up.
  func lift(before block: Int) -> CGFloat {
    pending.reduce(0) { $1.key < block ? $0 + $1.value : $0 }
  }

  /// How much of the bottom of the blocks `blocks` is cut off.
  func cut(in blocks: some Sequence<Int>) -> CGFloat {
    max(0, blocks.reduce(0) { $0 + (pending[$1] ?? 0) })
  }
}

extension EnvironmentValues {
  /// The row's `AgentImageRowGrowth`, from the list (Image Previews only).
  @Entry var agentImageRowGrowth: AgentImageRowGrowth?
  /// The block a gallery is in, so it can report its growth.
  @Entry var agentImageBlock: Int?
}

/// Holds a preview's read while it's on screen. Lives behind the preview,
/// invisible to touches and accessibility.
final class AgentImageMarkerView: ViewportPlacedView {
  /// Other inline media reuse the transcript's actual viewport test.
  var onVisibilityChange: ((Bool) -> Void)?
  private(set) var sighting: AgentImageSighting?
  private var request: URLRequest?
  private var shown: AgentImageSighting?
  /// Dismantled by SwiftUI: its hide is already queued (`dismantle`).
  private var isDismantled = false
  private let previews: AgentImagePreviews
  private let visibility: AgentImageVisibility

  init(previews: AgentImagePreviews = .shared, visibility: AgentImageVisibility = .shared) {
    self.previews = previews
    self.visibility = visibility
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    visibility.add(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var isOnScreen = false {
    didSet {
      if isOnScreen != oldValue {
        sync()
        onVisibilityChange?(isOnScreen)
      }
    }
  }

  func contentRevised(delta: CGFloat = 0) { visibility.revised(self, delta: delta) }

  /// Inside what the reader sees, not just the margin: its read goes first.
  var isInView = false {
    didSet { if isInView != oldValue { syncPriority() } }
  }
  /// The key this marker counts as in view for.
  private var countedInView: AgentImagePreviews.Key?

  func configure(_ sighting: AgentImageSighting, request: URLRequest) {
    self.request = request
    guard sighting != self.sighting else { return }
    visibility.move(self, from: self.sighting?.key, to: sighting.key)
    self.sighting = sighting
    sync()
    visibility.setNeedsUpdate()
  }

  /// Shows the current sighting while on screen, and nothing otherwise.
  private func sync() {
    let wanted = isOnScreen && window != nil ? sighting : nil
    guard wanted != shown else { return }
    if let shown { previews.hide(shown) }
    shown = wanted
    // Its priority before its read is asked for, so the queue sees it.
    syncPriority()
    if let wanted, let request { previews.show(wanted, request: request) }
  }

  /// Counts this marker in view for its shown key, both ways.
  private func syncPriority() {
    let wanted = isInView ? shown?.key : nil
    guard wanted != countedInView else { return }
    if let countedInView { previews.leaveView(countedInView) }
    countedInView = wanted
    if let wanted { previews.enterView(wanted) }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard !isDismantled else { return }
    if window == nil { isOnScreen = false } else { visibility.setNeedsUpdate() }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    visibility.setNeedsUpdate()
  }

  /// Leaves the screen for good (SwiftUI dismantled it). SwiftUI dismantles
  /// in the middle of a view-graph update, and hiding writes the observed
  /// `AgentImagePreviews.visible`, which AttributeGraph rejects mid-update
  /// (it aborted removing a row with an image link). So it leaves on the
  /// next turn of the main queue.
  func dismantle() {
    // Leaving the window during the same update must not hide it early either.
    isDismantled = true
    DispatchQueue.main.async { [self] in
      isOnScreen = false
      visibility.move(self, from: sighting?.key, to: nil)
      sighting = nil
      sync()
    }
  }
}

/// `AgentImageMarkerView` in SwiftUI.
struct AgentImageMarker: UIViewRepresentable {
  let sighting: AgentImageSighting
  let request: URLRequest

  func makeUIView(context: Context) -> AgentImageMarkerView { AgentImageMarkerView() }

  func updateUIView(_ view: AgentImageMarkerView, context: Context) {
    view.configure(sighting, request: request)
  }

  static func dismantleUIView(_ view: AgentImageMarkerView, coordinator: ()) {
    view.dismantle()
  }
}
