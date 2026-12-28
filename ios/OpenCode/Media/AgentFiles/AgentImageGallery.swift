import QuartzCore
import Sharing
import SwiftUI

/// What a block's named files show (Image Previews, for everyone):
/// images in the session's folder as a bento (a lone one at most
/// `loneMaxHeight` tall) once their shape is known (a header probe), held
/// out of the layout until then, so an image enters once at its own size;
/// one outside it as Tap to load once its folder says it's there (it's never
/// read before the tap: reading starts a server location for its folder); and
/// everything else as file cards. An image that isn't there shows nothing.
nonisolated struct AgentImagePlan: Equatable {
  var previews: [AgentFileReference] = []
  var notFound: [AgentFileReference] = []
  var outside: [AgentFileReference] = []
  var cards: [AgentFileReference] = []
  /// Images too large to draw in place, shown as cards: still watched, so a
  /// new place can read them again.
  var unavailable: [AgentFileReference] = []
  /// What each file shows, in the order they're named.
  var items: [AgentImageItem] = []

  /// Every image the app may read here: each keeps a marker on screen, so
  /// reads, rechecks and retries follow it whatever it shows now.
  var watched: [AgentFileReference] { previews + notFound + unavailable }

  /// A lone image stands at most this tall, like a Markdown image.
  static let loneMaxHeight = MediaFrame.inlineImageMaxHeight
  /// The shape a preview holds if its size is ever unknown in the gallery.
  static let placeholderAspect: CGFloat = 4 / 3
  /// Images a gallery draws; the last stands in for the rest (`+N`).
  static let maxTiles = ToolImageMosaic.maxVisibleTiles

  /// `phase` is the read's state for a file the app may read; `allowed`
  /// says an outside file was tapped to load, and `listed` that one is there.
  static func make(
    files: [AgentFileReference],
    directory: String?,
    phase: (AgentFileReference, AgentFileReference.Target) -> AgentImagePreviews.Phase,
    allowed: (AgentFileReference.Target) -> Bool,
    sized: (AgentFileReference.Target) -> Bool = { _ in false },
    deferred: (AgentFileReference.Target) -> Bool = { _ in false },
    listed: (AgentFileReference, AgentFileReference.Target) -> Bool = { _, _ in true }
  ) -> AgentImagePlan {
    var plan = AgentImagePlan()
    for file in files {
      guard file.kind == .image, !file.isVectorImage, let target = file.target(in: directory) else {
        plan.cards.append(file)
        plan.items.append(.card(watched: false))
        continue
      }
      let isAllowed = allowed(target)
      guard (isInside(target, directory: directory) && !deferred(target)) || isAllowed else {
        guard listed(file, target) else {
          plan.items.append(.unlisted)
          continue
        }
        plan.outside.append(file)
        plan.items.append(.outside)
        continue
      }
      switch phase(file, target) {
      case .missing:
        plan.notFound.append(file)
        // One that was asked for doesn't vanish under the finger.
        plan.items.append(isAllowed ? .notFound : .missing)
      case .unavailable:
        plan.cards.append(file)
        plan.unavailable.append(file)
        plan.items.append(.card(watched: true))
      case .waiting, .loading, .loaded, .stalled:
        plan.previews.append(file)
        plan.items.append(.preview(sized: sized(target)))
      }
    }
    return plan
  }

  /// Every preview with a shape in one decided batch.
  static func segments(_ items: [AgentImageItem]) -> [AgentImageSegment] {
    segments(items) { items[$0] == .preview(sized: true) ? 0 : nil }
  }

  /// The files in the order they're named: each decided batch of previews
  /// as one bento where its first image is named (`batch`), but below every
  /// batch decided before it, so one that comes late never moves what's up;
  /// each run of file cards together (one row); and each Tap to load card
  /// alone. Nothing is drawn for a preview in no batch yet, nor for a file
  /// that isn't there.
  static func segments(_ items: [AgentImageItem], batch: (Int) -> Int?) -> [AgentImageSegment] {
    var runs: [Int: [Int]] = [:]
    for (index, item) in items.enumerated() where item.isPreview {
      if let b = batch(index) { runs[b, default: []].append(index) }
    }
    // Where each batch goes: at the file its first image is, or after the
    // batch before it when that's further down.
    var bentosAt: [Int: [[Int]]] = [:]
    var floor = 0
    for b in runs.keys.sorted() {
      guard let run = runs[b] else { continue }
      floor = max(floor, run[0])
      bentosAt[floor, default: []].append(run)
    }
    var segments: [AgentImageSegment] = []
    for (index, item) in items.enumerated() {
      switch (item, segments.last) {
      case let (.card, .cards(indices)?): segments[segments.count - 1] = .cards(indices + [index])
      case (.card, _): segments.append(.cards([index]))
      case (.notFound, _): segments.append(.notFound(index))
      case (.outside, _): segments.append(.outside(index))
      case (.preview, _), (.missing, _), (.unlisted, _): break
      }
      for run in bentosAt[index] ?? [] { segments.append(.run(run)) }
    }
    return segments
  }

  /// Read from the session's own location, which is already running.
  static func isInside(_ target: AgentFileReference.Target, directory: String?) -> Bool {
    // A machine file starts no location, so it loads like one in the project.
    if target.machine != nil { return true }
    guard let directory else { return false }
    return target.location == directory || target.location == AgentFileReference.normalized(directory)
  }

  /// Accessibility value for a Tap to load card: distinguishes an in-project
  /// image deferred by Low Data Mode from a path outside the project.
  static func outsideAccessibilityValue(for file: AgentFileReference, in directory: String?) -> String {
    guard let target = file.target(in: directory) else { return "Outside the project" }
    return isInside(target, directory: directory) ? "Deferred for Low Data Mode" : "Outside the project"
  }

  /// The images held out of the layout until their shape is known.
  static func held(_ items: [AgentImageItem]) -> [Int] {
    items.indices.filter { items[$0] == .preview(sized: false) }
  }

  /// The images worth asking about now: enough to fill the gallery and as many
  /// again, so one naming a thousand reads two dozen. One that isn't there
  /// makes room for the next.
  static func window(_ items: [AgentImageItem], tiles: Int = maxTiles) -> [Int] {
    var window: [Int] = [], present = 0
    for index in items.indices where present < 2 * tiles {
      switch items[index] {
      case .preview:
        window.append(index)
        present += 1
      case .missing, .notFound, .card(watched: true): window.append(index)
      case .outside, .unlisted, .card(watched: false): break
      }
    }
    return window
  }

  /// A preview's shape: its pixels' when known, else a guess from its name.
  static func aspect(of size: CGSize?, guessing file: AgentFileReference? = nil) -> CGFloat {
    guard let size, size.width > 0, size.height > 0 else { return file.map(guessedAspect) ?? placeholderAspect }
    return size.width / size.height
  }

  /// The shape a file's name suggests, for a placeholder standing in for one
  /// the server is slow to send (a remembered shape comes first, through the
  /// size cache).
  static func guessedAspect(_ file: AgentFileReference) -> CGFloat {
    let name = file.name.lowercased()
    func has(_ words: [String]) -> Bool { words.contains { name.contains($0) } }
    if has(["screenshot", "screen-shot", "simulator", "iphone", "phone", "ios", "mobile"]) { return 1179.0 / 2556 }
    if has(["pano", "banner", "strip", "header", "wide"]) { return 3 }
    if has(["icon", "avatar", "logo", "square", "thumb"]) { return 1 }
    return placeholderAspect
  }
}

