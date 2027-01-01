import Dependencies
import Foundation
import Observation
import UIKit

/// Where an image a reply embeds (`![alt](source)`) comes from.
nonisolated struct MarkdownImageSource: Equatable, Sendable {
  enum Origin: Equatable, Sendable {
    /// The picture is in the source itself.
    case data
    case web(URL)
    /// On the server, or on a machine paired with it.
    case file(AgentFileReference)
    /// Nothing the app may read: a pairing link, or an address with a password.
    case unreadable
  }

  let text: String
  let origin: Origin
  let server: OpenCodeServer
  let directory: String?
  /// Short whatever the source's length (`OpenCodeClient.markdownImageCacheKey`).
  let key: String

  init(_ text: String, server: OpenCodeServer, directory: String?, file: AgentFileReference? = nil) {
    self.text = text
    self.server = server
    self.directory = directory
    key = OpenCodeClient.markdownImageCacheKey(server: server, directory: directory, source: text)
    if OpenCodeMarkdownBlock.isImageData(text) {
      origin = .data
    } else if let url = Self.webURL(text) {
      origin = RemoteImagePolicy.allows(url) ? .web(url) : .unreadable
    } else {
      origin = (file ?? OpenCodeMarkdownBlock.imageFile(text)).map(Origin.file) ?? .unreadable
    }
  }

  static func webURL(_ text: String) -> URL? {
    guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
    return url
  }

  var file: AgentFileReference? { if case let .file(file) = origin { file } else { nil } }

  /// A file whose folder isn't the session's: its parent folder is listed
  /// first (without starting a server location) before it loads automatically.
  /// A path that can't be placed yet (`~/` with no home) is checked first too.
  var isOutside: Bool {
    guard let file else { return false }
    return file.target(in: directory).map { !AgentImagePlan.isInside($0, directory: directory) } ?? true
  }
}

/// What a Markdown image shows, and how much room it takes.
nonisolated struct MarkdownImageShown: Equatable, Sendable {
  enum Phase: Equatable, Sendable {
    /// No picture yet. It takes room only once its shape is known.
    case pending
    case loaded
    /// Not there, or nothing in it yet: no room at all.
    case missing
    /// There, but nothing the phone draws in place (an SVG, one with too many
    /// pixels to unpack): its card. Nil for one on the web.
    case card(AgentFileReference?)
    /// There, outside the session's folder: its card reads it when tapped.
    case outside(AgentFileReference, isLoading: Bool)
    /// It was tapped to load, and isn't there.
    case notFound(AgentFileReference)
    /// Seen before at this shape, but it can't be read now: a tap tries again.
    case stalled
  }

  var phase = Phase.pending
  /// Display pixels, turned the right way up.
  var size: CGSize?
  var image: UIImage?
  /// When its pixels landed; nil when they were already in memory, so only an
  /// arrival fades in.
  var loadedAt: TimeInterval?
  /// Dark ink on a transparent background, lost on a dark page without a backing.
  var hasDarkInk = false

  /// The shape it holds in the reply; nil when it's a card or takes no room.
  var frame: CGSize? {
    switch phase {
    case .pending, .loaded, .stalled: size
    case .missing, .card, .outside, .notFound: nil
    }
  }

  var isCard: Bool {
    switch phase {
    case .card, .outside, .notFound: true
    case .pending, .loaded, .missing, .stalled: false
    }
  }

  var isShown: Bool { isCard || frame != nil }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.phase == rhs.phase && lhs.size == rhs.size && lhs.image === rhs.image
      && lhs.loadedAt == rhs.loadedAt && lhs.hasDarkInk == rhs.hasDarkInk
  }
}

/// The images replies embed as Markdown: each one's shape, then its pixels,
/// shared by every place that shows it. Only what's on screen or close to it
/// is read (`MediaVisibilityMarker`), a few at a time, what's in view first; a
/// read nobody waits for any more stops. Pixels come from memory, then from
/// the thumbnail kept on disk, and only then from the network. A web image kept
/// on disk isn't fetched again; a file is asked about once in every reply that
/// names it, since agents overwrite renders in place.
///
/// Nothing takes room before it's known to be there: a remembered shape or the
/// server's own answer. What's gone, empty or no picture takes none.
@MainActor
final class MarkdownImageLoader {
  typealias Shown = MarkdownImageShown
  typealias Fetch = @Sendable (
    _ request: URLRequest, _ validators: AgentImageValidators?, _ server: OpenCodeServer?,
    _ onSize: @escaping @Sendable (CGSize) -> Void
  ) async throws -> AgentImageResponse

