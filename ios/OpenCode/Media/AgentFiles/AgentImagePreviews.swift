import Dependencies
import Foundation
import ImageIO
import Observation
import UIKit

/// Where an image is named: one reply (or one place) that shows it. Each new
/// one rechecks the file, since agents overwrite renders in place.
nonisolated struct AgentImageSighting: Hashable, Sendable {
  var key: AgentImagePreviews.Key
  var occurrence: String

  /// The media ID this thumbnail and its full-screen page share.
  var mediaID: String { "agent-image:\(occurrence)|\(key.path)" }
}

/// The previews of images a reply names (Image Previews, for everyone):
/// each file's shape, then its pixels, shared by every place that shows it.
/// Reads only what's on screen (`AgentImageVisibility`), a few at a time,
/// and lets go of a read nobody is waiting on. Each new place an image is
/// named rechecks it (with the server's validators when it sent any) while
/// the pixels already read stay up; a read that failed on the way is retried
/// with backoff while it's on screen. An image that isn't there, or has
/// nothing in it, takes no room, and is looked for again when something may
/// have written it (`recheckMissing`) or another reply names it.
///
/// Each image has a `Box` of its own, so an answer redraws only the tiles
/// showing that image; what a gallery lays out is worked out once a turn
/// (`AgentImageGalleryModel`). Its queues are in `AgentImagePreviews+Queue`.
@MainActor
@Observable
final class AgentImagePreviews {
  static let shared = AgentImagePreviews(
    sizes: .live,
    shouldDeferPrefetch: { NetworkPathMonitor.shared.shouldDeferLargePrefetch }
  )