/// What one named file shows.
nonisolated enum AgentImageItem: Equatable, Sendable {
  /// A preview; with a shape to draw (known, or guessed once overdue) or
  /// held out of the layout until it has one.
  case preview(sized: Bool)
  /// Not there: nothing.
  case missing
  /// Tapped to load, and not there.
  case notFound
  case outside
  /// Outside the project, and not known to be there: nothing.
  case unlisted
  /// A file card; `watched` for an image too large to draw in place.
  case card(watched: Bool)

  var isPreview: Bool {
    if case .preview = self { true } else { false }
  }
}

nonisolated enum AgentImageSegment: Equatable, Sendable {
  case run([Int])
  case notFound(Int)
  case outside(Int)
  case cards([Int])

  /// The first file it shows: its identity.
  var first: Int {
    switch self {
    case let .run(indices), let .cards(indices): indices[0]
    case let .notFound(index), let .outside(index): index
    }
  }
}

extension EnvironmentValues {
  /// How much more room the reply's other blocks leave around this one while
  /// it shows something (`MarkdownFlow`): part of what its row grows by.
  @Entry var mediaBlockGap: CGFloat = 0
  /// The gallery's block ends a reply still streaming, so more images may
  /// be named in it: its bento gathers them a moment before deciding.
  @Entry var agentImageGathering = false
  /// Every image a reply names, in order, so full screen swipes through them.
  @Entry var agentImageSiblings: [AgentFileReference] = []
  /// The place these blocks are shown (a reply's item): each new place an
  /// image is named rechecks it, and its full-screen flight starts there.
  @Entry var agentImageOccurrence = "blocks"
}

// MARK: - Layout

/// What one block's gallery lays out, kept by the store across cell reloads.
/// It's worked out again once a turn when something it shows changes, and its
/// row hears by how much its height is about to change before any view does.
@MainActor
@Observable
final class AgentImageGalleryModel {
  struct Inputs: Equatable {
    var files: [AgentFileReference]
    var server: OpenCodeServer
    var directory: String?
    /// The block is the end of a reply still streaming: it may name more.
    var gathering: Bool
    var usesCarousel: Bool
  }