  /// One image's state. Each has its own, so an answer redraws only the views
  /// showing that image.
  @MainActor
  @Observable
  final class Slot {
    fileprivate(set) var shown: Shown
    fileprivate init(_ shown: Shown) { self.shown = shown }
    nonisolated deinit {}
  }

  /// A view near the screen, and what it needs to answer for its image.
  struct Place {
    var isVisible: Bool
    /// The reply it's in: each new one asks whether the file has changed.
    var occurrence: String
    var availability: MediaAvailability?
    var fallbackPaths: [String] = []
    /// Told before what's shown changes, so the row can move with it.
    var willChange: @MainActor (_ from: Shown, _ to: Shown) -> Void = { _, _ in }
  }

  nonisolated static let maxBytes = 25 * 1024 * 1024
  nonisolated static let concurrentReads = 3
  nonisolated static let bucket = ImageDownsampling.markdownThumbnailLongEdge
  static let maxEntries = 4_096
  static let maxOccurrences = 64
  /// A view gone this long lets go of its image's read and pixels: a cell
  /// reused in the middle of a scroll keeps them.
  static let releaseDelay: Duration = .milliseconds(500)
  /// Waits before another try after no answer, while it's on screen.
  static let retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]

  private struct Run {
    var id: UUID
    var task: Task<Void, Never>
  }

  private enum Work {
    case idle
    /// In memory and on disk, or decoding a `data:` source.
    case looking(Run)
    case queued
    case reading(Run)

    var run: Run? {
      switch self {
      case let .looking(run), let .reading(run): run
      case .idle, .queued: nil
      }
    }
  }

  private final class Entry {
    var source: MarkdownImageSource
    let slot: Slot
    var places: [UUID: Place] = [:]
    var order: UInt64 = 0
    var work = Work.idle
    var retry: Task<Void, Never>?
    var attempts = 0
    var release: Task<Void, Never>?
    var knowsInk = false
    /// Someone tapped to load it (e.g. while deferred by Low Data Mode).
    var isAllowed = false
    /// An outside-project file confirmed present by its folder's listing.
    var isListed = false
    /// Where a bare name was found, or the outside file the tap was for.
    var resolved: AgentFileReference?
    /// The replies a read has answered for.
    var confirmed: Set<String> = []
    /// Its place in `MediaAvailability`, which says when a file that wasn't
    /// there may be, and whether one outside the folder is.
    let watch = UUID()
    weak var watched: MediaAvailability?
    var isObserved = false
    nonisolated deinit {}

    init(_ source: MarkdownImageSource, shown: Shown) {
      self.source = source
      slot = Slot(shown)
    }

    var isVisible: Bool { places.values.contains(where: \.isVisible) }
    var place: Place? { places.values.first(where: \.isVisible) ?? places.values.first }
    /// The file its pixels are read from.
    var file: AgentFileReference? { resolved ?? source.file }
    var waitsForListing: Bool { source.isOutside && !isListed && !isAllowed }
  }

  private let cache: DecodedImageCache
  private let disk: MediaThumbnailDiskCache
  private let sizes: AgentImageSizeCache
  private let fetch: Fetch
  private let sleep: @Sendable (Duration) async throws -> Void
  private var entries = RecencyMap<String, Entry>()
  private var tokens: [UUID: String] = [:]
  private var queue: Set<String> = []
  private var nextOrder: UInt64 = 0
  /// Reads under way, ones given up on included until they've ended.
  private(set) var activeReads = 0

  nonisolated init(
    cache: DecodedImageCache,
    disk: MediaThumbnailDiskCache = .disabled,
    sizes: AgentImageSizeCache = .inMemory,
    fetch: @escaping Fetch,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    pathUpdates: (@Sendable () -> AsyncStream<NetworkPathMonitor.Snapshot>)? = nil
  ) {
    self.cache = cache
    self.disk = disk
    self.sizes = sizes
    self.fetch = fetch
    self.sleep = sleep
    guard let pathUpdates else { return }
    Task { @MainActor [weak self] in
      var previous: NetworkPathMonitor.Snapshot?
      for await snapshot in pathUpdates() {
        guard let self else { return }
        if let previous, previous != snapshot { networkChanged() }
        previous = snapshot
      }
    }
  }

  nonisolated deinit {}

  /// The app's loader, for views to read without a dependency of their own.
  static var current: MarkdownImageLoader {
    @Dependency(\.markdownImageLoader) var loader
    return loader
  }

  // MARK: Reading (memory only)

  /// `source`'s state for a view body to read; asks nothing (`show` does).
  func slot(for source: MarkdownImageSource) -> Slot { entry(source).slot }

  /// Pixels already in memory, for a view's first frame.
  func cachedImage(_ source: MarkdownImageSource) -> UIImage? { cache.image(forKey: Self.pixelKey(source.key)) }

  /// Where a bare name's file was found, once it has been.
  func resolvedFile(for source: MarkdownImageSource) -> AgentFileReference? {
    entries.peek(source.key)?.resolved ?? source.file
  }

  nonisolated static func pixelKey(_ key: String) -> String { "markdown:" + key }

  private func entry(_ source: MarkdownImageSource) -> Entry {
    if let entry = entries.value(forKey: source.key) {
      if entry.source != source { entry.source = source }
      return entry
    }
    let entry = Entry(source, shown: remembered(source))
    entries.set(entry, forKey: source.key)
    // One in use goes back in as the newest, so each is looked at once.
    for _ in 0..<entries.count where entries.count > Self.maxEntries {
      guard let oldest = entries.removeOldest() else { break }
      if !oldest.value.places.isEmpty || oldest.key == source.key { entries.set(oldest.value, forKey: oldest.key) }
    }
    return entry
  }

  /// Its shape from before, so its first frame already has its place. One that
  /// waits for a tap has none: a card comes first.
  private func remembered(_ source: MarkdownImageSource) -> Shown {
    let key = Self.pixelKey(source.key)
    return Shown(size: sizes.shape(forRawKey: key)?.size ?? cache.headerSize(forKey: key))
  }

  // MARK: On screen

  /// The view `token` shows `source` on screen or close to it, until `leave`.
  func show(_ source: MarkdownImageSource, at token: UUID, _ place: Place) {
    if let old = tokens[token], old != source.key { leave(token) }
    let entry = entry(source)
    tokens[token] = source.key
    entry.places[token] = place
    entry.release?.cancel()
    entry.release = nil
    nextOrder += 1
    entry.order = nextOrder
    if entry.slot.shown.image == nil, let image = cachedImage(source), entry.slot.shown.size != nil {
      put(entry) {
        $0.phase = .loaded
        $0.image = image
        $0.loadedAt = nil
      }
      if !entry.knowsInk { judgeInk(of: image, for: entry) }
    }
    follow(entry)
    ask(entry)
  }

  /// The viewer put these pixels in memory: nobody has looked at their ink yet.
  private func judgeInk(of image: UIImage, for entry: Entry) {
    entry.knowsInk = true
    Task { [weak self] in
      let isDark = await Self.hasDarkInk(image)
      self?.put(entry) { $0.hasDarkInk = isDark }
    }
  }

  @concurrent
  private nonisolated static func hasDarkInk(_ image: UIImage) async -> Bool { ImageDownsampling.hasDarkTransparentInk(image) }

  func leave(_ token: UUID) {
    guard let key = tokens.removeValue(forKey: token), let entry = entries.peek(key) else { return }
    entry.places[token] = nil
    guard entry.places.isEmpty else { return follow(entry) }
    entry.release = Task { [weak self, sleep] in
      do { try await sleep(Self.releaseDelay) } catch { return }
      self?.release(key)
    }
  }

  private func release(_ key: String) {
    guard let entry = entries.peek(key), entry.places.isEmpty else { return }
    entry.release = nil
    stop(entry)
    entry.retry?.cancel()
    entry.retry = nil
    unwatch(entry)
    // Only the shared cache keeps pixels nobody sees; the shape stays.
    if entry.slot.shown.image != nil { put(entry) { $0.image = nil } }
  }

  private func stop(_ entry: Entry) {
    queue.remove(entry.source.key)
    entry.work.run?.task.cancel()
    entry.work = .idle
  }

  /// The tap on a card for a file outside the session's folder.
  func allowOutside(_ source: MarkdownImageSource) {
    let entry = entry(source)
    guard case let .outside(file, _) = entry.slot.shown.phase else { return }
    entry.isAllowed = true
    entry.resolved = file
    entry.attempts = 0
    // The card stays under the finger until the picture's shape is known.
    put(entry) { $0.phase = .outside(file, isLoading: true) }
    ask(entry)
  }

  /// Try Again on one that couldn't be read.
  func retry(_ source: MarkdownImageSource) {
    let entry = entry(source)
    entry.attempts = 0
    entry.retry?.cancel()
    entry.retry = nil
    put(entry) { if $0.phase == .stalled { $0.phase = .pending } }
    ask(entry)
  }

  /// Something may have changed what's there (a run settled, the app came
  /// back): web images that weren't are fetched again the next time they're
  /// near the screen. Files hear of it through `MediaAvailability`.
  func recheckMissing(serverID: String) {
    for key in entries.keysOldestFirst {
      guard let entry = entries.peek(key), entry.source.server.persistenceID == serverID,
            case .web = entry.source.origin, entry.slot.shown.phase == .missing else { continue }
      entry.attempts = 0
      put(entry) { $0.phase = .pending }
      ask(entry)
    }
  }

  private func networkChanged() {
    for key in Set(tokens.values) {
      guard let entry = entries.peek(key), entry.retry != nil || entry.attempts > 0 else { continue }
      entry.attempts = 0
      entry.retry?.cancel()
      entry.retry = nil
      ask(entry)
    }
  }

  // MARK: Asking

  /// Whether reading would bring anything: its pixels, or word that they're
  /// still the file's.
  private func needsRead(_ entry: Entry) -> Bool {
    guard entry.source.origin != .unreadable, !entry.waitsForListing else { return false }
    // Another reply names the file: the agent may have written it since.
    let isNamedAgain = entry.source.file != nil && !entry.places.values.allSatisfy { entry.confirmed.contains($0.occurrence) }
    switch entry.slot.shown.phase {
    case .notFound: return false
    case let .outside(_, isLoading): return isLoading
    case .pending, .stalled: return true
    case .missing, .card: return isNamedAgain
    case .loaded: return entry.slot.shown.image == nil || isNamedAgain
    }
  }

  private func ask(_ entry: Entry) {
    guard !entry.places.isEmpty, case .idle = entry.work, entry.retry == nil else { return }
    if entry.source.origin == .unreadable {
      return put(entry) { $0 = Shown(phase: .missing) }
    }
    guard needsRead(entry) else { return }
    // Back on screen after giving up: it gets its tries again.
    if entry.attempts > Self.retryDelays.count { entry.attempts = 0 }
    // Every place that waits now is answered by this read.
    look(entry)
  }

  private struct Look: Sendable {
    var size: CGSize?
    var tag: String?
    var picture: Picture?
  }

  fileprivate nonisolated struct Picture: Sendable {
    var image: UIImage
    var hasDarkInk: Bool
  }

  /// What the phone already has: the shape, and the thumbnail kept on disk.
  /// Never behind the network's queue, so scrolling back never waits on it.
  private func look(_ entry: Entry) {
    let source = entry.source, id = UUID(), needsPixels = entry.slot.shown.image == nil
    let sizes = sizes, disk = disk, limiter = cache.decodeLimiter
    let task = Task { [weak self] in
      await sizes.waitUntilReady()
      let known = sizes.shape(forRawKey: Self.pixelKey(source.key))
      var look = Look(size: known?.size, tag: known?.entityTag)
      if case .data = source.origin {
        let answer = await Self.decode(source, limiter: limiter)
        self?.looked(source.key, id: id, look, decoded: answer)
        return
      }
      if needsPixels, let key = Self.diskKey(source, tag: known?.entityTag), known != nil {
        look.picture = await Self.thumbnail(key, in: disk, limiter: limiter)
      }
      self?.looked(source.key, id: id, look, decoded: nil)
    }
    entry.work = .looking(Run(id: id, task: task))
  }

  /// A file with no tag has no name on disk: nothing would tell its old
  /// picture from the one written over it.
  private nonisolated static func diskKey(_ source: MarkdownImageSource, tag: String?) -> String? {
    if tag == nil, source.file != nil { return nil }
    return MediaThumbnailDiskCache.cacheKey(source: pixelKey(source.key), entityTag: tag, bucket: bucket)
  }

  @concurrent
  private nonisolated static func thumbnail(
    _ key: String, in disk: MediaThumbnailDiskCache, limiter: ThumbnailDecodeLimiter
  ) async -> Picture? {
    guard await limiter.acquire() else { return nil }
    defer { limiter.release() }
    guard let image = await disk.load(key: key) else { return nil }
    return Picture(image: image, hasDarkInk: ImageDownsampling.hasDarkTransparentInk(image))
  }

  private func looked(_ key: String, id: UUID, _ look: Look, decoded: Answer?) {
    guard let entry = entries.peek(key), entry.work.run?.id == id else { return }
    entry.work = .idle
    if let decoded { return finish(entry, decoded, sent: nil) }
    if let picture = look.picture {
      keep(entry, picture, size: look.size ?? picture.image.size)
      // A web address keeps its picture; a file may have been written again.
      if case .web = entry.source.origin { return confirm(entry) }
    } else if entry.slot.shown.size == nil, let size = look.size {
      put(entry) { $0.size = size }
    }
    entry.work = .queued
    queue.insert(key)
    pump()
  }

  // MARK: The network

  private func pump() {
    while activeReads < Self.concurrentReads, let entry = next() {
      queue.remove(entry.source.key)
      entry.work = .idle
      read(entry)
    }
  }

  /// On screen before near it, then the latest to appear.
  private func next() -> Entry? {
    queue.compactMap { entries.peek($0) }.max {
      ($0.isVisible ? 1 : 0, $0.order) < ($1.isVisible ? 1 : 0, $1.order)
    }
  }

  private func read(_ entry: Entry) {
    let source = entry.source, key = source.key, id = UUID(), file = entry.file, place = entry.place
    let shown = entry.slot.shown
    // Only pixels on hand can be told they still stand.
    let tag = shown.image == nil ? nil : sizes.shape(forRawKey: Self.pixelKey(key))?.entityTag
    let isResolved = entry.resolved != nil, isAllowed = entry.isAllowed
    let fetch = fetch, limiter = cache.decodeLimiter
    let onSize: @Sendable (CGSize) -> Void = { [weak self] size in
      Task { @MainActor [weak self] in self?.sized(key, id: id, size) }
    }
    activeReads += 1
    let task = Task { [weak self] in
      let answer = await Self.read(
        source, file: file, tag: tag, isAllowed: isAllowed, availability: place?.availability, fetch: fetch, limiter: limiter,
        onSize: onSize
      )
      // Its place is free before a search for a bare name, which can be slow.
      self?.readEnded()
      var found: AgentFileReference?
      var outside: AgentFileReference?
      var isMissing = false
      if answer == .missing, !isResolved, let file, file.isRelativeForFallback, let availability = place?.availability {
        // Not where the reply says: looked for where the tools used it, then
        // by name.
        switch await availability.resolve(file, server: source.server, directory: source.directory, fallbackPaths: place?.fallbackPaths ?? []) {
        case let .found(media) where media.reference.path != file.path,
             let .deferredOutside(media) where media.reference.path != file.path: found = media.reference
        case let .deferredConstrained(media?) where media.reference.path != file.path: outside = media.reference
        case .transient, .pending: isMissing = false
        default: isMissing = true
        }
        if found == nil, outside == nil, !isMissing {
          self?.ended(key, id: id, .failed, sent: tag)
          return
        }
      }
      if found != nil || outside != nil {
        self?.moved(key, id: id, to: found, outside: outside)
      } else {
        self?.ended(key, id: id, answer, sent: tag)
      }
    }
    entry.work = .reading(Run(id: id, task: task))
  }

  /// Its header arrived, so it's there and this is its shape. One that may be
  /// too large to unpack waits for its format to be known.
  private func sized(_ key: String, id: UUID, _ size: CGSize) {
    guard let entry = entries.peek(key), entry.work.run?.id == id,
          Double(size.width) * Double(size.height) <= ImageDownsampling.maxWholeRasterPixels,
          entry.slot.shown.image == nil else { return }
    put(entry) {
      if $0.phase != .loaded { $0.phase = .pending }
      $0.size = size
    }
  }

  private func readEnded() {
    activeReads -= 1
    pump()
  }

  private func takeRun(_ key: String, id: UUID) -> Entry? {
    guard let entry = entries.peek(key), entry.work.run?.id == id else { return nil }
    entry.work = .idle
    return entry
  }

  private func ended(_ key: String, id: UUID, _ answer: Answer, sent tag: String?) {
    guard let entry = takeRun(key, id: id) else { return }
    finish(entry, answer, sent: tag)
  }

  /// A bare name's file is somewhere else: it's read there, or waits for a tap.
  private func moved(_ key: String, id: UUID, to found: AgentFileReference?, outside: AgentFileReference?) {
    guard let entry = takeRun(key, id: id) else { return }
    if let found {
      entry.resolved = found
      ask(entry)
    } else if let outside {
      put(entry) { $0 = Shown(phase: .outside(outside, isLoading: false)) }
    }
  }

  // MARK: Answers

  private func finish(_ entry: Entry, _ answer: Answer, sent tag: String?) {
    let key = Self.pixelKey(entry.source.key)
    switch answer {
    case let .picture(picture, size, validators, data, copy, readAt):
      let newTag = validators.entityTag
      sizes.store(shape: MediaShape(size: size, entityTag: newTag), forRawKey: key)
      if let diskKey = Self.diskKey(entry.source, tag: newTag), entry.source.origin != .data {
        Task { [disk] in await disk.store(picture.image, key: diskKey) }
      }
      if let copy {
        let stored = AgentFileLoader.Validators(entityTag: validators.entityTag, lastModified: validators.lastModified)
        let maxBytes = Int64(Self.maxBytes)
        Task.detached(priority: .utility) {
          AgentFileLoader.store(data, at: copy, validators: stored, maxBytes: maxBytes, readAt: readAt)
        }
      }
      keep(entry, picture, size: size)
      record(entry) { file in
        .found(ResolvedMedia(reference: file, kind: .image, pixelSize: size, byteCount: Int64(data.count), entityTag: newTag))
      }
      confirm(entry)
    case .unchanged:
      confirm(entry)
    case .missing:
      noteAnswer(entry)
      forget(entry, sent: tag)
      // Someone asked for this one: it doesn't vanish under their finger.
      put(entry) { $0 = Shown(phase: entry.isAllowed ? entry.file.map(Shown.Phase.notFound) ?? .missing : .missing) }
      record(entry) { _ in .missing(generation: 0) }
      follow(entry)
    case let .unready(newTag):
      noteAnswer(entry)
      forget(entry, sent: tag)
      // Its card's viewer says what's wrong with one that was asked for.
      put(entry) { $0 = Shown(phase: entry.isAllowed ? .card(entry.file) : .missing) }
      record(entry) { _ in .unready(tag: newTag, generation: 0) }
      follow(entry)
    case .card:
      noteAnswer(entry)
      forget(entry, sent: tag)
      put(entry) { $0 = Shown(phase: .card(entry.file)) }
    case .constrained:
      if let file = entry.file, !entry.isAllowed, entry.slot.shown.image == nil {
        put(entry) { $0 = Shown(phase: .outside(file, isLoading: false)) }
      } else {
        failed(entry)
      }
    case .failed:
      failed(entry)
    }
  }

  /// Its pixels are the file's now.
  private func confirm(_ entry: Entry) {
    noteAnswer(entry)
    unwatch(entry)
  }

  private func noteAnswer(_ entry: Entry) {
    entry.attempts = 0
    if entry.confirmed.count > Self.maxOccurrences { entry.confirmed = [] }
    entry.confirmed.formUnion(entry.places.values.map(\.occurrence))
  }

  private func keep(_ entry: Entry, _ picture: Picture, size: CGSize) {
    let key = Self.pixelKey(entry.source.key)
    cache.insertHeaderSize(size, forKey: key)
    cache.insert(picture.image, forKey: key)
    entry.knowsInk = true
    put(entry) {
      // Pixels taking the place of others don't fade.
      $0.loadedAt = $0.image == nil ? Date.timeIntervalSinceReferenceDate : $0.loadedAt
      $0.phase = .loaded
      $0.size = size
      $0.hasDarkInk = picture.hasDarkInk
      $0.image = entry.places.isEmpty ? nil : picture.image
    }
  }

  /// Its shape must not hold a place for it again.
  private func forget(_ entry: Entry, sent tag: String?) {
    let key = Self.pixelKey(entry.source.key)
    let old = Self.diskKey(entry.source, tag: tag ?? sizes.shape(forRawKey: key)?.entityTag)
    cache.remove(forKey: key)
    cache.removeHeaderSize(forKey: key)
    sizes.remove(forRawKey: key)
    if let old, entry.source.origin != .data { Task { [disk] in await disk.remove(key: old) } }
  }

  /// No answer says nothing about the image: what's shown stays, and what
  /// was never seen still isn't.
  private func failed(_ entry: Entry) {
    if case let .outside(file, _) = entry.slot.shown.phase {
      entry.isAllowed = false
      return put(entry) { $0.phase = .outside(file, isLoading: false) }
    }
    if entry.slot.shown.image == nil, entry.slot.shown.size != nil { put(entry) { $0.phase = .stalled } }
    let attempt = entry.attempts
    entry.attempts += 1
    guard attempt < Self.retryDelays.count, !entry.places.isEmpty else { return }
    let key = entry.source.key
    entry.retry = Task { [weak self, sleep] in
      do { try await sleep(Self.retryDelays[attempt]) } catch { return }
      guard let self, let entry = entries.peek(key) else { return }
      entry.retry = nil
      ask(entry)
    }
  }

  // MARK: Whether files are there

  private func record(_ entry: Entry, _ state: (AgentFileReference) -> MediaState) {
    guard let availability = entry.place?.availability, let file = entry.source.file else { return }
    availability.record(state(entry.file ?? file), for: file, server: entry.source.server, directory: entry.source.directory)
  }

  /// Asks `MediaAvailability` about a file outside the folder, and to say when
  /// one that wasn't there may be. A file that's there needs neither.
  private func follow(_ entry: Entry) {
    guard let file = entry.source.file, let place = entry.place else { return }
    let isGone = entry.slot.shown.phase == .missing
    guard entry.waitsForListing || isGone else { return }
    guard let availability = place.availability else {
      // On a standalone page with no availability tracker, load directly.
      if entry.waitsForListing { entry.isListed = true }
      return
    }
    entry.watched = availability
    availability.watch(
      file, server: entry.source.server, directory: entry.source.directory, fallbackPaths: place.fallbackPaths,
      isVisible: entry.isVisible, token: entry.watch
    )
    observe(entry, availability)
  }

  private func unwatch(_ entry: Entry) {
    entry.watched?.unwatch(token: entry.watch)
    entry.watched = nil
  }

  private func observe(_ entry: Entry, _ availability: MediaAvailability) {
    guard let file = entry.source.file else { return }
    let key = entry.source.key
    let slot = availability.slot(for: file, server: entry.source.server, directory: entry.source.directory)
    let state: MediaState
    if entry.isObserved {
      state = slot.state
    } else {
      entry.isObserved = true
      state = withObservationTracking { slot.state } onChange: { [weak self] in
        // It changes after this: read on a turn of its own.
        Task { @MainActor in self?.availabilityChanged(key) }
      }
    }
    apply(state, to: entry)
  }

  private func availabilityChanged(_ key: String) {
    guard let entry = entries.peek(key) else { return }
    entry.isObserved = false
    guard let availability = entry.watched, !entry.places.isEmpty else { return }
    observe(entry, availability)
  }

  private func apply(_ state: MediaState, to entry: Entry) {
    if entry.waitsForListing {
      switch state {
      case let .found(media), let .deferredOutside(media):
        entry.isListed = true
        entry.resolved = media.reference == entry.source.file ? nil : media.reference
        if case .outside = entry.slot.shown.phase { put(entry) { $0.phase = .pending } }
        ask(entry)
      case let .deferredConstrained(media):
        guard let file = media?.reference ?? entry.source.file else { return }
        put(entry) { $0 = Shown(phase: .outside(file, isLoading: false)) }
      case .missing, .unready:
        forget(entry, sent: nil)
        put(entry) { $0 = Shown(phase: .missing) }
      case .pending, .transient: break
      }
      return
    }
    guard entry.slot.shown.phase == .missing else { return }
    switch state {
    case let .found(media), let .deferredOutside(media):
      entry.isListed = true
      entry.resolved = media.reference == entry.source.file ? nil : media.reference
      entry.confirmed = []
      put(entry) { $0 = Shown() }
      ask(entry)
    case let .deferredConstrained(media?):
      put(entry) { $0 = Shown(phase: .outside(media.reference, isLoading: false)) }
    case .pending, .missing, .unready, .transient, .deferredConstrained(nil): break
    }
  }

  // MARK: Publishing

  private func put(_ entry: Entry, _ change: (inout Shown) -> Void) {
    let old = entry.slot.shown
    var new = old
    change(&new)
    guard new != old else { return }
    if old.frame != new.frame || old.isCard != new.isCard {
      for place in entry.places.values { place.willChange(old, new) }
    }
    entry.slot.shown = new
  }