  /// Above this, the image keeps its file card; the viewer still opens it.
  nonisolated static let maxBytes = 25 * 1024 * 1024
  /// Reads at once; the rest wait their turn.
  static let concurrentReads = 3
  static let concurrentProbes = 6
  /// Images remembered this run, least recently used first to go.
  static let maxImages = 4_096
  /// Pixels on screen are kept from the cache's reach up to this.
  static let maxPinnedBytes = 32 * 1024 * 1024
  /// A read nobody waits on stops this long after, so a cell reused
  /// mid-scroll doesn't restart it.
  static let releaseDelay: Duration = .milliseconds(500)
  /// Waits before another try at a read that failed on the way.
  static let retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]

  /// Pixels on the long side of a decode, for how large the image shows: alone,
  /// beside one or two others, or in a grid. The viewer reads the file itself.
  nonisolated static func bucket(forImageCount count: Int) -> Int {
    switch count {
    case ...1: ImageDownsampling.markdownThumbnailLongEdge
    case 2...3: 960
    default: ImageDownsampling.mosaicThumbnailLongEdge
    }
  }

  typealias Loader = @Sendable (URLRequest, AgentImageValidators?, @escaping @Sendable (CGSize) -> Void) async throws -> AgentImageResponse
  typealias Decoder = @Sendable (Data) async -> UIImage?
  typealias Sleep = @Sendable (Duration) async throws -> Void
  typealias Prober = @Sendable (URLRequest, String?) async throws -> AgentImageProbeResult

  /// How long an image the server has begun to send may go without saying its
  /// shape before a placeholder stands in, and how long a gallery waits for
  /// the shapes still to come before it lays out the ones it has. An image
  /// nobody has confirmed is there never gets a placeholder.
  static let shapeDeadline: Duration = {
#if DEBUG
    // Lab tests that watch a held image for longer stretch it.
    let arguments = ProcessInfo.processInfo.arguments
    if let index = arguments.firstIndex(of: "-lab-image-shape-deadline-ms"), index + 1 < arguments.count,
       let ms = Int(arguments[index + 1]) {
      return .milliseconds(ms)
    }
#endif
    return .milliseconds(700)
  }()

  nonisolated struct Key: Hashable, Sendable {
    var server: String
    var path: String
  }

  nonisolated enum Phase: Equatable, Sendable {
    /// Not read yet: on screen it waits its turn.
    case waiting
    case loading
    case loaded
    /// Not there, or nothing in it: no room.
    case missing
    /// There, but too large to draw in place: its file card.
    case unavailable
    /// Every try at reading it failed: its shape keeps its place.
    case stalled
  }

  nonisolated struct Entry: Equatable, Sendable {
    var phase: Phase = .waiting
    /// Display pixels, known from the header, a past read, or the image.
    var size: CGSize?
    /// When the pixels landed, so only an arrival fades in.
    var loadedAt: TimeInterval?
    /// A recheck is under way while what was read before stays up.
    var rechecking = false
    /// It's there, and its shape is still unknown past `shapeDeadline`: a
    /// placeholder at a guessed shape stands in rather than nothing.
    var overdue = false
    /// Dark ink on a transparent background, lost on a dark page without a backing.
    var hasDarkInk = false
  }

  /// What a gallery knows of a file, so its requests are made when a read
  /// starts and not while a row draws.
  struct Source: Equatable {
    var server: OpenCodeServer
    var file: AgentFileReference
    var directory: String?
    var fallbackPaths: [String] = []
  }

  struct Read {
    var id: Int
    var task: Task<Void, Never>
    /// The sightings it reads for: showing one again doesn't ask twice.
    var sightings: Set<AgentImageSighting>
    var cancelled = false
  }

  /// One image: what views draw, and what the queues keep of it.
  @MainActor
  @Observable
  final class Box {
    let key: Key
    fileprivate(set) var entry: Entry
    /// Outside the session's folder, or deferred under Low Data Mode, and
    /// someone tapped to load it.
    var isAllowed = false
    /// Its prefetch was deferred or refused under Low Data Mode.
    var isConstrained = false
    /// Sightings on screen, counted per marker: only these hold pixels.
    var visible: [AgentImageSighting: Int] = [:]

    @ObservationIgnored var source: Source?
    @ObservationIgnored var request: URLRequest?
    /// Where a bare name's file was found, and where it was found outside the
    /// session's folder, which waits for a tap.
    @ObservationIgnored var resolved: AgentFileReference?
    @ObservationIgnored var outside: AgentFileReference?
    @ObservationIgnored var search: Task<Void, Never>?
    /// The galleries whose layout it's part of.
    @ObservationIgnored var places: Set<String> = []
    @ObservationIgnored var interest = 0
    /// Markers in view (not just in the margin): its reads go first.
    @ObservationIgnored var inView = 0
    @ObservationIgnored var isProbed = false
    @ObservationIgnored var isProbing = false
    @ObservationIgnored var probeFailures = 0
    /// Mounted galleries waiting for its shape.
    @ObservationIgnored var shapeWaiters = 0
    @ObservationIgnored var deadline: Task<Void, Never>?
    @ObservationIgnored var read: Read?
    /// Sightings a read has answered: they don't read again.
    @ObservationIgnored var fresh: Set<AgentImageSighting> = []
    /// Sightings waiting for a read that starts after they were seen.
    @ObservationIgnored var unanswered: Set<AgentImageSighting> = []
    /// Sightings a failed read didn't answer: the retry reads for them.
    @ObservationIgnored var retrying: Set<AgentImageSighting> = []
    @ObservationIgnored var deferred: Set<AgentImageSighting> = []
    @ObservationIgnored var retry: Task<Void, Never>?
    @ObservationIgnored var failures = 0
    @ObservationIgnored var constrainedRetries = 0
    @ObservationIgnored var validators: AgentImageValidators?
    /// Counts what full reads learned about its shape, so a probe that started
    /// before one never overrides it.
    @ObservationIgnored var lastReadEvent = 0
    /// The size its pixels are wanted at, and were decoded for.
    @ObservationIgnored var bucket = 0
    @ObservationIgnored var decodedBucket = 0
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

    fileprivate init(_ key: Key, entry: Entry) {
      self.key = key
      self.entry = entry
    }

    var isInUse: Bool { interest > 0 || shapeWaiters > 0 || read != nil || isProbing || search != nil }
  }

  /// Observable flag tracking whether the active network path defers prefetches.
  var isNetworkConstrained = false

  static let maximumDeferredKeys = 64
  static let maximumConstrainedRetries = 3

  /// Called before an entry's change reaches any view when it changes the
  /// layout (a shape becoming known, a file turning out missing), so the
  /// list can ease the rows it's in.
  @ObservationIgnored var onLayoutChange: ((Key) -> Void)?
  @ObservationIgnored private var boxes = RecencyMap<Key, Box>()
  /// Pixels on screen now: the cache may let go of anything else.
  @ObservationIgnored private var pinned = RecencyMap<Key, UIImage>()
  @ObservationIgnored private var pinnedBytes = 0
  @ObservationIgnored var queue: [Key] = []
  @ObservationIgnored var probeQueue: [Key] = []
  @ObservationIgnored var activeProbes = 0
  @ObservationIgnored var activeReads = 0
  @ObservationIgnored var nextReadID = 0
  @ObservationIgnored var readEvents = 0
  @ObservationIgnored var constrainedOrder: [Key] = []
  @ObservationIgnored let sizes: AgentImageSizeCache
  @ObservationIgnored let cache: DecodedImageCache
  @ObservationIgnored let disk: MediaThumbnailDiskCache
  @ObservationIgnored let availability: MediaAvailability
  @ObservationIgnored let loader: Loader?
  @ObservationIgnored let prober: Prober?
  @ObservationIgnored let decoder: Decoder?
  @ObservationIgnored let sleep: Sleep
  @ObservationIgnored let shouldDeferPrefetch: @Sendable () -> Bool
  @ObservationIgnored private let memoryWarning = MemoryWarningObserver()
  @ObservationIgnored private var pathTask: Task<Void, Never>?

  /// `loader`, `decoder` and `prober` stand in for the network and ImageIO in tests.
  init(
    sizes: AgentImageSizeCache = .live,
    loader: Loader? = nil,
    decoder: Decoder? = nil,
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
    prober: Prober? = nil,
    shouldDeferPrefetch: @escaping @Sendable () -> Bool = { false },
    pathUpdates: @escaping @Sendable () -> AsyncStream<NetworkPathMonitor.Snapshot> = { NetworkPathMonitor.shared.updates() }
  ) {
    @Dependency(\.transcriptImageCache) var cache
    @Dependency(\.mediaThumbnailDiskCache) var disk
    @Dependency(\.mediaAvailability) var availability
    self.cache = cache
    self.disk = disk
    self.availability = availability
    self.sizes = sizes
    self.loader = loader
    self.prober = prober
    self.decoder = decoder
    self.sleep = sleep
    self.shouldDeferPrefetch = shouldDeferPrefetch
    self.isNetworkConstrained = shouldDeferPrefetch()
    memoryWarning.start { [weak self] in
      Task { @MainActor in self?.unpinUnseen() }
    }
    self.pathTask = Task { [weak self] in
      var wasConstrained = shouldDeferPrefetch()
      for await snapshot in pathUpdates() {
        guard !Task.isCancelled, let self else { return }
        let snapshotConstrained = !snapshot.isSatisfied
          || NetworkPathMonitor.shouldDeferLargePrefetch(
            snapshot: snapshot,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
          )
        let deferred = snapshotConstrained || self.shouldDeferPrefetch()
        self.setNetworkConstrained(deferred)
        if !deferred, wasConstrained {
          self.retryDeferredOnUnconstrainedPath()
        }
        wasConstrained = deferred
      }
    }
  }

  deinit {
    pathTask?.cancel()
  }

  // MARK: One image

  /// `key`'s box, made at its remembered shape the first time it's asked for.
  func box(_ key: Key) -> Box {
    if let box = boxes.value(forKey: key) { return box }
    let box = Box(key, entry: Entry(size: sizes.size(for: key)))
    boxes.set(box, forKey: key)
    // One in use goes back in as the newest, so each is looked at once.
    for _ in 0..<boxes.count where boxes.count > Self.maxImages {
      guard let oldest = boxes.removeOldest() else { break }
      if oldest.value.isInUse || oldest.key == key { boxes.set(oldest.value, forKey: oldest.key) }
    }
    return box
  }

  /// Every box, for the few things that concern them all.
  var allBoxes: [Box] { boxes.keysOldestFirst.compactMap { boxes.peek($0) } }

  func entry(_ key: Key) -> Entry { box(key).entry }

  func isAllowed(_ key: Key) -> Bool { box(key).isAllowed }

  /// The version of the file its pixels are of, to tell whether an original
  /// read later is still the same picture.
  func entityTag(for key: Key) -> String? {
    boxes.peek(key)?.validators?.entityTag ?? sizes.entityTag(for: key)
  }

  func isVisible(_ sighting: AgentImageSighting) -> Bool { (box(sighting.key).visible[sighting] ?? 0) > 0 }

  /// Whether a read since this sighting appeared has answered for it.
  func isFresh(_ sighting: AgentImageSighting) -> Bool { box(sighting.key).fresh.contains(sighting) }

  /// Whether a full-screen page may show this sighting's pixels: read, and
  /// confirmed for its place.
  func isConfirmed(_ sighting: AgentImageSighting) -> Bool {
    entry(sighting.key).phase == .loaded && isFresh(sighting) && image(sighting.key) != nil
  }

  /// What a phase shows: a preview, nothing, or a card.
  private static func shows(_ phase: Phase) -> Int {
    switch phase {
    case .waiting, .loading, .loaded, .stalled: 0
    case .missing: 1
    case .unavailable: 2
    }
  }

  /// No shape to draw yet, nor a card: out of the layout.
  static func isHeld(_ entry: Entry) -> Bool {
    entry.size == nil && !entry.overdue && shows(entry.phase) == 0
  }

  /// Nothing drawn, whether it's still to come or gone.
  private static func isHidden(_ entry: Entry) -> Bool { isHeld(entry) || entry.phase == .missing }

  /// Stores `entry`, telling the list first when it changes the layout.
  private func set(_ box: Box, _ entry: Entry) {
    let old = box.entry
    guard old != entry else { return }
    let isHidden = Self.isHidden(entry)
    if old.size != entry.size || Self.shows(old.phase) != Self.shows(entry.phase) || Self.isHeld(old) != Self.isHeld(entry) {
      relayout(box.places)
      if !(Self.isHidden(old) && isHidden) { onLayoutChange?(box.key) }
    }
    box.entry = entry
  }

  /// Changes `box`'s entry where it stands: every write goes through `set`, so a layout change
  /// always reaches the list first.
  func mutate(_ box: Box, _ change: (inout Entry) -> Void) {
    var entry = box.entry
    change(&entry)
    set(box, entry)
  }

  /// Settles `box` at `phase`, keeping the shape and deadline it was laid out at: what it shows
  /// is no longer the pixels that were up.
  func settle(_ box: Box, _ phase: Phase) {
    mutate(box) { entry in
      entry.phase = phase
      entry.loadedAt = nil
      entry.rechecking = false
    }
  }

  // MARK: Pixels

  nonisolated static func pixelKey(_ key: Key) -> String { "agent-image:\(key.path)|\(key.server)" }

  func image(_ key: Key) -> UIImage? { pinned.peek(key) ?? cache.image(forKey: Self.pixelKey(key)) }

  func store(_ image: UIImage, _ box: Box) {
    cache.insert(image, forKey: Self.pixelKey(box.key))
    if box.interest > 0 { pin(image, box.key) }
  }

  /// Keeps the pixels of a key on screen out of the cache's reach.
  func pinIfHeld(_ key: Key) {
    if let image = image(key) { pin(image, key) }
  }

  private func pin(_ image: UIImage, _ key: Key) {
    unpin(key)
    pinned.set(image, forKey: key)
    pinnedBytes += DecodedImageCache.pixelBytes(image)
    while pinnedBytes > Self.maxPinnedBytes, pinned.count > 1, let oldest = pinned.removeOldest() {
      pinnedBytes -= DecodedImageCache.pixelBytes(oldest.value)
    }
  }

  func unpin(_ key: Key) {
    guard let image = pinned.remove(key) else { return }
    pinnedBytes -= DecodedImageCache.pixelBytes(image)
  }

  private func unpinUnseen() {
    for key in pinned.keysOldestFirst where (boxes.peek(key)?.interest ?? 0) == 0 { unpin(key) }
  }

  /// The file is gone or unreadable now: its old pixels and shape go too.
  func forget(_ box: Box) {
    cache.remove(forKey: Self.pixelKey(box.key))
    unpin(box.key)
    if let tag = entityTag(for: box.key) {
      let keys = [box.bucket, box.decodedBucket].map { Self.diskKey(box.key, tag: tag, bucket: $0) }
      Task { [disk] in for key in Set(keys) { await disk.remove(key: key) } }
    }
    sizes.remove(for: box.key)
    box.validators = nil
    box.decodedBucket = 0
  }

  nonisolated static func diskKey(_ key: Key, tag: String, bucket: Int) -> String {
    MediaThumbnailDiskCache.cacheKey(source: pixelKey(key), entityTag: tag, bucket: bucket)
  }