  struct Layout: Equatable {
    var segments: [AgentImageSegment] = []
    /// By file: the shape each tile was laid out for, its corners on the
    /// bento's own edge, and its batch and place in it.
    var tiles: [Int: Tile] = [:]
    /// The tile standing in for images past the last, and how many.
    var overflow: (tile: Int, count: Int)?
    /// Images with nothing on screen that are read all the same.
    var markers: [Int] = []
    var probes: [AgentImagePreviews.Key] = []
    /// Files outside the project, whose folders say whether they're there.
    var asked: [AgentFileReference] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.segments == rhs.segments && lhs.tiles == rhs.tiles && lhs.overflow?.tile == rhs.overflow?.tile
        && lhs.overflow?.count == rhs.overflow?.count && lhs.markers == rhs.markers && lhs.probes == rhs.probes
        && lhs.asked == rhs.asked
    }
  }

  struct Tile: Equatable {
    var aspect: CGFloat
    var corners: CACornerMask
    var notBefore: TimeInterval
  }

  let place: String
  @ObservationIgnored private weak var previews: AgentImagePreviews?
  @ObservationIgnored private weak var row: InlineImageRow?
  @ObservationIgnored private weak var availability: MediaAvailability?
  @ObservationIgnored private var fallbackPaths: [String] = []
  @ObservationIgnored private var gap: CGFloat = 0
  @ObservationIgnored private var inputs: Inputs?
  @ObservationIgnored private var layout = Layout()
  @ObservationIgnored private var needsLayout = true
  private var revision = 0

  @ObservationIgnored fileprivate(set) var batches: [AgentImagePreviews.BentoBatch] = []
  /// When its undecided images first had one to show.
  @ObservationIgnored private var gatheringSince: TimeInterval?
  /// When it first had images nobody had answered for.
  @ObservationIgnored private var heldSince: TimeInterval?
  @ObservationIgnored private var wakeup: Task<Void, Never>?
  @ObservationIgnored var isPresented = false
  /// Whether every image had a shape the first time it was drawn (remembered
  /// shapes): such a gallery shows from the first frame.
  @ObservationIgnored private var wasReadyAtFirstSight: Bool?
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init(place: String, previews: AgentImagePreviews) {
    self.place = place
    self.previews = previews
  }

  /// The layout for a view's body to draw. Worked out here only when what the
  /// view was handed changed, or it's back after changes it missed.
  func current(
    _ inputs: Inputs, row: InlineImageRow, gap: CGFloat, availability: MediaAvailability?, fallbackPaths: [String]
  ) -> Layout {
    _ = revision
    self.row = row
    row.owner = self
    self.gap = gap
    self.fallbackPaths = fallbackPaths
    if self.availability !== availability {
      self.availability = availability
      needsLayout = true
    }
    if needsLayout || inputs != self.inputs {
      self.inputs = inputs
      needsLayout = false
      layout = make(inputs)
    }
    return layout
  }

  /// Something it shows changed. With no view, it waits for one.
  func relayout() {
    guard let inputs, let row, row.owner === self else {
      needsLayout = true
      return
    }
    let next = make(inputs)
    guard next != layout else { return }
    if next.segments != layout.segments || next.tiles != layout.tiles {
      let toggles = next.segments.isEmpty == layout.segments.isEmpty ? 0 : next.segments.isEmpty ? -gap : gap
      row.anchor.revised(delta: height(next, inputs, width: row.width) - height(layout, inputs, width: row.width) + toggles)
    }
    layout = next
    revision &+= 1
  }

  /// Its column changed width: its corners may be other tiles' now.
  func widthChanged() { relayout() }

  private func wake(after delay: TimeInterval) {
    guard wakeup == nil, let previews else { return }
    wakeup = Task { [weak self, sleep = previews.sleep] in
      try? await sleep(.milliseconds(Int(max(0, delay) * 1000) + 1))
      self?.wakeup = nil
      self?.relayout()
    }
  }

  /// `AgentImagePreviews.settleBento`; at most `room` images go in.
  @discardableResult
  func settle(
    _ pending: [(key: AgentImagePreviews.Key, aspect: CGFloat?)], room: Int = .max, gathering: Bool, now: TimeInterval
  ) -> [AgentImagePreviews.BentoBatch] {
    let known = pending.filter { $0.aspect != nil }.prefix(max(0, room))
    guard !known.isEmpty else {
      gatheringSince = nil
      return batches
    }
    let since = gatheringSince ?? now
    gatheringSince = since
    if gathering || known.count < min(pending.count, room), now - since < AgentImagePreviews.bentoGather {
      wake(after: since + AgentImagePreviews.bentoGather - now)
      return batches
    }
    let batch = AgentImagePreviews.BentoBatch(
      paths: known.map(\.key.path), aspects: known.map { $0.aspect ?? AgentImagePlan.placeholderAspect }, decidedAt: now
    )
    batches.append(batch)
    gatheringSince = nil
    AgentImagePreviews.trace("image-bento", [
      "count": batch.paths.count, "arrangement": AgentImageBento(aspects: batch.aspects, width: 360).arrangement.rawValue,
    ])
    return batches
  }

  private func key(_ target: AgentFileReference.Target, _ inputs: Inputs) -> AgentImagePreviews.Key {
    AgentImagePreviews.Key(server: inputs.server.persistenceID, path: target.absolutePath)
  }

  /// Each batch of images is laid out once, as a bento, when every shape in it
  /// is known and the block has stopped naming images (bounded by
  /// `bentoGather`): it never reshuffles as more arrive. Until the first batch
  /// the gallery shows nothing (cards wait too, for as long), so nothing enters
  /// and then moves. While the list's session opens, a gallery that couldn't
  /// show at once waits for the opening to settle (`holdsEntrances`).
  private func make(_ inputs: Inputs) -> Layout {
    guard let previews else { return Layout() }
    let files = inputs.files, now = Date.timeIntervalSinceReferenceDate
    let targets = files.map { $0.kind == .image && !$0.isVectorImage ? $0.target(in: inputs.directory) : nil }
    describe(files, targets: targets, inputs, to: previews)

    let plan = AgentImagePlan.make(
      files: files, directory: inputs.directory,
      phase: { _, target in previews.entry(key(target, inputs)).phase },
      allowed: { previews.isAllowed(key($0, inputs)) },
      sized: { target in
        let entry = previews.entry(key(target, inputs))
        return entry.size != nil || entry.overdue
      },
      deferred: { target in
        let key = key(target, inputs)
        return previews.isDeferredByNetwork(key) || previews.box(key).outside != nil
      },
      listed: { file, target in
        guard let availability, previews.box(key(target, inputs)).outside == nil else { return true }
        return availability.state(for: file, server: inputs.server, directory: inputs.directory).media != nil
      }
    )
    let items = plan.items
    let window = AgentImagePlan.window(items)
    func path(_ index: Int) -> String? { targets[index]?.absolutePath }

    let decided = Set(batches.flatMap(\.paths))
    let isDrawn = { (index: Int) in items[index].isPreview && path(index).map(decided.contains) == true }
    let room = AgentImagePlan.maxTiles - items.indices.count(where: isDrawn)
    let undecided = window.filter { items[$0].isPreview && !isDrawn($0) }
    let isReady = !window.contains { items[$0] == .preview(sized: false) }
    let readyAtOnce = wasReadyAtFirstSight ?? isReady
    if !items.isEmpty { wasReadyAtFirstSight = readyAtOnce }
    let holdsOpening = !isPresented && previews.holdsEntrances && !readyAtOnce
    if !holdsOpening, room > 0 {
      let pending = undecided.compactMap { index -> (key: AgentImagePreviews.Key, aspect: CGFloat?)? in
        guard let target = targets[index] else { return nil }
        let key = key(target, inputs), size = previews.entry(key).size
        return (key, items[index] == .preview(sized: true) ? AgentImagePlan.aspect(of: size, guessing: files[index]) : nil)
      }
      settle(pending, room: room, gathering: inputs.gathering && !readyAtOnce, now: now)
    }
    var batchOf: [String: Int] = [:]
    for (n, batch) in batches.enumerated() { for path in batch.paths where batchOf[path] == nil { batchOf[path] = n } }

    var layout = Layout()
    let isWaiting = batches.isEmpty && !undecided.isEmpty && holdsCards(items, now: now)
    let holdsAll = !isPresented && (holdsOpening || isWaiting)
    if !holdsAll {
      layout.segments = AgentImagePlan.segments(items) { path($0).flatMap { batchOf[$0] } }
      place(&layout, inputs, path: path, batchOf: batchOf)
      let shown = layout.tiles.count
      if shown >= AgentImagePlan.maxTiles, let last = lastTile(layout) {
        let more = items.count(where: \.isPreview) - shown
        if more > 0 { layout.overflow = (last, more) }
      }
    }
    layout.markers = window.filter { index in
      switch items[index] {
      case .preview: layout.tiles[index] == nil
      case .missing: true
      case .notFound, .card(watched: true): holdsAll
      case .outside, .unlisted, .card(watched: false): false
      }
    }
    layout.probes = window.compactMap { targets[$0].map { key($0, inputs) } }
    layout.asked = items.indices.filter { items[$0] == .outside || items[$0] == .unlisted }.map { files[$0] }
    return layout
  }

  /// Tells the store what each image is, before anything of it is read.
  private func describe(
    _ files: [AgentFileReference], targets: [AgentFileReference.Target?], _ inputs: Inputs, to previews: AgentImagePreviews
  ) {
    let bucket = inputs.usesCarousel
      ? MediaCarouselLayout.cardThumbnailLongEdge : AgentImagePreviews.bucket(forImageCount: targets.count { $0 != nil })
    for (file, target) in zip(files, targets) {
      guard let target else { continue }
      let box = previews.box(key(target, inputs))
      let source = AgentImagePreviews.Source(
        server: inputs.server, file: file, directory: inputs.directory, fallbackPaths: fallbackPaths
      )
      if box.source != source { box.source = source }
      box.places.insert(place)
      box.bucket = max(box.bucket, bucket)
    }
  }

  /// Files named beside images nobody has answered for wait with them, but
  /// only so long: one silent image never keeps the rest from showing.
  private func holdsCards(_ items: [AgentImageItem], now: TimeInterval) -> Bool {
    let since = heldSince ?? now
    heldSince = since
    let left = since + AgentImagePreviews.bentoGather - now
    guard left > 0 else { return false }
    let hasMore = items.contains { if case .card = $0 { true } else { $0 == .outside } }
    if hasMore { wake(after: left) }
    return true
  }

  /// The bento each run makes in the column it's in.
  private func bento(_ aspects: [CGFloat], width: CGFloat) -> AgentImageBento {
    AgentImageBento(
      aspects: aspects, width: width, spacing: AgentImageTunables.gutter.value, loneMaxHeight: AgentImagePlan.loneMaxHeight
    )
  }

  private func place(_ layout: inout Layout, _ inputs: Inputs, path: (Int) -> String?, batchOf: [String: Int]) {
    let width = row.map(\.width).flatMap { $0 > 0 ? $0 : nil } ?? 370
    for case let .run(indices) in layout.segments {
      let batch = path(indices[0]).flatMap { batchOf[$0] }.map { batches[$0] }
      let aspects = indices.map { path($0).flatMap { batch?.aspect(of: $0) } ?? AgentImagePlan.placeholderAspect }
      let tiles = bento(aspects, width: width).tiles
      for (n, index) in indices.enumerated() {
        layout.tiles[index] = Tile(
          aspect: aspects[n], corners: tiles.indices.contains(n) && !inputs.usesCarousel ? tiles[n].corners : .all,
          notBefore: AgentImagePreviews.pixelsNotBefore(batch, index: n)
        )
      }
    }
  }

  private func lastTile(_ layout: Layout) -> Int? {
    for case let .run(indices) in layout.segments.reversed() { return indices.last }
    return nil
  }

  /// About how tall `layout` stands: exact for its images, and a card's usual
  /// height for the rest, which rarely change with them.
  private func height(_ layout: Layout, _ inputs: Inputs, width: CGFloat) -> CGFloat {
    guard width > 0 else { return 0 }
    let heights = layout.segments.map { segment -> CGFloat in
      guard case let .run(indices) = segment else { return 60 }
      if inputs.usesCarousel, indices.count >= 2 { return MediaCarouselTunables.cardHeight.value }
      return bento(indices.compactMap { layout.tiles[$0]?.aspect }, width: width).height
    }
    return heights.reduce(0, +) + TranscriptMetrics.clustered * CGFloat(max(0, heights.count - 1))
  }
}