#if DEBUG
  var entryCount: Int { entries.count }
  var waitingReads: Int { queue.count }
#endif
}

// MARK: - One read

private extension MarkdownImageLoader {
  nonisolated enum Answer: Equatable, Sendable {
    case picture(Picture, size: CGSize, validators: AgentImageValidators, data: Data, copy: URL?, readAt: Date)
    /// The pixels on hand are still the file's.
    case unchanged
    case missing
    /// Empty, or cut short while it's written.
    case unready(tag: String?)
    /// There, but nothing to draw in place.
    case card
    case constrained
    case failed

    static func == (lhs: Self, rhs: Self) -> Bool {
      switch (lhs, rhs) {
      case (.unchanged, .unchanged), (.missing, .missing), (.card, .card), (.constrained, .constrained), (.failed, .failed): true
      case let (.unready(a), .unready(b)): a == b
      case let (.picture(a, _, _, _, _, _), .picture(b, _, _, _, _, _)): a.image === b.image
      default: false
      }
    }
  }

  @concurrent
  nonisolated static func read(
    _ source: MarkdownImageSource, file: AgentFileReference?, tag: String?, isAllowed: Bool = false, availability: MediaAvailability?,
    fetch: Fetch, limiter: ThumbnailDecodeLimiter, onSize: @escaping @Sendable (CGSize) -> Void
  ) async -> Answer {
    let readAt = Date()
    var request: URLRequest?
    var fallbackRequest: URLRequest?
    var server: OpenCodeServer?
    var target: AgentFileReference.Target?
    switch source.origin {
    case let .web(url):
      request = URLRequest(url: url)
      request?.setValue("image/*", forHTTPHeaderField: "Accept")
    case .file:
      guard let file else { return .missing }
      if file.isVectorImage { return await presence(of: file, source, availability) }
      target = file.target(in: source.directory)
      if target == nil {
        target = file.target(in: source.directory, home: await availability?.cachedHome(for: source.server))
      }
      if let target, let pair = await AgentFileLoader.readRequests(for: target, in: source.directory, server: source.server) {
        request = pair.primary
        fallbackRequest = pair.fallback
      }
      server = source.server
    case .data, .unreadable: return .missing
    }
    guard var request else { return .card }
    request.timeoutInterval = 20
    request.allowsConstrainedNetworkAccess = isAllowed || source.file == nil
    let sent = tag.map { AgentImageValidators(entityTag: $0) }
    do {
      let response: AgentImageResponse
      do {
        response = try await fetch(request, sent, server, onSize)
      } catch AgentImageDownload.Failure.notFound {
        guard var direct = fallbackRequest else { throw AgentImageDownload.Failure.notFound }
        direct.timeoutInterval = 20
        direct.allowsConstrainedNetworkAccess = isAllowed
        response = try await fetch(direct, sent, server, onSize)
      }
      guard case let .file(data, validators) = response else { return .unchanged }
      let copy = target.map { target in
        AgentFileLoader.cacheURL(server: source.server, absolutePath: target.absolutePath, name: file?.name ?? target.relativePath)
      }
      return await decode(
        data, validators: validators, name: file?.name ?? request.url?.lastPathComponent, copy: copy, readAt: readAt, limiter: limiter
      )
    } catch let failure as AgentImageDownload.Failure {
      switch failure {
      case .notFound, .notImage: return .missing
      case .empty: return .unready(tag: nil)
      case .tooLarge: return .card
      case .constrained: return .constrained
      case .failed: return .failed
      }
    } catch {
      return .failed
    }
  }