#if DEBUG
  /// Every sighting on screen (tests).
  var visible: [AgentImageSighting: Int] {
    allBoxes.reduce(into: [:]) { $0.merge($1.visible) { $1 } }
  }

  /// Lets the cache's copy go, as memory pressure would (tests).
  func evict(_ key: Key) { cache.remove(forKey: Self.pixelKey(key)) }

  func isPinned(_ key: Key) -> Bool { pinned.peek(key) != nil }
  var boxCount: Int { boxes.count }
#endif

  // MARK: Low Data Mode

  /// True when automatic background prefetch for `key` is deferred by Low Data
  /// Mode (or Low Power Mode on an expensive link) and the person hasn't
  /// explicitly tapped to load it yet. Already-loaded images stay visible.
  func isDeferredByNetwork(_ key: Key) -> Bool {
    let box = box(key)
    guard !box.isAllowed, box.entry.phase != .loaded else { return false }
    _ = isNetworkConstrained
    return box.isConstrained || shouldDeferPrefetch()
  }

  private func setNetworkConstrained(_ isConstrained: Bool) {
    guard isNetworkConstrained != isConstrained else { return }
    isNetworkConstrained = isConstrained
    relayoutAll()
  }

  func recordConstrained(_ box: Box, sightings: Set<AgentImageSighting> = []) {
    if !box.isConstrained {
      box.isConstrained = true
      relayout(box.places)
      constrainedOrder.append(box.key)
      while constrainedOrder.count > Self.maximumDeferredKeys {
        guard let evicted = boxes.peek(constrainedOrder.removeFirst()) else { continue }
        evicted.isConstrained = false
        evicted.deferred = []
        relayout(evicted.places)
      }
    }
    box.deferred.formUnion(sightings)
  }

  private func liftConstraint(_ box: Box) {
    if box.isConstrained { box.isConstrained = false }
    constrainedOrder.removeAll { $0 == box.key }
  }

  /// Retries visible/pending deferred image probes and prefetches (bounded by
  /// `maximumConstrainedRetries`) when the network path becomes unconstrained.
  func retryDeferredOnUnconstrainedPath() {
    let stillDeferred = shouldDeferPrefetch()
    setNetworkConstrained(stillDeferred)
    guard !stillDeferred else { return }
    for box in allBoxes where box.isConstrained || !box.deferred.isEmpty {
      let wasConstrained = box.isConstrained
      let pending = box.deferred
      liftConstraint(box)
      box.deferred = []
      guard box.constrainedRetries < Self.maximumConstrainedRetries else { continue }
      box.constrainedRetries += 1
      if wasConstrained, box.entry.phase != .loaded {
        relayout(box.places)
        onLayoutChange?(box.key)
      }
      if box.entry.phase != .loaded { probe(box) }
      askAgain(box, for: pending)
    }
  }

  func allow(_ key: Key) {
    let box = box(key)
    let wasDeferred = isDeferredByNetwork(key)
    if let outside = box.outside {
      box.resolved = outside
      box.outside = nil
    }
    box.isAllowed = true
    liftConstraint(box)
    box.deferred = []
    box.constrainedRetries = 0
    if box.entry.phase != .loaded { box.fresh = [] }
    relayout(box.places)
    if wasDeferred { onLayoutChange?(key) }
  }

  // MARK: Galleries

  /// Each gallery's layout and decided arrangements, by place (a reply's
  /// block), across cell reloads.
  @ObservationIgnored private var galleries = RecencyMap<String, AgentImageGalleryModel>()
  @ObservationIgnored private var dirty: Set<String> = []
  @ObservationIgnored private var isRelayoutScheduled = false
  static let maxGalleries = 2_000

  func gallery(_ place: String) -> AgentImageGalleryModel {
    if let gallery = galleries.value(forKey: place) { return gallery }
    let gallery = AgentImageGalleryModel(place: place, previews: self)
    galleries.set(gallery, forKey: place)
    while galleries.count > Self.maxGalleries { galleries.removeOldest() }
    return gallery
  }

  /// Works out these galleries' layouts again, once for everything that
  /// changed in this turn.
  func relayout(_ places: Set<String>) {
    guard !places.isEmpty else { return }
    dirty.formUnion(places)
    guard !isRelayoutScheduled else { return }
    isRelayoutScheduled = true
    Task { [weak self] in self?.relayoutNow() }
  }

  private func relayoutAll() { relayout(Set(galleries.keysOldestFirst)) }

  private func relayoutNow() {
    isRelayoutScheduled = false
    let places = dirty
    dirty = []
    for place in places { galleries.peek(place)?.relayout() }
  }

  /// Lists whose session is still opening: a gallery that couldn't show at
  /// its first sight waits for the opening to settle, then enters on the
  /// row's growth, rather than changing rows while the list lands.
  @ObservationIgnored private let entranceHolds = NSHashTable<AnyObject>.weakObjects()
  @ObservationIgnored private var publishedEntranceHold = false
  private var entranceHoldsRevision = 0
  var holdsEntrances: Bool {
    let _ = entranceHoldsRevision
    return entranceHolds.allObjects.compactMap { $0 as? AgentImageViewport }.contains {
      $0.imageViewportIsVisible && $0.imageViewportIsSettling
    }
  }

  func holdEntrances(_ holder: AgentImageViewport, _ hold: Bool) {
    guard entranceHolds.contains(holder) != hold else { return }
    if hold { entranceHolds.add(holder) } else { entranceHolds.remove(holder) }
    refreshEntranceHolds()
  }

  /// A holder may settle, become hidden, or disappear without a membership edit.
  func refreshEntranceHolds() {
    let held = holdsEntrances
    guard held != publishedEntranceHold else { return }
    publishedEntranceHold = held
    entranceHoldsRevision += 1
    relayoutAll()
  }

  /// When a tile's pixel fade began, by media ID and arrival, kept here so a
  /// reloaded cell carries on (or shows settled pixels) rather than fading again.
  @ObservationIgnored private var fadeStarts = RecencyMap<String, TimeInterval>()
  @ObservationIgnored private var tilesShown = RecencyMap<String, TimeInterval>()
  private static let maxFades = 2_000

  /// When the tile `mediaID` was first drawn this run (now, the first time).
  func tileFirstShown(_ mediaID: String, now: TimeInterval) -> TimeInterval {
    Self.first(mediaID, in: &tilesShown) { now }
  }

  /// The fade's start for pixels that landed at `loadedAt`: the first frame
  /// that asks, if that's soon after they landed, else their landing.
  func fadeStart(_ mediaID: String, loadedAt: TimeInterval, now: TimeInterval, fresh: TimeInterval, notBefore: TimeInterval = 0) -> TimeInterval {
    Self.first("\(mediaID)|\(loadedAt)", in: &fadeStarts) { now - loadedAt < fresh ? max(now, notBefore) : loadedAt }
  }

  private static func first(_ key: String, in times: inout RecencyMap<String, TimeInterval>, _ make: () -> TimeInterval) -> TimeInterval {
    if let known = times.value(forKey: key) { return known }
    let time = make()
    times.set(time, forKey: key)
    while times.count > maxFades { times.removeOldest() }
    return time
  }

  // MARK: Bentos

  /// One decided arrangement of a gallery's images: their paths in the order
  /// named and the shapes it was laid out for, kept whatever shapes arrive
  /// later (a placeholder's real one, a recheck's), so nothing in it moves.
  nonisolated struct BentoBatch: Equatable, Sendable {
    var paths: [String]
    var aspects: [CGFloat]
    /// When it was decided: its tiles' pixels fade in no sooner, staggered.
    var decidedAt: TimeInterval

    func aspect(of path: String) -> CGFloat? {
      paths.firstIndex(of: path).map { aspects[$0] }
    }
  }

  /// How long a gallery gathers images before deciding their arrangement:
  /// ones named while its block still streams, and ones whose shape is still
  /// to come.
  static let bentoGather = Double(shapeDeadline.components.seconds) + Double(shapeDeadline.components.attoseconds) / 1e18

  /// The batches decided at `place`.
  func bentoBatches(_ place: String) -> [BentoBatch] { gallery(place).batches }

  /// Decides the next batch at `place` from the previews not in one yet
  /// (`pending`, in the order named; `aspect` nil while a shape isn't known):
  /// at once when every one has a shape and the block has stopped naming
  /// images, else once `bentoGather` has passed since there was one to show,
  /// with those that have. Decided, a batch never changes; an image whose
  /// shape comes later, or is named later, makes a batch of its own.
  @discardableResult
  func settleBento(_ place: String, pending: [(key: Key, aspect: CGFloat?)], gathering: Bool, now: TimeInterval) -> [BentoBatch] {
    gallery(place).settle(pending, gathering: gathering, now: now)
  }

  /// When the pixels of a decided batch's `index`th tile may begin to fade
  /// in: the shared stagger (`Motion.staggerStep` apart, within
  /// `Motion.staggerCap`) from when it was decided.
  static func pixelsNotBefore(_ batch: BentoBatch?, index: Int) -> TimeInterval {
    guard let batch else { return 0 }
    return batch.decidedAt + MotionRole.staggerDelay(index: index)
  }

  /// Whether the gallery at `place` has shown something: it keeps it while an
  /// image named later fetches its shape, across cell reloads.
  func isPresented(_ place: String) -> Bool { gallery(place).isPresented }

  func markPresented(_ place: String) { gallery(place).isPresented = true }

  /// Notes for the motion trace (lab runs with `-lab-motion-trace`).
  static func trace(_ name: String, _ values: [String: Any]) {
#if DEBUG
    TranscriptMotionTrace.shared.note(name, values)
#endif
  }
}

nonisolated extension ImageDownsampling {
  static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          isSafeToDecode(source: source) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}