// MARK: - Views

struct AgentImageGallery: View {
  let files: [AgentFileReference]
  let server: OpenCodeServer
  let directory: String?
  let onPreviewImage: (TranscriptImagePreview) -> Void
  let onOpenFile: (AgentFileReference) -> Void
  @Environment(\.agentImageSiblings) private var siblings
  @Environment(\.agentImageOccurrence) private var occurrence
  @Environment(\.agentImageBlock) private var block
  @Environment(\.agentImageGathering) private var gathering
  @Environment(\.mediaBlockGap) private var gap
  @Environment(\.mediaAvailability) private var availability
  @Environment(\.mediaFallbackPaths) private var fallbackPaths
  @State private var row = InlineImageRow()
  @State private var watch = AgentFileWatch()
  @Shared(.experimental(.mediaCarousel)) private var mediaCarouselExperiment
  private var previews: AgentImagePreviews { .shared }

  var body: some View {
    let model = previews.gallery(place)
    let usesCarousel = ExperimentalFeature.mediaCarousel.isActive(mediaCarouselExperiment)
    let layout = model.current(
      .init(files: files, server: server, directory: directory, gathering: gathering, usesCarousel: usesCarousel),
      row: row, gap: gap, availability: availability, fallbackPaths: fallbackPaths
    )
    MediaStack(spacing: TranscriptMetrics.clustered) {
      ForEach(layout.segments, id: \.first) { segment in
        self.segment(segment, layout: layout, usesCarousel: usesCarousel)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      ZStack {
        // Images with no frame of their own, but read, and found when their batch lands.
        ForEach(layout.markers, id: \.self) { index in
          sighting(files[index]).map(marker)
        }
      }
    }
    .background { AgentImageRowAnchor.Placement(anchor: row.anchor) }
    .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
      let moved = abs(row.width - size.width) > 0.5
      row.width = size.width
      if moved { model.widthChanged() }
      if size.height > 0.5 { previews.markPresented(place) }
    }
    .onMediaVisibilityChange { isVisible, isNear in
      watch.isVisible = isVisible
      watch.isNear = isNear
      follow(layout.asked, in: model)
    }
    .onChange(of: layout.asked) { follow(layout.asked, in: model) }
    .task(id: layout.probes) { await previews.shapes(layout.probes) }
  }