  /// A drawing the phone can't turn into pixels only has to be there.
  nonisolated static func presence(
    of file: AgentFileReference, _ source: MarkdownImageSource, _ availability: MediaAvailability?
  ) async -> Answer {
    guard let availability else { return .card }
    switch await availability.resolve(file, server: source.server, directory: source.directory) {
    case .found, .deferredOutside, .deferredConstrained: return .card
    case .missing: return .missing
    case let .unready(tag, _): return .unready(tag: tag)
    case .pending, .transient: return .failed
    }
  }

  @concurrent
  nonisolated static func decode(_ source: MarkdownImageSource, limiter: ThumbnailDecodeLimiter) async -> Answer {
    guard let data = OpenCodeClient.markdownImageData(source.text) else { return .missing }
    return await decode(data, validators: .init(), name: nil, copy: nil, readAt: Date(), limiter: limiter)
  }

  @concurrent
  nonisolated static func decode(
    _ data: Data, validators: AgentImageValidators, name: String?, copy: URL?, readAt: Date, limiter: ThumbnailDecodeLimiter
  ) async -> Answer {
    guard let size = ImageDownsampling.displayPixelSize(of: data) else {
      return isDrawing(data, name: name) ? .card : .unready(tag: validators.entityTag)
    }
    guard ImageDownsampling.isSafeToDecode(data: data) else { return .card }
    guard await limiter.acquire() else { return .failed }
    defer { limiter.release() }
    guard !Task.isCancelled else { return .failed }
    guard let image = ImageDownsampling.thumbnail(data, maxLongEdge: bucket) else { return .unready(tag: validators.entityTag) }
    let picture = Picture(image: image, hasDarkInk: ImageDownsampling.hasDarkTransparentInk(image))
    return .picture(picture, size: size, validators: validators, data: data, copy: copy, readAt: readAt)
  }

