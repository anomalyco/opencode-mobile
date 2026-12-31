import Dependencies
import Foundation
import Observation
import SwiftUI

/// A file as it was found: where it really is, and what its first bytes say.
nonisolated struct ResolvedMedia: Equatable, Sendable {
  /// The file found: `out/demo.mp4` for a reply's `demo.mp4`.
  var reference: AgentFileReference
  var kind: AgentFileReference.Kind
  /// As shown, turned the right way up. Nil until something reads it.
  var pixelSize: CGSize?
  var duration: Double?
  /// False for a video the phone can't open; nil when AVFoundation must say.
  var isPlayable: Bool?
  var byteCount: Int64?
  var supportsRanges: Bool?
  var entityTag: String?
  var lastModified: String?
  var mime: String?
  /// Too many pixels to unpack safely: a file card, not a picture.
  var isOverDecodeLimit: Bool = false
}

/// Whether a file is there. Only `found` and the two `deferred` states say it
/// is; only `missing` and `unready` hide it.
nonisolated enum MediaState: Equatable, Sendable {
  /// No answer yet.
  case pending
  case found(ResolvedMedia)
  /// The server said so. Looked for again in a later `generation`.
  case missing(generation: Int)
  /// There, with nothing to show yet: empty, or cut short while it's written.
  case unready(tag: String?, generation: Int)
  /// Couldn't ask. Says nothing about the file, so it never hides one.
  case transient(attempt: Int)
  /// There, outside the session's folder, confirmed by its folder's listing
  /// without booting a server location. Images and videos load automatically
  /// unless deferred by Low Data Mode.
  case deferredOutside(ResolvedMedia)
  /// Low Data Mode: it may be known to be there, but its pixels wait for a tap.
  case deferredConstrained(ResolvedMedia?)

  /// The file, when it's known to be there.
  var media: ResolvedMedia? {
    switch self {
    case let .found(media), let .deferredOutside(media): media
    case let .deferredConstrained(media): media
    case .pending, .missing, .unready, .transient: nil
    }
  }

  var isMissing: Bool {
    switch self {
    case .missing, .unready: true
    default: false
    }
  }
}

/// The one record of which files a session names are there. Every surface that
/// shows one reads it here, so none asks twice or shows a file another hides.
///
/// Answers come from small reads (`MediaChecker`), at most
/// `concurrentReads` at a time: what's on screen first, newest first, and
/// nothing for what has scrolled away. A file that's there is asked about once
/// a run. One that isn't is asked about again only when something may have
/// written it (`bumpGeneration`) and a view still wants it.
@MainActor
final class MediaAvailability {
  /// The same key a file's pixels and shape are kept under.
  typealias Key = AgentImagePreviews.Key

  /// One file's state. Each has its own, so an answer redraws only the views
  /// that show that file.
  @MainActor
  @Observable
  final class Slot {
    fileprivate(set) var state: MediaState
    fileprivate init(_ state: MediaState) { self.state = state }
    nonisolated deinit {}
  }