  private var place: String { "\(server.persistenceID)|\(occurrence)#\(block ?? -1)" }

  private func follow(_ asked: [AgentFileReference], in model: AgentImageGalleryModel) {
    guard let availability else { return }
    watch.didChange = { [weak model] in model?.relayout() }
    watch.follow(asked, in: availability, server: server, directory: directory, fallbackPaths: fallbackPaths)
  }

  @ViewBuilder
  private func segment(_ segment: AgentImageSegment, layout: AgentImageGalleryModel.Layout, usesCarousel: Bool) -> some View {
    switch segment {
    case let .run(indices):
      if usesCarousel, indices.count >= 2 {
        MediaCarouselStrip(
          stripID: "\(place)|\(indices[0])",
          items: indices.map { CarouselImage(index: $0, id: files[$0].id) },
          aspect: { _, item in layout.tiles[item.index]?.aspect }
        ) { _, item, _, cornerRadius in
          tile(item.index, layout: layout, radius: cornerRadius)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-image-carousel")
      } else {
        // The shapes it was decided for, whatever arrived since: nothing in it moves.
        AgentImageBentoLayout(
          aspects: indices.compactMap { layout.tiles[$0]?.aspect },
          spacing: AgentImageTunables.gutter.value,
          loneMaxHeight: AgentImagePlan.loneMaxHeight
        ) {
          ForEach(indices, id: \.self) { index in
            tile(index, layout: layout, radius: MediaFrame.cornerRadius)
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-image-gallery")
      }
    case let .notFound(index):
      AgentImageStatusCard(file: files[index], status: .notFound)
        .background { sighting(files[index]).map(marker) }
    case let .outside(index):
      let file = files[index]
      Button {
        if let sighting = sighting(file) { previews.allow(sighting.key) }
      } label: {
        AgentImageStatusCard(file: file, status: .outside)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(file.name)
      .accessibilityValue(AgentImagePlan.outsideAccessibilityValue(for: file, in: directory))
      .accessibilityHint("Loads the image")
      .accessibilityIdentifier("agent-image-outside")
    case let .cards(indices):
      AgentFileCards(files: indices.map { files[$0] }, server: server, directory: directory, onOpen: onOpenFile)
        .background {
          ZStack {
            // An image too large to draw keeps its marker, so a new place reads it again.
            ForEach(indices.filter { files[$0].kind == .image && !files[$0].isVectorImage }, id: \.self) { index in
              sighting(files[index]).map(marker)
            }
          }
        }
    }
  }

  private struct CarouselImage: Identifiable {
    let index: Int
    let id: String
  }

  private func tile(_ index: Int, layout: AgentImageGalleryModel.Layout, radius: CGFloat) -> some View {
    let isLast = layout.overflow?.tile == index
    return Group {
      if let sighting = sighting(files[index]), let place = layout.tiles[index] {
        AgentImageTile(
          file: files[index], sighting: sighting, server: server, directory: directory, radius: radius, place: place,
          overflowCount: isLast ? layout.overflow?.count ?? 0 : 0,
          standsInFor: isLast ? files[(index + 1)...].compactMap { self.sighting($0)?.mediaID } : [],
          previews: previews, open: { open(sighting, file: files[index]) }
        )
      }
    }
  }

  private func sighting(_ file: AgentFileReference) -> AgentImageSighting? {
    guard file.kind == .image, let target = file.target(in: directory) else { return nil }
    return AgentImageSighting(
      key: .init(server: server.persistenceID, path: target.absolutePath), occurrence: occurrence
    )
  }

  /// Reads the file while this preview is on screen (`AgentImageVisibility`).
  private func marker(_ sighting: AgentImageSighting) -> some View {
    AgentImageMarker(sighting: sighting, request: AgentImageTile.unmade).accessibilityHidden(true)
  }

  /// Full screen swipes through every image of the reply that's loaded, in
  /// order. Until a read has answered for this place, the viewer reads the
  /// file itself.
  private func open(_ sighting: AgentImageSighting, file: AgentFileReference) {
    let entry = previews.entry(sighting.key)
    if entry.phase == .stalled { return previews.retry(sighting) }
    guard entry.phase == .loaded, previews.isFresh(sighting), let image = previews.image(sighting.key) else {
      return onOpenFile(previews.box(sighting.key).resolved ?? file)
    }
    var seen = Set<String>()
    let pages: [TranscriptImagePreview.Page] = (siblings.contains(file) ? siblings : files).compactMap { sibling in
      // Only pages read and confirmed for this reply: never a file since gone.
      guard let page = self.sighting(sibling), seen.insert(page.mediaID).inserted,
            page == sighting || previews.isConfirmed(page), let image = previews.image(page.key) else { return nil }
      return .init(id: page.mediaID, image: image, label: sibling.name)
    }
    onPreviewImage(TranscriptImagePreview(
      id: sighting.mediaID,
      pages: pages.contains { $0.id == sighting.mediaID } ? pages : [.init(id: sighting.mediaID, image: image, label: file.name)]
    ))
  }
}

/// One preview: a quiet tile at its exact frame in the bento, whose pixels
/// cross-fade in where they land (a short fade under Reduce Motion; none when
/// they were already there) and fill it to its edges. A lone image's frame has
/// its own shape; in a bento, or when a recheck brings a new shape, it crops
/// gently. A view of its own, so an image's answer redraws only its tile.
private struct AgentImageTile: View {
  /// Stands in for the read's own request, which the store makes when it
  /// starts (`AgentImagePreviews.Source`).
  static let unmade = URLRequest(url: URL(filePath: "/"))

  let file: AgentFileReference
  let sighting: AgentImageSighting
  let server: OpenCodeServer
  let directory: String?
  let radius: CGFloat
  let place: AgentImageGalleryModel.Tile
  let overflowCount: Int
  /// Pages it stands in for besides its own (`+N`).
  let standsInFor: [String]
  let previews: AgentImagePreviews
  let open: () -> Void

  var body: some View {
    let entry = previews.entry(sighting.key)
    // Off screen a tile holds no pixels: only the cache keeps them.
    let image = entry.phase == .loaded && previews.isVisible(sighting) ? previews.image(sighting.key) : nil
    let isStalled = entry.phase == .stalled
    let outline = place.corners.tileShape(outer: radius, inner: min(radius, AgentImageTunables.innerRadius.value))
    Button(action: open) {
      ZStack {
        InlineImageBacking(hasDarkInk: image != nil && entry.hasDarkInk)
        if let image {
          AgentImagePixels(
            mediaID: sighting.mediaID, standsInFor: standsInFor, image: image, loadedAt: entry.loadedAt, radius: radius,
            corners: place.corners, notBefore: place.notBefore
          )
        } else if isStalled {
          Image(systemName: "arrow.clockwise").font(.title3).foregroundStyle(.secondary)
        } else {
          AgentImageWaiting()
        }
        if overflowCount > 0 { ImageOverflowCount(count: overflowCount) }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background {
        if image == nil { Color.clear.mediaZoomSource(id: sighting.mediaID, cornerRadius: radius) }
      }
      .inlineImageEdge(outline)
      // The marker under the tile's fade, so the motion trace sees what's drawn.
      .background { AgentImageMarker(sighting: sighting, request: Self.unmade).accessibilityHidden(true) }
      .modifier(AgentImageAppearance(id: sighting.mediaID))
    }
    .buttonStyle(.plain)
    .transcriptDragSource(
      .agentFile(file: previews.box(sighting.key).resolved ?? file, server: server, directory: directory, cachedImage: image),
      cornerRadius: radius
    )
    .inlineImageMenu(outline: outline, image: overflowCount > 0 ? nil : image, name: file.name, file: file, open: open)
    .accessibilityLabel(overflowCount > 0 ? overflowLabel : file.name)
    .accessibilityValue(entry.phase == .loaded ? "" : isStalled ? "Couldn’t load image" : "Loading")
    .accessibilityHint(isStalled ? "Tries again" : "Opens the image")
    .accessibilityIdentifier("agent-image")
  }

  private var overflowLabel: String {
    ToolImageMosaicTile.accessibilityLabel(index: 0, total: 0, overflowCount: overflowCount)
  }
}

/// The pixels cross-fade in from the first frame that draws them (when
/// that's within a second of their landing, and no sooner than their
/// stagger in the bento), drawn per frame (SwiftUI animations don't run
/// reliably in the list's cells); over a shorter fade under Reduce Motion,
/// and at once when they were already there (a reused or reloaded cell).
struct AgentImagePixels: View {
  /// Pixels first drawn this long after landing were already there.
  static let fresh: TimeInterval = 1
  let mediaID: String
  /// Pages this tile stands in for besides its own (`+N`).
  var standsInFor: [String] = []
  let image: UIImage
  let loadedAt: TimeInterval?
  var radius: CGFloat = JustifiedImageRows.cornerRadius
  var corners: CACornerMask = .all
  var notBefore: TimeInterval = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let now = Date.timeIntervalSinceReferenceDate
    let landed = loadedAt ?? 0
    // A tile-sized cross-fade from the placeholder, on `Motion.dim`'s length.
    let fade = (reduceMotion ? Motion.reduced : Motion.dim).curve().duration
    // Kept by the store: a reloaded cell carries on from the first frame's clock.
    let begin = AgentImagePreviews.shared.fadeStart(mediaID, loadedAt: landed, now: now, fresh: Self.fresh, notBefore: reduceMotion ? 0 : notBefore)
    PerFrameFade(start: begin, duration: fade) { opacity in
      thumbnail(opacity: opacity)
    }
  }

  private func thumbnail(opacity: Double) -> some View {
    // It fills its frame, which has its own shape: the flight starts from exactly that.
    MediaThumbnail(image: image, ids: [mediaID] + standsInFor, fits: false, cornerRadius: radius, corners: corners)
      .opacity(opacity)
  }
}

/// Every display frame up to `end`, then `end`, then nothing.
struct FadeSchedule: TimelineSchedule {
  let end: Date
  var interval: TimeInterval = 1.0 / 120

  func entries(from start: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
    let step = interval, end = end
    return AnySequence(sequence(first: min(start, end)) { date in
      guard date < end else { return nil }
      return min(date.addingTimeInterval(step), end)
    })
  }
}

/// Content faded in on the display's own clock, `1 - (1 - t)²` from `start` over `duration`.
/// Always the same structure, so what it fades is never rebuilt as the fade ends: frames until
/// then, then none (one, if it already has). SwiftUI animations don't run reliably in the list's
/// cells, so tiles are drawn per frame.
struct PerFrameFade<Content: View>: View {
  let start: TimeInterval
  let duration: TimeInterval
  @ViewBuilder let content: (Double) -> Content

  var body: some View {
    TimelineView(FadeSchedule(end: Date(timeIntervalSinceReferenceDate: start + duration))) { context in
      let t = min(max((context.date.timeIntervalSinceReferenceDate - start) / duration, 0), 1)
      content(1 - pow(1 - t, 2))
    }
  }
}

/// Nothing at first, so a quick read never flashes a spinner; a slow one
/// shows a small one, faded in.
struct AgentImageWaiting: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var slow = false

  var body: some View {
    ProgressView()
      .tint(.secondary)
      .opacity(slow ? 1 : 0)
      .task {
        // motion-allow: sleep-visual-timer -- a dwell, not an exit: only a read slower than this shows the spinner
        try? await Task.sleep(for: .milliseconds(900))
        withAnimation(Motion.swap.animation(reduceMotion: reduceMotion)) { slow = true }
      }
      .accessibilityHidden(true)
  }
}

/// A named image or video outside the project, until it's tapped, and one that
/// was tapped and isn't there. (One nobody asked for that isn't there shows
/// nothing at all.)
struct AgentImageStatusCard: View {
  enum Status {
    case notFound
    case outside
    /// Tapped, and on its way.
    case loading
  }

  let file: AgentFileReference
  let status: Status

  var body: some View {
    HStack(spacing: 10) {
      Group {
        if status == .loading {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: status == .notFound ? "photo.badge.exclamationmark" : "arrow.down.circle")
        }
      }
      .font(.title3)
      .foregroundStyle(.secondary)
      .frame(width: 28, height: 24)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(status == .notFound ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(file.path)
          .font(.caption.monospaced())
          .foregroundStyle(status == .notFound ? .tertiary : .secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .background(
      Color(.secondarySystemBackground).opacity(status == .notFound ? 0.6 : 1),
      in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius)
    )
    .contentShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .modifier(NotFoundAccessibility(file: file, applies: status == .notFound))
  }

  private var title: String {
    switch status {
    case .notFound: "Not found"
    case .outside: "Tap to load"
    case .loading: "Loading"
    }
  }
}

private struct NotFoundAccessibility: ViewModifier {
  let file: AgentFileReference
  let applies: Bool

  func body(content: Content) -> some View {
    if applies {
      content
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.name)
        .accessibilityValue("Not found")
        .accessibilityIdentifier("agent-image-not-found")
    } else {
      content
    }
  }
}

/// A tile fades in where it first appears, over `Motion.swap`'s fade in
/// (kept by the store, so a reloaded cell never fades again): the bento's
/// placeholders come up as the row's soft edge passes them, and under
/// Reduce Motion, where the row lands at once, this is their cross-fade
/// (`Motion.reduced`). Nothing in a bento moves once it's laid out, so
/// there's no other motion.
struct AgentImageAppearance: ViewModifier {
  let id: String
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    let now = Date.timeIntervalSinceReferenceDate
    let shown = AgentImagePreviews.shared.tileFirstShown(id, now: now)
    PerFrameFade(start: shown, duration: Motion.swap.curve(reduceMotion: reduceMotion).duration) { opacity in
      content.opacity(opacity)
    }
  }
}
