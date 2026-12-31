import Foundation
import ImageIO
import UIKit

// MARK: - Shapes

/// The previews' two queues: shapes from a file's first bytes, then pixels.
extension AgentImagePreviews {
  /// Learns these images' shapes for a gallery, for as long as it's mounted:
  /// ones still waiting their turn when it goes are let go.
  func shapes(_ keys: [Key]) async {
    let boxes = keys.map(box)
    for box in boxes {
      box.shapeWaiters += 1
      probe(box)
    }
    // Until the view's task ends.
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3_600)) }
    for box in boxes {
      box.shapeWaiters -= 1
      guard box.shapeWaiters == 0, box.interest == 0, let index = probeQueue.firstIndex(of: box.key) else { continue }
      probeQueue.remove(at: index)
      box.isProbed = false
    }
  }

  /// Learns `key`'s shape from its first bytes, as soon as a reply names it
  /// (not when it's on screen: the shape decides the layout around it). Once
  /// per answer; a remembered shape is revalidated by its ETag.
  func probe(_ key: Key, request: URLRequest) {
    let box = box(key)
    if box.request == nil { box.request = request }
    probe(box)
  }

  func probe(_ box: Box) {
    guard !isDeferredByNetwork(box.key) else { return recordConstrained(box) }
    guard !box.isProbed else { return }
    box.isProbed = true
    probeQueue.append(box.key)
    pumpProbes()
  }

  private func pumpProbes() {
    while activeProbes < Self.concurrentProbes, !probeQueue.isEmpty {
      // What's in view first, then what's near it, each in the order asked.
      let index = probeQueue.firstIndex { box($0).inView > 0 } ?? probeQueue.firstIndex { box($0).interest > 0 } ?? 0
      startProbe(box(probeQueue.remove(at: index)))
    }
  }

  private enum ProbeAnswer {
    case result(AgentImageProbeResult)
    case empty
  }

  private func startProbe(_ box: Box) {
    guard let request = request(for: box) else {
      // No address yet: ask again when something can build one.
      box.isProbed = false
      return
    }
    activeProbes += 1
    box.isProbing = true
    let started = ContinuousClock.now, since = readEvents, source = box.source, resolved = box.resolved, isAllowed = box.isAllowed
    Task { [weak self, prober, sizes] in
      await sizes.waitUntilReady()
      let tag = self?.rememberedTag(box)
      var answer = ProbeAnswer.result(.unknown)
      do {
        if let prober {
          answer = .result(try await prober(request, tag))
        } else {
          let pair = await Self.anchoredRequests(source: source, resolved: resolved, fallback: request, isAllowed: isAllowed)
          var probed = try await AgentImageProbe.load(pair.primary, entityTag: tag, server: source?.server)
          if case .notFound = probed, let direct = pair.fallback {
            probed = try await AgentImageProbe.load(direct, entityTag: tag, server: source?.server)
          }
          answer = .result(probed)
        }
      } catch AgentImageDownload.Failure.empty {
        answer = .empty
      } catch {
        // No answer: asked again the next time it's wanted.
        answer = .result(.unknown)
      }
      guard let self else { return }
      activeProbes -= 1
      box.isProbing = false
      probed(box, answer, since: since, after: started.duration(to: .now))
      pumpProbes()
    }
  }

  /// The tag of the shape it holds; a shape read from disk since is taken on.
  private func rememberedTag(_ box: Box) -> String? {
    if box.entry.size == nil, box.entry.phase == .waiting, let size = sizes.size(for: box.key) {
      mutate(box) { $0.size = size }
    }
    return box.entry.size == nil ? nil : sizes.entityTag(for: box.key)
  }

  private func probed(_ box: Box, _ answer: ProbeAnswer, since: Int, after elapsed: Duration) {
    let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    // A full read heard from the file since this probe started: it's newer.
    switch answer {
    case .result(.unknown), .result(.notFound): break
    default: box.probeFailures = 0
    }
    guard box.lastReadEvent <= since, box.entry.phase != .loaded else {
      return Self.trace("image-probe", ["ms": ms, "result": "superseded"])
    }
    switch answer {
    case let .result(.size(size, tag)):
      let wasMissing = box.entry.phase == .missing
      if box.entry.size != size || wasMissing {
        let wasOverdue = box.entry.overdue
        mutate(box) { entry in
          entry.size = size
          if wasMissing { entry.phase = .waiting }
        }
        Self.trace("image-shape", ["ms": ms, "source": "probe", "late": wasOverdue])
      }
      sizes.store(size, for: box.key)
      sizes.store(entityTag: tag, for: box.key)
      if wasMissing { askAgain(box) }
    case .result(.notFound): absent(box)
    case .empty: gone(box, .unready(tag: nil, generation: 0))
    case .result(.unknown):
      box.isProbed = false
      probeLater(box)
    case .result(.notModified): break
    }
    if case let .result(result) = answer {
      Self.trace("image-probe", ["ms": ms, "result": "\(result)".prefix(while: { $0 != "(" }).description])
    }
  }

  /// No answer: a mounted gallery asks again, a few times, further apart.
  private func probeLater(_ box: Box) {
    let attempt = box.probeFailures
    guard box.shapeWaiters > 0, attempt < Self.retryDelays.count else { return }
    box.probeFailures += 1
    Task { [weak self, sleep] in
      try? await sleep(Self.retryDelays[attempt])
      if box.shapeWaiters > 0, box.entry.phase != .loaded { self?.probe(box) }
    }
  }

  /// The server has begun to send it, so it's there: it gets `shapeDeadline`
  /// to say its shape before a placeholder stands in.
  func headersArrived(_ key: Key) {
    let box = box(key)
    guard box.deadline == nil, Self.isHeld(box.entry) else { return }
    box.deadline = Task { [weak self, sleep] in
      try? await sleep(Self.shapeDeadline)
      box.deadline = nil
      guard !Task.isCancelled, let self, Self.isHeld(box.entry), box.read != nil else { return }
      mutate(box) { $0.overdue = true }
      Self.trace("image-overdue", [:])
    }
  }

  // MARK: Not there

  /// The server says it isn't where the reply says. A bare name is looked for
  /// where the tools used it, then by name, before it counts as gone.
  private func absent(_ box: Box, sightings: Set<AgentImageSighting> = []) {
    guard let source = box.source, box.resolved == nil, source.file.isRelativeForFallback, !availability.isPassthrough else {
      answer(box, sightings)
      return gone(box, .missing(generation: 0))
    }
    guard box.search == nil else { return answer(box, sightings) }
    if box.entry.phase == .loading { mutate(box) { $0.phase = .waiting } }
    box.search = Task { [weak self, availability] in
      let state = await availability.resolve(
        source.file, server: source.server, directory: source.directory, fallbackPaths: source.fallbackPaths,
        skippingDirectRead: true
      )
      box.search = nil
      guard let self else { return }
      switch state {
      case let .found(media), let .deferredOutside(media):
        self.found(media, in: box, source: source, sightings: sightings, recheckFound: true)
      case let .deferredConstrained(media):
        if let media {
          self.found(media, in: box, source: source, sightings: sightings, recheckFound: false)
        } else {
          // Low Data Mode deferred the check: leave the file as it was rather than missing.
          answer(box, sightings)
        }
      case .pending, .transient:
        // Couldn't tell: it isn't gone, and tries again with backoff while wanted.
        retryMiss(box, sightings: sightings)
      case .unready:
        answer(box, sightings)
        gone(box, state)
      default:
        answer(box, sightings)
        gone(box, .missing(generation: 0))
      }
    }
  }

  /// The resolver found it: follow another path, or retry this one later.
  private func found(
    _ media: ResolvedMedia, in box: Box, source: Source, sightings: Set<AgentImageSighting>, recheckFound: Bool
  ) {
    if media.reference.path == source.file.path {
      // It's there, but this read missed it: keep the answer and try again later.
      retryMiss(box, sightings: sightings, recheckFound: recheckFound)
    } else {
      box.resolved = media.reference
      answered(box, sightings)
      box.fresh = []
      box.isProbed = false
      probe(box)
      askAgain(box)
    }
  }

  /// A miss with no answer: keep what's shown or hold its place, then try again
  /// with the existing backoff while the image is wanted.
  private func retryMiss(_ box: Box, sightings: Set<AgentImageSighting>, recheckFound: Bool = false) {
    guard box.entry.phase != .unavailable else { return }
    if box.entry.size == nil {
      box.isProbed = false
      if box.shapeWaiters > 0 { probeLater(box) }
    }
    guard box.interest > 0 else { return }
    if recheckFound, box.failures >= Self.retryDelays.count {
      // Repeated 404s against a cached found answer: it's gone.
      answer(box, sightings)
      return gone(box, .missing(generation: 0))
    }
    if box.entry.phase == .loaded {
      mutate(box) { $0.rechecking = false }
    } else if box.failures < Self.retryDelays.count {
      mutate(box) { $0.phase = .waiting }
    } else {
      settle(box, .stalled)
    }
    box.retrying.formUnion(sightings.union(box.visible.keys))
    scheduleRetry(box)
  }

  private func answer(_ box: Box, _ sightings: Set<AgentImageSighting>) {
    guard !sightings.isEmpty else { return }
    answered(box, sightings)
  }

  /// Not there, or nothing in it: no room, and no shape remembered to hold any.
  private func gone(_ box: Box, _ state: MediaState) {
    forget(box)
    mutate(box) { entry in
      entry = Entry(phase: .missing)
    }
    record(state, for: box)
  }

  private func record(_ state: MediaState, for box: Box) {
    guard let source = box.source else { return }
    availability.record(state, for: source.file, server: source.server, directory: source.directory)
  }

  /// Something may have written files in `directory` (any folder when nil): the
  /// images that weren't there are looked for again, the ones a gallery shows
  /// now and the rest when one does.
  func recheckMissing(serverID: String, directory: String?) {
    for box in allBoxes where box.key.server == serverID && isRecheckable(box) {
      guard directory == nil || box.source?.directory == directory else { continue }
      let needsRead = box.entry.phase != .missing
      box.isProbed = false
      box.probeFailures = 0
      box.fresh = []
      box.failures = 0
      box.resolved = nil
      if box.entry.phase == .stalled {
        mutate(box) { $0.phase = .waiting }
      }
      if box.shapeWaiters > 0 || box.interest > 0 { probe(box) }
      if needsRead, box.interest > 0 { askAgain(box) }
    }
  }

  /// Missing, stalled, or waiting on a probe that ran out of tries.
  private func isRecheckable(_ box: Box) -> Bool {
    switch box.entry.phase {
    case .missing, .stalled: true
    case .waiting: box.probeFailures >= Self.retryDelays.count
    case .loading, .loaded, .unavailable: false
    }
  }

  // MARK: - On screen

  private nonisolated static func anchoredRequests(
    source: Source?, resolved: AgentFileReference?, fallback: URLRequest, isAllowed: Bool
  ) async -> AgentFileLoader.ReadRequests {
    guard let source, let target = (resolved ?? source.file).target(in: source.directory),
          var pair = await AgentFileLoader.readRequests(for: target, in: source.directory, server: source.server)
    else { return .init(primary: fallback, fallback: nil) }
    pair.primary.allowsConstrainedNetworkAccess = isAllowed
    pair.fallback?.allowsConstrainedNetworkAccess = isAllowed
    return pair
  }

  /// Made when a read starts, for the address the file is at now.
  private func request(for box: Box) -> URLRequest? {
    var request = box.request
    if let source = box.source {
      request = (box.resolved ?? source.file).target(in: source.directory).flatMap { source.server.fileReadRequest($0) }
    }
    request?.allowsConstrainedNetworkAccess = box.isAllowed
    return request
  }

  /// A marker of `sighting` came on screen: read it unless a read has
  /// answered for it already (a recheck when its pixels are up). `request` is
  /// for an image no gallery has described (`Box.source`).
  func show(_ sighting: AgentImageSighting, request: URLRequest) {
    let box = box(sighting.key)
    box.visible[sighting, default: 0] += 1
    box.interest += 1
    if box.source == nil { box.request = request }
    if box.entry.phase == .loaded { pinIfHeld(box.key) }
    if box.entry.phase == .loaded, image(box.key) == nil {
      // The cache let the pixels go: they're owed again, to every place that
      // shows them, until a read brings them (however it's cancelled meanwhile).
      box.fresh = []
      mutate(box) { entry in
        entry.phase = .waiting
        entry.loadedAt = nil
      }
    }
    if isDeferredByNetwork(box.key) { return recordConstrained(box, sightings: [sighting]) }
    // Decoded for a smaller place than this one.
    let isTooSmall = box.entry.phase == .loaded && box.decodedBucket > 0 && box.decodedBucket < box.bucket
    if box.fresh.contains(sighting), !isTooSmall { return }
    // Already asked for: by the read under way, or the retry waiting.
    if let read = box.read, !read.cancelled, read.sightings.contains(sighting) { return }
    if box.retrying.contains(sighting), box.retry != nil { return }
    // A new place, with no retry under way or queued for it: a fresh retry budget.
    if box.retry == nil, !box.retrying.contains(sighting), !box.unanswered.contains(sighting) {
      box.failures = 0
    }
    box.unanswered.insert(sighting)
    enqueue(box)
  }

  /// A marker of `key` came into view: its waiting read goes ahead of the margin's.
  func enterView(_ key: Key) {
    box(key).inView += 1
    pump()
  }

  /// A marker of `key` left the view (for the margin, or the screen).
  func leaveView(_ key: Key) {
    let box = box(key)
    box.inView = max(0, box.inView - 1)
  }

  /// A marker of `sighting` left the screen.
  func hide(_ sighting: AgentImageSighting) {
    let box = box(sighting.key)
    if let count = box.visible[sighting] { box.visible[sighting] = count > 1 ? count - 1 : nil }
    box.interest = max(0, box.interest - 1)
    guard box.interest == 0 else { return }
    Task { [weak self, sleep] in
      try? await sleep(Self.releaseDelay)
      guard let self, box.interest == 0 else { return }
      unpin(box.key)
      queue.removeAll { $0 == box.key }
      cancelRead(box)
    }
  }

  private func cancelRead(_ box: Box) {
    guard box.read?.cancelled == false else { return }
    // It stays counted until its task has finished, so no more than
    // `concurrentReads` ever run.
    box.read?.cancelled = true
    box.read?.task.cancel()
    mutate(box) { entry in
      if entry.phase == .loading { entry.phase = .waiting }
      entry.rechecking = false
    }
  }

  /// Reads `box` again for what's on screen and hasn't been answered.
  func askAgain(_ box: Box, for sightings: Set<AgentImageSighting> = []) {
    let onScreen = Set(box.visible.keys)
    let wanting = sightings.intersection(onScreen).union(onScreen.subtracting(box.fresh))
    guard !wanting.isEmpty, box.interest > 0 else { return }
    box.unanswered.formUnion(wanting)
    enqueue(box)
  }

  // MARK: - Reads

  private func enqueue(_ box: Box) {
    if !queue.contains(box.key), box.read?.cancelled != false { queue.append(box.key) }
    pump()
  }

  private func pump() {
    // What's in view first, then the margin, each in the order asked.
    while activeReads < Self.concurrentReads,
          let index = queue.firstIndex(where: { box($0).read == nil && box($0).inView > 0 })
            ?? queue.firstIndex(where: { box($0).read == nil }) {
      let box = box(queue.remove(at: index))
      guard box.interest > 0, box.search == nil, let request = request(for: box) else { continue }
      start(box, request: request)
    }
  }

  private func start(_ box: Box, request: URLRequest) {
    nextReadID += 1
    let id = nextReadID
    let sightings = box.unanswered
    box.unanswered = []
    let rechecks = box.entry.phase == .loaded && image(box.key) != nil
    mutate(box) { entry in
      if rechecks { entry.rechecking = true } else if [.waiting, .stalled].contains(entry.phase) { entry.phase = .loading }
    }
    let isLargeEnough = box.decodedBucket == 0 || box.decodedBucket >= box.bucket
    let sent = rechecks && isLargeEnough ? box.validators.flatMap { $0.isEmpty ? nil : $0 } : nil
    // The pixels a 304 confirms, kept until it answers whatever the cache does.
    let pinned = rechecks ? image(box.key) : nil
    activeReads += 1
    let task = Task { [weak self, request] () -> Void in
      guard let self else { return }
      await self.read(box, id: id, request: request, validators: sent, pinned: pinned, sightings: sightings)
    }
    box.read = Read(id: id, task: task, sightings: sightings)
  }

  private func isCurrent(_ box: Box, _ id: Int) -> Bool {
    box.read.map { $0.id == id && !$0.cancelled } ?? false
  }

  private func fetch(
    _ request: URLRequest, _ validators: AgentImageValidators?, box: Box, id: Int
  ) async throws -> AgentImageResponse {
    let key = box.key
    let onSize: @Sendable (CGSize) -> Void = { [weak self] size in
      Task { @MainActor [weak self] in self?.sized(key, size, id: id) }
    }
    if let loader { return try await loader(request, validators, onSize) }
    let source = box.source
    let pair = await Self.anchoredRequests(source: source, resolved: box.resolved, fallback: request, isAllowed: box.isAllowed)
    let onHeaders: @Sendable (AgentImageValidators, Int64?) -> Void = { [weak self] _, _ in
      Task { @MainActor [weak self] in
        guard let self, self.isCurrent(self.box(key), id) else { return }
        self.headersArrived(key)
      }
    }
    do {
      return try await AgentImageDownload.load(
        pair.primary, validators: validators, maxBytes: Self.maxBytes, server: source?.server, onSize: onSize, onHeaders: onHeaders
      )
    } catch AgentImageDownload.Failure.notFound {
      guard let direct = pair.fallback else { throw AgentImageDownload.Failure.notFound }
      return try await AgentImageDownload.load(
        direct, validators: validators, maxBytes: Self.maxBytes, server: source?.server, onSize: onSize, onHeaders: onHeaders
      )
    }
  }

  private func read(
    _ box: Box, id: Int, request: URLRequest, validators: AgentImageValidators?, pinned: UIImage?,
    sightings: Set<AgentImageSighting>
  ) async {
    let key = box.key
    let readAt = Date()
    let source = box.source
    let readFile = source.map { box.resolved ?? $0.file }
    defer {
      activeReads -= 1
      if box.read?.id == id { box.read = nil }
      // Sightings answered meanwhile (shown again during the read) don't ask again.
      box.unanswered.subtract(box.fresh)
      // A sighting seen while this read ran asks for one more, if it's still on screen.
      if !box.unanswered.isEmpty, box.interest > 0 { enqueue(box) } else { pump() }
    }
    var sent = validators, pinned = pinned
    if pinned == nil, let kept = await keptOnDisk(box) {
      guard isCurrent(box, id), !Task.isCancelled else { return requeue(box, sightings) }
      // Up at once; the server still says whether it's the file's.
      show(kept.image, hasDarkInk: kept.hasDarkInk, size: box.entry.size ?? kept.image.size, in: box, bucket: box.bucket)
      box.validators = AgentImageValidators(entityTag: kept.tag)
      sent = box.validators
      pinned = kept.image
    }
    do {
      let response = try await fetch(request, sent, box: box, id: id)
      guard isCurrent(box, id), !Task.isCancelled else { return requeue(box, sightings) }
      switch response {
      case .notModified:
        // Put back what the cache may have let go meanwhile.
        if image(key) == nil, let pinned { store(pinned, box) }
        mutate(box) { $0.rechecking = false }
      case let .file(data, received):
        let bucket = max(box.bucket, 1)
        let decoded = await decode(data, bucket: bucket)
        guard isCurrent(box, id), !Task.isCancelled else { return requeue(box, sightings) }
        noteRead(box)
        guard case let .picture(image, hasDarkInk) = decoded else {
          if decoded == .tooLarge { tooLarge(box, size: AgentImageHeader.size(of: data, final: true)) } else {
            gone(box, .unready(tag: received.entityTag, generation: 0))
          }
          break
        }
        let size = AgentImageHeader.size(of: data, final: true) ?? image.size
        box.validators = received
        sizes.store(shape: MediaShape(size: size, entityTag: received.entityTag), for: key)
        show(image, hasDarkInk: hasDarkInk, size: size, in: box, bucket: bucket)
        if let tag = received.entityTag {
          Task { [disk] in await disk.store(image, key: Self.diskKey(key, tag: tag, bucket: bucket)) }
        }
        if let source, let file = readFile, let target = file.target(in: source.directory) {
          let copy = AgentFileLoader.cacheURL(server: source.server, absolutePath: target.absolutePath, name: file.name)
          let stored = AgentFileLoader.Validators(entityTag: received.entityTag, lastModified: received.lastModified)
          let maxBytes = Int64(Self.maxBytes)
          Task.detached(priority: .utility) {
            AgentFileLoader.store(data, at: copy, validators: stored, maxBytes: maxBytes, readAt: readAt)
          }
        }
        record(.found(ResolvedMedia(
          reference: box.resolved ?? box.source?.file ?? AgentFileReference(path: key.path), kind: .image, pixelSize: size,
          byteCount: Int64(data.count), entityTag: received.entityTag, lastModified: received.lastModified
        )), for: box)
      }
      answered(box, sightings)
    } catch let failure as AgentImageDownload.Failure where failure != .failed {
      guard isCurrent(box, id) else { return requeue(box, sightings) }
      switch failure {
      case .notFound:
        noteRead(box)
        absent(box, sightings: sightings)
      case .empty, .notImage:
        noteRead(box)
        gone(box, .unready(tag: nil, generation: 0))
        answered(box, sightings)
      case .tooLarge:
        tooLarge(box, size: box.entry.size)
        answered(box, sightings)
      case .constrained: refused(box, sightings)
      case .failed: break
      }
    } catch {
      guard isCurrent(box, id), !(error is CancellationError) else { return requeue(box, sightings) }
      if box.entry.phase == .loaded {
        // A recheck that failed on the way keeps what's shown, unconfirmed.
        mutate(box) { $0.rechecking = false }
      } else if box.failures < Self.retryDelays.count {
        // A retry is coming: the preview waits at its shape.
        mutate(box) { $0.phase = .waiting }
      } else {
        settle(box, .stalled)
      }
      // Not an answer: these sightings read again on the retry.
      box.retrying.formUnion(sightings)
      scheduleRetry(box)
    }
  }

  private func answered(_ box: Box, _ sightings: Set<AgentImageSighting>) {
    box.failures = 0
    box.retrying = []
    box.constrainedRetries = 0
    box.deferred = []
    box.fresh.formUnion(sightings)
  }

  private func show(_ image: UIImage, hasDarkInk: Bool, size: CGSize, in box: Box, bucket: Int) {
    store(image, box)
    box.decodedBucket = bucket
    mutate(box) { entry in
      // A recheck that brought new pixels swaps them in without a fade.
      let loadedAt = entry.phase == .loaded ? entry.loadedAt : Date.timeIntervalSinceReferenceDate
      entry = Entry(phase: .loaded, size: size, loadedAt: loadedAt, hasDarkInk: hasDarkInk)
    }
  }

  /// There, but not to be drawn in place: its card opens it.
  private func tooLarge(_ box: Box, size: CGSize?) {
    forget(box)
    settle(box, .unavailable)
    record(.found(ResolvedMedia(
      reference: box.resolved ?? box.source?.file ?? AgentFileReference(path: box.key.path), kind: .image,
      pixelSize: size, isOverDecodeLimit: true
    )), for: box)
  }

  /// Low Data Mode refused it: a new image waits for a tap.
  private func refused(_ box: Box, _ sightings: Set<AgentImageSighting>) {
    if box.entry.phase == .loaded {
      // A recheck refused under Low Data Mode keeps what's shown, unconfirmed,
      // so tapping fetches the current file.
      mutate(box) { $0.rechecking = false }
      box.deferred.formUnion(sightings)
    } else {
      onLayoutChange?(box.key)
      recordConstrained(box, sightings: sightings)
      box.deadline?.cancel()
      box.isProbed = false
      mutate(box) { entry in
        entry.phase = .waiting
        entry.overdue = false
      }
    }
    box.failures = 0
    box.retrying = []
  }

  /// A read that was cancelled or replaced: its sightings still wait.
  private func requeue(_ box: Box, _ sightings: Set<AgentImageSighting>) {
    box.unanswered.formUnion(sightings.subtracting(box.fresh))
  }

  /// Another try after a failure on the way, with backoff, while it's on screen.
  private func scheduleRetry(_ box: Box) {
    let attempt = box.failures
    guard attempt < Self.retryDelays.count else { return }
    box.failures = attempt + 1
    box.retry?.cancel()
    box.retry = Task { [weak self, sleep] in
      try? await sleep(Self.retryDelays[attempt])
      guard !Task.isCancelled, let self else { return }
      box.retry = nil
      guard box.interest > 0 else { return }
      let wanting = box.retrying.union(box.visible.keys.filter { !box.fresh.contains($0) })
      box.retrying = []
      guard !wanting.isEmpty else { return }
      box.unanswered.formUnion(wanting)
      enqueue(box)
    }
  }

  /// Tries a stalled image again now.
  func retry(_ sighting: AgentImageSighting) {
    let box = box(sighting.key)
    box.failures = 0
    box.retry?.cancel()
    box.retry = nil
    box.retrying = []
    askAgain(box, for: [sighting])
  }

  /// A full read learned something about `box`'s shape: older probes yield.
  private func noteRead(_ box: Box) {
    readEvents += 1
    box.lastReadEvent = readEvents
  }

  private func sized(_ key: Key, _ size: CGSize, id: Int) {
    let box = box(key)
    guard isCurrent(box, id) else { return }
    // The current read's header is newer than a probe's 404: the file exists.
    guard box.entry.phase == .loading || box.entry.phase == .missing else { return }
    // One that may be too large to unpack waits for its format to be known.
    guard Double(size.width) * Double(size.height) <= ImageDownsampling.maxWholeRasterPixels else { return }
    noteRead(box)
    let wasMissing = box.entry.phase == .missing
    guard wasMissing || box.entry.size != size else { return }
    let wasOverdue = box.entry.overdue
    mutate(box) { entry in
      entry.phase = .loading
      entry.size = size
    }
    if !wasMissing { Self.trace("image-shape", ["source": "read", "late": wasOverdue]) }
    // The read's validator comes with its file; until then the shape has none.
    sizes.store(size, for: key)
    sizes.store(entityTag: nil, for: key)
  }

  // MARK: - Decoding

  private nonisolated enum Decoded: Equatable, Sendable {
    case picture(UIImage, hasDarkInk: Bool)
    /// More pixels than are safe to unpack.
    case tooLarge
    case unreadable
  }

  private func decode(_ data: Data, bucket: Int) async -> Decoded {
    guard let decoder else { return await Self.decode(data, bucket: bucket, limiter: cache.decodeLimiter) }
    return await decoder(data).map { .picture($0, hasDarkInk: false) } ?? .unreadable
  }

  @concurrent
  private nonisolated static func decode(_ data: Data, bucket: Int, limiter: ThumbnailDecodeLimiter) async -> Decoded {
    guard AgentImageHeader.size(of: data, final: true) != nil else { return .unreadable }
    guard ImageDownsampling.isSafeToDecode(data: data) else {
      return ImageDownsampling.pixelSize(of: data) == nil ? .unreadable : .tooLarge
    }
    return await limiter.withSlot {
      ImageDownsampling.thumbnail(data, maxLongEdge: bucket).map {
        .picture($0, hasDarkInk: ImageDownsampling.hasDarkTransparentInk($0))
      }
    } ?? .unreadable
  }

  private nonisolated struct Kept: Sendable {
    var image: UIImage
    var hasDarkInk: Bool
    var tag: String
  }

  /// The thumbnail of the version last read, when memory has let it go.
  private func keptOnDisk(_ box: Box) async -> Kept? {
    guard box.bucket > 0, let tag = entityTag(for: box.key) else { return nil }
    return await Self.kept(Self.diskKey(box.key, tag: tag, bucket: box.bucket), tag: tag, disk: disk, limiter: cache.decodeLimiter)
  }

  @concurrent
  private nonisolated static func kept(
    _ key: String, tag: String, disk: MediaThumbnailDiskCache, limiter: ThumbnailDecodeLimiter
  ) async -> Kept? {
    guard await limiter.acquire() else { return nil }
    defer { limiter.release() }
    guard let image = await disk.load(key: key) else { return nil }
    return Kept(image: image, hasDarkInk: ImageDownsampling.hasDarkTransparentInk(image), tag: tag)
  }
}