  static let concurrentReads = 6
  static let maxSlots = 4_096
  /// Waits before asking again after no answer, while it's on screen.
  static let retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]
  /// Waits before looking again at a file that's still being written.
  static let unreadyDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15)]
  /// Searches in a row that found nothing before searching stops for this
  /// generation: each walks the whole project on the server.
  static let maxFindMisses = 24

  private nonisolated struct Context: Sendable {
    var reference: AgentFileReference
    var server: OpenCodeServer
    var directory: String?
    var fallbackPaths: [String]
    var target: AgentFileReference.Target? { reference.target(in: directory) }
  }

  private nonisolated struct Scope: Hashable, Sendable {
    var server: String
    var directory: String?
  }

  /// Which question is next for a file.
  private nonisolated enum Stage: Sendable {
    /// Is it where the reply says?
    case direct
    /// It isn't: does one file in the project have this name?
    case find
    /// One does: read it.
    case verify(AgentFileReference.Target)
  }

  private nonisolated struct Run: Sendable {
    var id: UUID
    var task: Task<Void, Never>
  }

  private final class Entry {
    let key: Key
    let slot: Slot
    /// The latest answer; `slot` has it from the next turn on.
    var state: MediaState
    var context: Context?
    /// Whether each view that wants it is on screen, not just near it.
    var watchers: [UUID: Bool] = [:]
    var waiters: [UUID: CheckedContinuation<MediaState, Never>] = [:]
    var stage = Stage.direct
    var isQueued = false
    var order: UInt64 = 0
    var run: Run?
    var timer: Task<Void, Never>?
    /// Its wait ended while it was off screen: it goes when it's back.
    var isDue = false
    var attempts = 0
    var rechecks = 0
    /// The generation the sign-in was refused in: asking again can't help until the next.
    var refusedAt: Int?
    /// A tool just wrote this path: the answer no longer stands.
    var isStale = false
    /// A caller just got a 404 for the direct path: try candidates and find first.
    var skipsDirectRead = false

    init(_ key: Key, state: MediaState) {
      self.key = key
      self.state = state
      slot = Slot(state)
    }

    var isWanted: Bool { !watchers.isEmpty || !waiters.isEmpty }
    var isVisible: Bool { !waiters.isEmpty || watchers.values.contains(true) }
    nonisolated deinit {}
  }

  /// Every file is there and nothing is ever asked: for tests about other things.
  nonisolated let isPassthrough: Bool

  /// Hears of a file before its change reaches any view, when the change adds,
  /// removes or resizes what's shown, so the list can move with it.
  var onLayoutChange: ((Key) -> Void)?

  private let checker: MediaChecker
  private let sizes: AgentImageSizeCache
  private let sleep: @Sendable (Duration) async throws -> Void
  private let shouldDefer: @Sendable () -> Bool
  private var entries = RecencyMap<Key, Entry>()
  private var tokens: [UUID: Key] = [:]
  private var queue: Set<Key> = []
  private var findQueue: Set<Key> = []
  private var isFinding = false
  private var activeReads = 0
  private var nextOrder: UInt64 = 0
  private var dirty: Set<Key> = []
  private var isFlushScheduled = false
  private var generations: [Scope: Int] = [:]
  private var findMisses: [Scope: Int] = [:]
  /// Folder listings being forgotten, by server: a check waits for it.
  private var forgetting: [String: Task<Void, Never>] = [:]
  private var homes: [String: String] = [:]
  private var homeReads: [String: Task<String?, Never>] = [:]

  nonisolated init(
    checker: MediaChecker,
    sizes: AgentImageSizeCache = .inMemory,
    isPassthrough: Bool = false,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    shouldDefer: @escaping @Sendable () -> Bool = { false },
    pathUpdates: (@Sendable () -> AsyncStream<NetworkPathMonitor.Snapshot>)? = nil
  ) {
    self.checker = checker
    self.sizes = sizes
    self.isPassthrough = isPassthrough
    self.sleep = sleep
    self.shouldDefer = shouldDefer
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

  nonisolated static var passthrough: MediaAvailability {
    MediaAvailability(checker: MediaChecker(read: { _ in .unavailable(canRetry: false) }), isPassthrough: true)
  }

  nonisolated deinit {}

  // MARK: Reading (memory only)

  /// `reference`'s state for a view body to read; asks nothing (`watch` does).
  func slot(for reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> Slot {
    entry(reference, server: server, directory: directory).slot
  }

  func state(for reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> MediaState {
    slot(for: reference, server: server, directory: directory).state
  }

  /// Not there, or with nothing in it yet.
  func isKnownMissing(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> Bool {
    state(for: reference, server: server, directory: directory).isMissing
  }

  /// The server's home folder, once a `~/` path needed it.
  func cachedHome(for server: OpenCodeServer) -> String? { homes[server.persistenceID] }

  static func key(for reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> Key {
    key(for: reference, serverID: server.persistenceID, directory: directory)
  }

  private static func key(for reference: AgentFileReference, serverID: String, directory: String?) -> Key {
    Key(server: serverID, path: reference.target(in: directory)?.absolutePath ?? reference.path)
  }

  private func entry(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> Entry {
    let key = Self.key(for: reference, server: server, directory: directory)
    if let entry = entries.value(forKey: key) { return entry }
    // Source code keeps its link whether or not the file is there.
    let isGiven = isPassthrough || !reference.kind.showsCard
    let entry = Entry(key, state: isGiven ? .found(ResolvedMedia(reference: reference, kind: reference.kind)) : .pending)
    entry.context = Context(reference: reference, server: server, directory: directory, fallbackPaths: [])
    insert(entry)
    return entry
  }

  private func insert(_ entry: Entry) {
    entries.set(entry, forKey: entry.key)
    // One in use goes back in as the newest, so each is looked at once.
    for _ in 0..<entries.count where entries.count > Self.maxSlots {
      guard let oldest = entries.removeOldest() else { return }
      if oldest.value.isWanted || oldest.value.run != nil || oldest.key == entry.key {
        entries.set(oldest.value, forKey: oldest.key)
      } else {
        dirty.remove(oldest.key)
      }
    }
  }

  // MARK: Asking

  /// A view shows `reference` (`isVisible`), or will soon: it's asked about
  /// until `unwatch(token:)`. `fallbackPaths` are the paths the session's tools
  /// used (`AgentFileLookup.transcriptCandidates`).
  func watch(
    _ reference: AgentFileReference, server: OpenCodeServer, directory: String?,
    fallbackPaths: [String] = [], isVisible: Bool = true, token: UUID
  ) {
    guard !isPassthrough else { return }
    let entry = entry(reference, server: server, directory: directory)
    if let old = tokens[token], old != entry.key { unwatch(token: token) }
    tokens[token] = entry.key
    let fallbacks = fallbackPaths.isEmpty ? entry.context?.fallbackPaths ?? [] : fallbackPaths
    entry.context = Context(reference: reference, server: server, directory: directory, fallbackPaths: fallbacks)
    entry.watchers[token] = isVisible
    bringForward(entry)
    askIfNeeded(entry)
  }

  func updateVisibility(token: UUID, isVisible: Bool) {
    guard let key = tokens[token], let entry = entries.peek(key), let was = entry.watchers[token], was != isVisible else { return }
    entry.watchers[token] = isVisible
    guard isVisible else { return }
    bringForward(entry)
    askIfNeeded(entry)
    pumpFinds()
  }

  func unwatch(token: UUID) {
    guard let key = tokens.removeValue(forKey: token), let entry = entries.peek(key) else { return }
    entry.watchers[token] = nil
    letGoIfUnwanted(entry)
  }

  /// `reference`'s state once it's known, or `transient` when there's no answer.
  func resolve(
    _ reference: AgentFileReference, server: OpenCodeServer, directory: String?, fallbackPaths: [String] = [],
    skippingDirectRead: Bool = false
  ) async -> MediaState {
    let entry = entry(reference, server: server, directory: directory)
    guard !isPassthrough, !isSettled(entry) else { return entry.state }
    if !fallbackPaths.isEmpty || entry.context == nil {
      entry.context = Context(reference: reference, server: server, directory: directory, fallbackPaths: fallbackPaths)
    }
    let id = UUID()
    let key = entry.key
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else { return continuation.resume(returning: entry.state) }
        entry.waiters[id] = continuation
        bringForward(entry)
        entry.timer?.cancel()
        entry.timer = nil
        entry.refusedAt = nil
        if entry.run == nil, !entry.isQueued {
          entry.skipsDirectRead = false
          if case .direct = entry.stage { entry.skipsDirectRead = skippingDirectRead }
          ask(entry)
        }
        pumpFinds()
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.abandon(key, waiter: id) }
    }
  }

  private func abandon(_ key: Key, waiter: UUID) {
    guard let entry = entries.peek(key), let continuation = entry.waiters.removeValue(forKey: waiter) else { return }
    continuation.resume(returning: entry.state)
    letGoIfUnwanted(entry)
  }

  /// Nothing would be learned by asking now.
  private func isSettled(_ entry: Entry) -> Bool {
    switch entry.state {
    case .found, .deferredOutside: true
    case let .missing(generation), let .unready(_, generation): generation >= self.generation(of: entry) && !entry.isStale
    case .deferredConstrained: shouldDefer()
    case .pending, .transient: false
    }
  }

  private func bringForward(_ entry: Entry) {
    nextOrder += 1
    entry.order = nextOrder
  }

  private func askIfNeeded(_ entry: Entry) {
    guard entry.isWanted, entry.run == nil, !entry.isQueued, entry.timer == nil else { return }
    if entry.isDue {
      if entry.isVisible { ask(entry) }
      return
    }
    guard !isSettled(entry), entry.isStale || entry.refusedAt != generation(of: entry) else { return }
    guard case .transient = entry.state else { return ask(entry) }
    // Back on screen after no answer: it waits its turn again.
    if entry.attempts >= Self.retryDelays.count { entry.attempts = 0 }
    schedule(entry, after: Self.retryDelays[entry.attempts])
  }

  private func ask(_ entry: Entry) {
    entry.isDue = false
    entry.isQueued = true
    if case .find = entry.stage {
      findQueue.insert(entry.key)
      pumpFinds()
    } else if usesRead(entry) {
      queue.insert(entry.key)
      pump()
    } else {
      // A folder's listing answers many files at once and has its own limit:
      // held to one place in the queue each, they'd ask separately.
      start(entry, usesRead: false)
    }
  }

  private func usesRead(_ entry: Entry) -> Bool {
    if case .verify = entry.stage { return true }
    guard let context = entry.context else { return true }
    if context.reference.movieBlob != nil { return true }
    return context.target.map { AgentImagePlan.isInside($0, directory: context.directory) } ?? false
  }

  private func letGoIfUnwanted(_ entry: Entry) {
    guard !entry.isWanted else { return }
    dequeue(entry)
    stopRun(entry)
    if entry.timer != nil { entry.isDue = true }
    entry.timer?.cancel()
    entry.timer = nil
  }

  private func dequeue(_ entry: Entry) {
    entry.isQueued = false
    entry.skipsDirectRead = false
    queue.remove(entry.key)
    findQueue.remove(entry.key)
  }

  /// Its place in `activeReads` is given up when the task ends, not here, so
  /// no more than `concurrentReads` ever run.
  private func stopRun(_ entry: Entry) {
    entry.run?.task.cancel()
    entry.run = nil
  }

  // MARK: The queues

  /// On screen before near it, then the latest to appear.
  private func next(in keys: Set<Key>, where matches: (Entry) -> Bool = { _ in true }) -> Entry? {
    var best: Entry?
    for key in keys {
      guard let entry = entries.peek(key), matches(entry) else { continue }
      guard let current = best else {
        best = entry
        continue
      }
      if (entry.isVisible ? 1 : 0, entry.order) > (current.isVisible ? 1 : 0, current.order) { best = entry }
    }
    return best
  }

  private func pump() {
    while activeReads < Self.concurrentReads, let entry = next(in: queue) {
      start(entry, usesRead: true)
    }
  }

  private func start(_ entry: Entry, usesRead: Bool) {
    let skipDirect = entry.skipsDirectRead
    dequeue(entry)
    guard let context = entry.context else { return }
    let key = entry.key, id = UUID(), generation = generation(of: entry)
    let existenceOnly = shouldDefer()
    let checker = checker, sizes = sizes, forgetting = forgetting[key.server]
    var verifying: AgentFileReference.Target?
    if case let .verify(target) = entry.stage { verifying = target }
    if usesRead { activeReads += 1 }
    entry.isStale = false
    let task = Task { [weak self, verifying] in
      await forgetting?.value
      await sizes.waitUntilReady()
      let outcome = await Self.check(
        context, verifying: verifying, known: sizes.shape(for: key), existenceOnly: existenceOnly, checker: checker,
        skippingDirectRead: skipDirect, home: { [weak self] in await self?.home(of: context.server) }
      )
      guard let self else { return }
      if usesRead { activeReads -= 1 }
      finished(key, id: id, outcome, generation: generation, existenceOnly: existenceOnly)
      pump()
    }
    entry.run = Run(id: id, task: task)
  }

  private nonisolated enum Outcome: Sendable {
    case answer(MediaChecker.Answer)
    case outside(ResolvedMedia)
    /// Not where the reply says, nor anywhere a tool used it.
    case needsFind
  }

  @concurrent
  private nonisolated static func check(
    _ context: Context, verifying: AgentFileReference.Target?, known: MediaShape?, existenceOnly: Bool,
    checker: MediaChecker, skippingDirectRead: Bool, home: @Sendable () async -> String?
  ) async -> Outcome {
    let reference = context.reference, server = context.server, directory = context.directory

    func read(_ target: AgentFileReference.Target?, as found: AgentFileReference, known: MediaShape?) async -> MediaChecker.Answer {
      await checker.read(.init(reference: found, target: target, server: server, known: known, existenceOnly: existenceOnly))
    }
    func listed(_ target: AgentFileReference.Target, as found: AgentFileReference, known: MediaShape?) async -> Outcome {
      switch await checker.presence(target, server) {
      case .present: .outside(MediaChecker.remembered(found, known))
      case .missing: .answer(.missing)
      case .indeterminate: .answer(.unavailable(canRetry: true))
      }
    }

    if reference.movieBlob != nil { return .answer(await read(nil, as: reference, known: known)) }
    if let verifying {
      return .answer(await read(verifying, as: AgentFileReference(path: verifying.relativePath, line: reference.line), known: known))
    }
    var target = context.target
    if target == nil, reference.isTildePath { target = reference.target(in: directory, home: await home()) }
    // Nowhere to look: that isn't a sign the file is missing.
    guard let target else { return .outside(MediaChecker.remembered(reference, known)) }
    guard AgentImagePlan.isInside(target, directory: directory) else { return await listed(target, as: reference, known: known) }

    let direct: MediaChecker.Answer
    if skippingDirectRead, reference.isRelativeForFallback, target.machine == nil {
      // The caller just got a 404 on this path: go straight to candidates and find.
      direct = .missing
    } else {
      direct = await read(target, as: reference, known: known)
    }
    guard direct == .missing, reference.isRelativeForFallback, target.machine == nil else { return .answer(direct) }
    let candidates = AgentFileLookup.matchingToolTargets(
      for: reference, in: directory, candidates: context.fallbackPaths, excluding: target.absolutePath
    )
    for candidate in candidates {
      guard !Task.isCancelled else { break }
      if AgentImagePlan.isInside(candidate, directory: directory) {
        let found = AgentFileReference(path: candidate.relativePath, line: reference.line)
        let answer = await read(candidate, as: found, known: known)
        if answer != .missing { return .answer(answer) }
      } else {
        let outcome = await listed(candidate, as: AgentFileReference(path: candidate.absolutePath, line: reference.line), known: known)
        if case .outside = outcome { return outcome }
      }
    }
    return .needsFind
  }

  private func finished(_ key: Key, id: UUID, _ outcome: Outcome, generation: Int, existenceOnly: Bool) {
    guard let entry = entries.peek(key), entry.run?.id == id else { return }
    entry.run = nil
    switch outcome {
    case .needsFind:
      entry.stage = .find
      ask(entry)
    case let .outside(media):
      entry.stage = .direct
      let isPicture = media.kind == .image || media.kind == .video
      settle(entry, existenceOnly && isPicture ? .deferredConstrained(media) : .deferredOutside(media))
    case let .answer(answer):
      if case .unavailable = answer {} else { entry.stage = .direct }
      apply(answer, to: entry, generation: generation, existenceOnly: existenceOnly)
    }
  }

  private func apply(_ answer: MediaChecker.Answer, to entry: Entry, generation: Int, existenceOnly: Bool) {
    switch answer {
    case let .found(media):
      // In Low Data Mode a picture is known to be there, and no more than that.
      let isPicture = media.kind == .image || media.kind == .video
      settle(entry, existenceOnly && isPicture ? .deferredConstrained(media) : .found(media))
    case .missing:
      settle(entry, .missing(generation: generation))
    case let .unready(tag):
      let isChanging: Bool = if case let .unready(old, _) = entry.state { old != tag } else { true }
      settle(entry, .unready(tag: tag, generation: generation))
      if isChanging, entry.isWanted, entry.rechecks < Self.unreadyDelays.count {
        entry.rechecks += 1
        schedule(entry, after: Self.unreadyDelays[entry.rechecks - 1])
      }
    case .constrained:
      settle(entry, .deferredConstrained(entry.state.media))
    case let .unavailable(canRetry):
      entry.refusedAt = canRetry ? nil : generation
      let attempt = entry.attempts + 1
      // What was known before still is: a file that's shown stays, and one
      // that wasn't there isn't shown on no answer.
      let noAnswer = MediaState.transient(attempt: attempt)
      switch entry.state {
      case .pending, .transient: set(entry, noAnswer)
      default: break
      }
      resumeWaiters(entry, with: noAnswer)
      if canRetry, entry.isWanted, entry.attempts < Self.retryDelays.count {
        schedule(entry, after: Self.retryDelays[entry.attempts])
      }
      entry.attempts = attempt
      return
    }
    // Asked before something may have written it: that answer is already old.
    // Only then: Low Data Mode's refusal, asked about again, would be the same.
    if entry.state.isMissing { askIfNeeded(entry) }
  }

  private func settle(_ entry: Entry, _ state: MediaState) {
    entry.attempts = 0
    entry.refusedAt = nil
    remember(state, for: entry)
    set(entry, state)
    resumeWaiters(entry)
  }

  /// The shape is what holds the file's place next time; one that isn't there
  /// must not.
  private func remember(_ state: MediaState, for entry: Entry) {
    if state.isMissing { return sizes.remove(for: entry.key) }
    guard let media = state.media, let size = media.pixelSize else { return }
    var shape = MediaShape(size: size, duration: media.duration, isPlayable: media.isPlayable, entityTag: media.entityTag)
    if let known = sizes.shape(for: entry.key), known.size == size {
      // Who tells may know less than what's kept.
      shape.duration = shape.duration ?? known.duration
      shape.isPlayable = shape.isPlayable ?? known.isPlayable
      shape.entityTag = shape.entityTag ?? known.entityTag
    }
    sizes.store(shape: shape, for: entry.key)
    let found = Self.key(for: media.reference, serverID: entry.key.server, directory: entry.context?.directory)
    if found != entry.key { sizes.store(shape: shape, for: found) }
  }

  private func resumeWaiters(_ entry: Entry, with state: MediaState? = nil) {
    let waiters = entry.waiters
    entry.waiters = [:]
    let answer = state ?? entry.state
    for waiter in waiters.values { waiter.resume(returning: answer) }
  }

  private func schedule(_ entry: Entry, after delay: Duration) {
    let key = entry.key
    entry.timer?.cancel()
    entry.timer = Task { [weak self, sleep] in
      try? await sleep(delay)
      guard !Task.isCancelled, let self, let entry = entries.peek(key) else { return }
      entry.timer = nil
      if entry.isVisible, entry.run == nil, !entry.isQueued { ask(entry) } else { entry.isDue = true }
    }
  }

  // MARK: Searching the project

  /// One search at a time, for what's on screen only.
  private func pumpFinds() {
    while !isFinding, let entry = next(in: findQueue, where: { $0.isVisible }) {
      dequeue(entry)
      guard let context = entry.context, let directory = context.directory else {
        finishedFind(entry, target: nil, generation: generation(of: entry))
        continue
      }
      let scope = Scope(server: entry.key.server, directory: directory)
      let generation = generation(of: entry)
      guard findMisses[scope, default: 0] < Self.maxFindMisses else {
        finishedFind(entry, target: nil, generation: generation)
        continue
      }
      isFinding = true
      let key = entry.key, id = UUID(), checker = checker, reference = context.reference
      let task = Task { [weak self] in
        let files = await checker.find(context.server, directory, AgentFileLookup.normalizedRelative(reference.path))
        guard let self else { return }
        isFinding = false
        defer { pumpFinds() }
        guard let entry = entries.peek(key), entry.run?.id == id else { return }
        entry.run = nil
        guard let files else { return apply(.unavailable(canRetry: true), to: entry, generation: generation, existenceOnly: false) }
        let match = AgentFileLookup.uniqueFindMatch(for: reference, in: files, directory: directory)
        let target = match?.absolutePath == key.path ? nil : match
        findMisses[scope] = target == nil ? findMisses[scope, default: 0] + 1 : 0
        finishedFind(entry, target: target, generation: generation)
      }
      entry.run = Run(id: id, task: task)
    }
  }

  private func finishedFind(_ entry: Entry, target: AgentFileReference.Target?, generation: Int) {
    if let target {
      entry.stage = .verify(target)
      ask(entry)
    } else {
      entry.stage = .direct
      apply(.missing, to: entry, generation: generation, existenceOnly: false)
    }
  }

  // MARK: Home

  private func home(of server: OpenCodeServer) async -> String? {
    let id = server.persistenceID
    if let home = homes[id] { return home }
    let read = homeReads[id] ?? Task { [checker] in await checker.home(server) }
    homeReads[id] = read
    let home = await read.value
    homeReads[id] = nil
    if let home { homes[id] = home }
    return home
  }

  // MARK: Being told

  /// What another read learned: an image's pixels, a player that opened, a 404
  /// on the way. It outranks a check under way. The generation in `missing` and
  /// `unready` is filled in here.
  func record(_ state: MediaState, for reference: AgentFileReference, server: OpenCodeServer, directory: String?) {
    let entry = entry(reference, server: server, directory: directory)
    record(state, entry)
  }

  private func record(_ state: MediaState, _ entry: Entry) {
    let generation = generation(of: entry)
    switch state {
    case .pending: return
    case .transient:
      if case .pending = entry.state { set(entry, state) }
      return
    case .missing: settle(entry, .missing(generation: generation))
    case let .unready(tag, _): settle(entry, .unready(tag: tag, generation: generation))
    case .found, .deferredOutside, .deferredConstrained: settle(entry, state)
    }
    dequeue(entry)
    stopRun(entry)
    entry.timer?.cancel()
    entry.timer = nil
    entry.isDue = false
    entry.isStale = false
    entry.stage = .direct
  }

  func markMissing(serverID: String, absolutePath: String) {
    let key = Key(server: serverID, path: absolutePath)
    let entry = entries.value(forKey: key) ?? {
      let entry = Entry(key, state: .pending)
      insert(entry)
      return entry
    }()
    record(.missing(generation: 0), entry)
  }

  /// Something may have written files in `directory` (every folder on the
  /// server when nil): a shell finished, the run settled, the app came back.
  /// Files that weren't there are looked for again, the ones a view wants now
  /// and the rest when one does. Files that were there aren't asked about.
  func bumpGeneration(serverID: String, directory: String?) {
    generations[Scope(server: serverID, directory: directory), default: 0] += 1
    findMisses = findMisses.filter { $0.key.server != serverID }
    forgetFolders(serverID)
    for entry in wanted(on: serverID) where directory == nil || entry.context?.directory == directory {
      switch entry.state {
      case .missing, .unready, .transient: askAgain(entry)
      case .pending, .found, .deferredOutside, .deferredConstrained: break
      }
    }
  }

  /// A tool just wrote `path`: only files that could be it are looked for again.
  func recheckPath(serverID: String, directory: String?, path: String) {
    guard let written = AgentFileReference(path: path).target(in: directory)?.absolutePath else { return }
    forgetFolders(serverID)
    for key in entries.keysOldestFirst where key.server == serverID {
      guard let entry = entries.peek(key), entry.state.isMissing || entry.state.isTransient,
            let context = entry.context, Self.couldBe(written, key: key, reference: context.reference)
      else { continue }
      entry.isStale = true
      // A bare name is looked for among the paths tools used, this one first.
      if key.path != written { entry.context?.fallbackPaths.insert(written, at: 0) }
      if entry.isWanted { askAgain(entry) }
    }
  }

  private static func couldBe(_ written: String, key: Key, reference: AgentFileReference) -> Bool {
    if key.path == written { return true }
    guard reference.isRelativeForFallback else { return false }
    return written.hasSuffix("/" + AgentFileLookup.normalizedRelative(reference.path))
  }

  private func askAgain(_ entry: Entry) {
    entry.attempts = 0
    entry.rechecks = 0
    entry.refusedAt = nil
    entry.timer?.cancel()
    entry.timer = nil
    // One under way began before the change: it's asked again when it ends.
    guard entry.run == nil else { return }
    dequeue(entry)
    entry.stage = .direct
    ask(entry)
  }

  private func forgetFolders(_ serverID: String) {
    let previous = forgetting[serverID]
    forgetting[serverID] = Task { [checker] in
      await previous?.value
      await checker.forgetFolders(serverID)
    }
  }

  /// The phone moved to another network, or Low Data Mode went off.
  private func networkChanged() {
    let defers = shouldDefer()
    for entry in wanted(on: nil) {
      switch entry.state {
      case .transient: askAgain(entry)
      case .deferredConstrained where !defers: askAgain(entry)
      default: break
      }
    }
  }

  private func wanted(on serverID: String?) -> [Entry] {
    Set(tokens.values).compactMap { key in
      serverID == nil || key.server == serverID ? entries.peek(key) : nil
    }
  }

  private func generation(of entry: Entry) -> Int {
    let server = generations[Scope(server: entry.key.server, directory: nil), default: 0]
    guard let directory = entry.context?.directory else { return server }
    return server + generations[Scope(server: entry.key.server, directory: directory), default: 0]
  }

  // MARK: Publishing

  private func set(_ entry: Entry, _ state: MediaState) {
    entry.state = state
    guard entry.slot.state != state else { return }
    dirty.insert(entry.key)
    guard !isFlushScheduled else { return }
    isFlushScheduled = true
    // Answers that land together redraw the views they change once.
    Task { [weak self] in self?.flush() }
  }

  private func flush() {
    isFlushScheduled = false
    let keys = dirty
    dirty = []
    for key in keys {
      guard let entry = entries.peek(key), entry.slot.state != entry.state else { continue }
      if Self.outline(entry.slot.state) != Self.outline(entry.state) { onLayoutChange?(key) }
      entry.slot.state = entry.state
    }
  }

  private nonisolated struct Outline: Equatable {
    var isShown: Bool
    var size: CGSize?
    var isCard: Bool
  }

  private static func outline(_ state: MediaState) -> Outline {
    let media = state.media
    return Outline(
      isShown: media != nil, size: media?.pixelSize, isCard: media.map { $0.isOverDecodeLimit || $0.isPlayable == false } ?? false
    )
  }

#if DEBUG
  /// Reads under way, for tests: never more than `concurrentReads`.
  var activeReadCount: Int { activeReads }
  var slotCount: Int { entries.count }
#endif
}

private nonisolated extension MediaState {
  var isTransient: Bool { if case .transient = self { true } else { false } }
}

nonisolated extension MediaAvailability: DependencyKey {
  static let liveValue = MediaAvailability(
    checker: .live,
    sizes: .live,
    shouldDefer: { NetworkPathMonitor.shared.shouldDeferLargePrefetch },
    pathUpdates: { NetworkPathMonitor.shared.updates() }
  )
  /// Inert: every file is there, and nothing is asked.
  static var testValue: MediaAvailability { passthrough }
}

nonisolated extension DependencyValues {
  var mediaAvailability: MediaAvailability {
    get { self[MediaAvailability.self] }
    set { self[MediaAvailability.self] = newValue }
  }
}

extension EnvironmentValues {
  @Entry var mediaAvailability: MediaAvailability? = nil
  @Entry var mediaFallbackPaths: [String] = []
}