  /// An SVG, by its name or its first tag.
  nonisolated static func isDrawing(_ data: Data, name: String?) -> Bool {
    if let name, ["svg", "svgz"].contains(AttachmentFileType.fileExtension(name)) { return true }
    let head = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
    return head.contains("<svg")
  }
}

// MARK: - Dependency

nonisolated extension MarkdownImageLoader: DependencyKey {
  static let liveValue: MarkdownImageLoader = {
    @Dependency(\.transcriptImageCache) var cache
    @Dependency(\.mediaThumbnailDiskCache) var disk
    return MarkdownImageLoader(
      cache: cache, disk: disk, sizes: .live,
      fetch: { request, validators, server, onSize in
        try await AgentImageDownload.load(
          request, validators: validators, maxBytes: maxBytes, isExternal: server == nil, server: server, onSize: onSize
        )
      },
      pathUpdates: { NetworkPathMonitor.shared.updates() }
    )
  }()

  /// Inert: no image is ever answered for.
  static var testValue: MarkdownImageLoader {
    MarkdownImageLoader(cache: DecodedImageCache(), fetch: { _, _, _, _ in throw AgentImageDownload.Failure.failed })
  }
}

nonisolated extension DependencyValues {
  var markdownImageLoader: MarkdownImageLoader {
    get { self[MarkdownImageLoader.self] }
    set { self[MarkdownImageLoader.self] = newValue }
  }
}
