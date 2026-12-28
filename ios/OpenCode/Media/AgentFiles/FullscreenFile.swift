import AVFoundation
import Combine
import Dependencies
import SwiftUI
import Synchronization

/// A file target, resolved against the document or session that opened it.
nonisolated struct ViewerFile: Equatable, Sendable {
  var reference: AgentFileReference
  var directory: String?
  var serverHome: String? = nil
  var fallbackPaths: [String] = []
  var resolvedTarget: AgentFileReference.Target? = nil

  var target: AgentFileReference.Target? { resolvedTarget ?? reference.target(in: directory, home: serverHome) }

  /// What was attempted, for an actionable "File Not Found" description.
  var triedPath: String { target?.absolutePath ?? reference.path }

  /// The open file's own folder: a document's relative links and images
  /// resolve against it.
  var fileDirectory: String? {
    target.map { ($0.absolutePath as NSString).deletingLastPathComponent }
  }

  /// "opencode-ios/OpenCode", "~/Downloads", or "/tmp": where it lives.
  var locationLabel: String? {
    guard let target else { return nil }
    let parent = (target.absolutePath as NSString).deletingLastPathComponent
    // A Windows target's absolute path is normalized; compare it with the
    // directory normalized the same way.
    let directory = AgentFileReference.comparableDirectory(self.directory)
    if let directory, parent == directory || parent.hasPrefix(directory + "/") {
      let project = (directory as NSString).lastPathComponent
      return parent == directory ? project : project + parent.dropFirst(directory.count)
    }
    if let home = AgentFileReference.home(from: self.directory) ?? serverHome.flatMap({ AgentFileReference.comparableDirectory($0) }),
       parent == home || parent.hasPrefix(home + "/") {
      return "~" + parent.dropFirst(home.count)
    }
    return parent
  }

  /// The reducer consumes ordered transfer events; cancellation stops the transfer.
  func phases(
    server: OpenCodeServer,
    confirmedSize: Int64?,
    export: Bool = false,
    allowStreaming: Bool = true,
    confirmationBytes: Int64 = AgentFileLoader.confirmationBytes
  ) -> AsyncStream<Phase> {
    AsyncStream { continuation in
      let work = Task {
        defer { continuation.finish() }
        do {
          if export {
            let url = try await download(server: server, maxBytes: nil, reuseStreamCache: true) { received, expected in
              continuation.yield(.downloading(received: received, expected: expected))
            }
            continuation.yield(.ready(.quickLook(url), localURL: url))
          } else {
            try await open(
              server: server,
              confirmedSize: confirmedSize,
              allowStreaming: allowStreaming,
              confirmationBytes: confirmationBytes
            ) { continuation.yield($0) }
          }
        } catch {
          if !Task.isCancelled {
            if let fileError = error as? AgentFileError {
              continuation.yield(.failed(fileError))
            } else {
              AppLog.network.error("File open failed: \(OpenCodeClient.logDescription(error))")
              continuation.yield(.failed(.network(AgentFileError.downloadFailedMessage)))
            }
          }
        }
      }
      continuation.onTermination = { _ in work.cancel() }
    }
  }

  /// "Downloading 1.2 MB of 3.1 MB"; before the first bytes, just the size.
  nonisolated static func progressText(received: Int64, expected: Int64?) -> String {
    let total = expected.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
    guard received > 0 else { return total.map { "Downloading \($0)" } ?? "Downloading…" }
    let done = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
    return total.map { "Downloading \(done) of \($0)" } ?? "Downloading \(done)"
  }

  /// Blob originals use the same authenticated route as the transcript chip, never `/api/fs/read`.
  private func original(server: OpenCodeServer) -> (request: URLRequest, cacheKey: String)? {
    if let blob = reference.movieBlob {
      guard let request = MediaReferenceResolver.originalRequest(server: server, hash: blob.hash) else { return nil }
      return (request, OpenCodeMediaReference.uri(forHash: blob.hash))
    }
    guard let target, let request = server.fileReadRequest(target) else { return nil }
    return (request, target.absolutePath)
  }

  /// The copy already downloaded to Caches, for a file that doesn't stream
  /// (not video or audio) and isn't a media blob.
  func cachedCopy(server: OpenCodeServer) -> URL? {
    guard !reference.kind.isTimeBased, reference.movieBlob == nil, let (_, key) = original(server: server) else { return nil }
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: key, name: reference.name)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  /// The copy of a video or recording already downloaded, whatever has become
  /// of the server's own since.
  func downloadedCopy(server: OpenCodeServer) -> URL? {
    guard let (_, key) = original(server: server) else { return nil }
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: key, name: reference.name)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  /// Canonical key component for `VideoStreamCache` (shared across anchored
  /// and direct-parent reads of the same file).
  func streamCacheSource(server: OpenCodeServer) -> String? {
    original(server: server)?.cacheKey
  }

  /// A complete, contiguous file already in `VideoStreamCache` for `probe`'s
  /// exact version, for instant zero-IPC `AVPlayer(url:)` playback.
  func completeStreamURL(server: OpenCodeServer, probe: AgentFileProbe) -> URL? {
    @Dependency(\.videoStreamCache) var cache
    guard cache.isEnabled, let source = streamCacheSource(server: server),
          let tag = VideoStreamCache.normalizedTag(reference.movieBlob?.hash ?? probe.entityTag)
    else { return nil }
    let key = VideoStreamCache.cacheKey(serverID: server.persistenceID, source: source, entityTag: tag)
    return cache.completeFileURL(key: key, expectedLength: probe.size)
  }

  /// Pins a complete `VideoStreamCache` entry while `AVPlayer(url:)` opens it.
  func pinCompleteStream(server: OpenCodeServer, probe: AgentFileProbe) -> VideoStreamCache.Lease? {
    @Dependency(\.videoStreamCache) var cache
    guard cache.isEnabled, let source = streamCacheSource(server: server),
          let total = probe.size, total > 0,
          let tag = VideoStreamCache.normalizedTag(reference.movieBlob?.hash ?? probe.entityTag)
    else { return nil }
    let key = VideoStreamCache.cacheKey(serverID: server.persistenceID, source: source, entityTag: tag)
    guard cache.completeFileURL(key: key, expectedLength: total) != nil else { return nil }
    return cache.open(key: key, totalLength: total, entityTag: tag, mime: probe.mime, fileName: reference.name)
  }

  /// Reads the file range by range as it plays, holding it to the version
  /// `probe` found and sharing `VideoStreamCache` across poster and playback.
  func streamingLoader(
    request: URLRequest, server: OpenCodeServer, probe: AgentFileProbe,
    mode: StreamingFileLoader.Mode = .playback, trustsMetadata: Bool = true,
    durationHint: TimeInterval? = nil
  ) -> StreamingFileLoader {
    @Dependency(\.videoStreamCache) var cache
    return StreamingFileLoader(
      request: request, server: server, mime: reference.movieBlob?.mime ?? probe.mime, fileName: reference.name,
      entityTag: probe.entityTag, totalLength: probe.size,
      cache: cache, cacheSource: streamCacheSource(server: server),
      mode: mode, trustsMetadata: trustsMetadata, durationHint: durationHint
    )
  }

  /// Expands a leading `~/` against the server's default directory when needed and
  /// returns the updated file plus its authenticated read request.
  func resolveRequest(
    server: OpenCodeServer,
    client: OpenCodeClient,
    onResolved: @Sendable (AgentFileReference.Target) -> Void = { _ in }
  ) async throws -> (file: ViewerFile, request: URLRequest) {
    var activeFile = self
    if activeFile.original(server: server) == nil, reference.isTildePath {
      let defaultDir = await client.defaultDirectory(server)
      try Task.checkCancellation()
      if let home = AgentFileReference.home(from: defaultDir),
         let resolved = reference.target(in: directory, home: home) {
        activeFile.serverHome = home
        activeFile.resolvedTarget = resolved
        onResolved(resolved)
      } else if let directory {
        // Last resort when the server runs under a custom $HOME outside /Users, /home, or /root:
        // newer V2 servers expand a leading ~/ server-side in fs.read.
        let serverExpanded = AgentFileReference.Target(location: directory, relativePath: reference.path, absolutePath: reference.path)
        activeFile.resolvedTarget = serverExpanded
        onResolved(serverExpanded)
      }
    }
    guard let (direct, _) = activeFile.original(server: server) else {
      AppLog.network.notice("File open unreadable: tilde=\(reference.isTildePath) relative=\(reference.isRelativeForFallback)")
      throw AgentFileError.unreadable
    }
    if reference.movieBlob == nil, let target = activeFile.target,
       let pair = await AgentFileLoader.readRequests(for: target, in: directory, server: server) {
      return (activeFile, pair.primary)
    }
    return (activeFile, direct)
  }

  /// Probes `request`, falling back on 404 to matching transcript tool targets and
  /// a unique `/api/fs/find` hit for relative paths (shared by fullscreen and inline audio).
  func probeWithFallback(
    request: URLRequest,
    server: OpenCodeServer,
    client: OpenCodeClient,
    onResolved: @Sendable (AgentFileReference.Target) -> Void = { _ in }
  ) async throws -> (file: ViewerFile, request: URLRequest, probe: AgentFileProbe) {
    var activeFile = self
    do {
      let probe = try await AgentFileLoader.probe(request, server: server)
      return (activeFile, request, probe)
    } catch AgentFileError.notFound {
      // A widened location root refuses symlinks whose realpath leaves it
      // (e.g. ~/content -> /Volumes/…): retry once against the parent folder.
      if reference.movieBlob == nil, let target = activeFile.target,
         let direct = server.fileReadRequest(target), direct.url != request.url,
         let probe = try? await AgentFileLoader.probe(direct, server: server) {
        return (activeFile, direct, probe)
      }
      guard reference.isRelativeForFallback && activeFile.target?.machine == nil else {
        throw AgentFileError.notFound
      }
      guard let fallback = try await activeFile.probeRelativeFallback(server: server, client: client) else {
        throw AgentFileError.notFound
      }
      activeFile.resolvedTarget = fallback.target
      onResolved(fallback.target)
      return (activeFile, fallback.request, fallback.probe)
    }
  }

  private func open(
    server: OpenCodeServer,
    confirmedSize: Int64?,
    allowStreaming: Bool = true,
    confirmationBytes: Int64 = AgentFileLoader.confirmationBytes,
    update: @escaping @Sendable (Phase) -> Void
  ) async throws {
    @Dependency(\.openCodeClient) var client
    var (activeFile, request) = try await resolveRequest(server: server, client: client) { update(.resolved($0)) }
    // A file opened again shows its copy at once (no probe or download wait),
    // then one conditional read asks whether it changed: 304 keeps what's
    // shown, a changed file replaces it, a 404 says Not found, and an offline
    // failure keeps the copy.
    if confirmedSize == nil, let copy = activeFile.cachedCopy(server: server) {
      let cached = await activeFile.content(at: copy, update: update)
      try Task.checkCancellation()
      update(.ready(cached, localURL: copy))
      let before = Self.modified(copy)
      let cachedSize = Int64((try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      let url: URL
      do {
        url = try await activeFile.download(server: server, maxBytes: max(cachedSize, confirmationBytes)) { _, _ in }
      } catch AgentFileError.notFound {
        try Task.checkCancellation()
        update(.failed(.notFound))
        return
      } catch let AgentFileError.exceededLimit(bytes) {
        try Task.checkCancellation()
        update(.confirmLarge(size: bytes))
        return
      } catch {
        try Task.checkCancellation()
        return
      }
      try Task.checkCancellation()
      if Self.modified(url) != before {
        let refreshed = await activeFile.content(at: url, update: update)
        try Task.checkCancellation()
        update(.ready(refreshed, localURL: url))
      }
      return
    }
    let expectedSize: Int64?
    if let confirmedSize {
      expectedSize = confirmedSize > 0 ? confirmedSize : nil
    } else {
      let probed = try await activeFile.probeWithFallback(request: request, server: server, client: client) { update(.resolved($0)) }
      activeFile = probed.file
      request = probed.request
      let probe = probed.probe
      try Task.checkCancellation()
      if allowStreaming, reference.kind.isTimeBased, probe.supportsRanges {
        if let lease = activeFile.pinCompleteStream(server: server, probe: probe) {
          let playback = await FilePlayback(player: AVPlayer(url: lease.entry.dataURL), cacheLease: lease)
          update(.ready(.player(playback), localURL: nil))
          return
        }
        let duration = VideoPosterLoader.remembered(activeFile.reference, server: server, directory: activeFile.directory)?.duration
        let loader = activeFile.streamingLoader(request: request, server: server, probe: probe, mode: .playback, trustsMetadata: true, durationHint: duration)
        guard let asset = loader.makeAsset() else {
          loader.invalidate()
          throw AgentFileError.unreadable
        }
        let playback = await FilePlayback(player: AVPlayer(playerItem: AVPlayerItem(asset: asset)), loader: loader)
        update(.ready(.player(playback), localURL: nil))
        return
      }
      let size = [reference.movieBlob?.byteCount, probe.size].compactMap { $0 }.filter { $0 >= 0 }.max()
      if reference.movieBlob != nil && size == nil { throw AgentFileError.unreadable }
      if let size, size > confirmationBytes {
        update(.confirmLarge(size: size))
        return
      }
      expectedSize = size
    }
    update(.downloading(received: 0, expected: expectedSize))
    let url: URL
    do {
      url = try await activeFile.download(server: server, maxBytes: confirmedSize == nil ? confirmationBytes : nil) { received, expected in
        update(.downloading(received: received, expected: expected ?? expectedSize))
      }
    } catch let AgentFileError.exceededLimit(bytes) {
      try Task.checkCancellation()
      update(.confirmLarge(size: bytes))
      return
    }
    try Task.checkCancellation()
    if reference.kind == .text, AgentTextDocument.markdownExtensions.contains(AttachmentFileType.fileExtension(reference.name)) {
      update(.opening)
    }
    let content = await activeFile.content(at: url, update: update)
    try Task.checkCancellation()
    update(.ready(content, localURL: url))
  }

  private func probeRelativeFallback(
    server: OpenCodeServer,
    client: OpenCodeClient
  ) async throws -> (target: AgentFileReference.Target, request: URLRequest, probe: AgentFileProbe)? {
    let directPath = target?.absolutePath
    let toolTargets = AgentFileLookup.matchingToolTargets(
      for: reference,
      in: directory,
      home: serverHome,
      candidates: fallbackPaths,
      excluding: directPath,
      maxCount: 2
    )
    for candidate in toolTargets {
      try Task.checkCancellation()
      guard let candidateRequest = server.fileReadRequest(candidate) else { continue }
      do {
        let probe = try await AgentFileLoader.probe(candidateRequest, server: server)
        AppLog.network.notice("File fallback matched tool path: insideSession=\(AgentImagePlan.isInside(candidate, directory: directory))")
        return (candidate, candidateRequest, probe)
      } catch AgentFileError.notFound {
        continue
      }
    }
    guard let directory else { return nil }
    try Task.checkCancellation()
    let query = AgentFileLookup.normalizedRelative(reference.path)
    let found = try? await NetworkRetry.$policy.withValue(.once) {
      try await client.findFiles(server, directory, query, AgentFileCheckClient.findLimit)
    }
    try Task.checkCancellation()
    guard let files = found,
          let unique = AgentFileLookup.uniqueFindMatch(for: reference, in: files, directory: directory),
          unique.absolutePath != directPath,
          let uniqueRequest = server.fileReadRequest(unique)
    else { return nil }
    do {
      let probe = try await AgentFileLoader.probe(uniqueRequest, server: server)
      AppLog.network.notice("File fallback matched unique find result")
      return (unique, uniqueRequest, probe)
    } catch AgentFileError.notFound {
      return nil
    }
  }

  private func content(at url: URL, update: @Sendable (Phase) -> Void) async -> Content {
    switch reference.kind {
    case .video, .audio:
      return await .player(FilePlayback(player: AVPlayer(url: url)))
    case .image:
      return await Self.loadImage(at: url).map(Content.image) ?? .quickLook(url)
    case .text:
      return await Self.loadTextContent(at: url, fileName: reference.name, focusLine: reference.line, update: update) ?? .quickLook(url)
    case .pdf, .document:
      return .quickLook(url)
    }
  }

  private static func modified(_ url: URL) -> Date? {
    try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
  }

  func download(
    server: OpenCodeServer,
    maxBytes: Int64? = AgentFileLoader.confirmationBytes,
    reuseStreamCache: Bool = false,
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> URL {
    guard let (direct, key) = original(server: server) else { throw AgentFileError.unreadable }
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: key, name: reference.name)
    if reuseStreamCache, reference.kind.isTimeBased {
      @Dependency(\.videoStreamCache) var cache
      @Dependency(\.openCodeClient) var client
      if cache.isEnabled {
        let (resolved, initial) = try await resolveRequest(server: server, client: client)
        let probed = try await resolved.probeWithFallback(request: initial, server: server, client: client)
        if let maxBytes, let size = probed.probe.size, size > maxBytes {
          throw AgentFileError.exceededLimit(bytes: size)
        }
        if let source = probed.file.streamCacheSource(server: server),
           let materialized = try await StreamingFileLoader.materialize(
             request: probed.request, server: server, source: source, probe: probed.probe,
             fileName: reference.name, to: url, cache: cache, progress: progress
           ) {
          return materialized
        }
      }
    }
    if reference.movieBlob == nil, let target,
       let pair = await AgentFileLoader.readRequests(for: target, in: directory, server: server) {
      do {
        return try await AgentFileLoader.download(pair.primary, to: url, server: server, maxBytes: maxBytes, progress: progress)
      } catch AgentFileError.notFound {
        guard let fallback = pair.fallback else { throw AgentFileError.notFound }
        return try await AgentFileLoader.download(fallback, to: url, server: server, maxBytes: maxBytes, progress: progress)
      }
    }
    return try await AgentFileLoader.download(direct, to: url, server: server, maxBytes: maxBytes, progress: progress)
  }

  nonisolated enum Content: Equatable, Sendable {
    case player(FilePlayback)
    /// Shown like a transcript image: zoomable, dragged down to dismiss.
    case image(UIImage)
    case quickLook(URL)
    case text(AgentTextDocument)
    /// Rendered like a reply, with the source a toggle away.
    case markdown(AgentMarkdownDocument, source: AgentTextDocument)
  }

  nonisolated enum Phase: Equatable, Sendable {
    case opening
    case preparingPreview(AgentTextDocument)
    case resolved(AgentFileReference.Target)
    case downloading(received: Int64, expected: Int64?)
    case confirmLarge(size: Int64?)
    /// `localURL` is the downloaded copy, for Share; nil while streaming.
    case ready(Content, localURL: URL?)
    case failed(AgentFileError)
  }

  /// Decoded here, at most `ImageDownsampling.viewerMaxPixels`: a huge
  /// render or panorama never takes hundreds of megabytes. Share sends the
  /// file itself, at full size.
  @concurrent
  static func loadImage(at url: URL) async -> UIImage? {
    ImageDownsampling.viewerImage(contentsOf: url)
  }

  @concurrent
  static func loadTextContent(
    at url: URL,
    fileName: String,
    focusLine: Int?,
    update: @Sendable (Phase) -> Void = { _ in }
  ) async -> Content? {
    autoreleasepool {
      guard !Task.isCancelled, var source = AgentFileLoader.readText(at: url) else { return nil }
      let markdown = AgentTextDocument.markdownExtensions.contains(AttachmentFileType.fileExtension(fileName))
      if markdown, source.utf8.contains(13) {
        source = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
      }
      let document = AgentTextDocument(source: source, fileName: fileName, focusLine: focusLine)
      guard markdown else { return .text(document) }
      guard !Task.isCancelled else { return nil }
      if focusLine != nil { update(.preparingPreview(document)) }
      guard let preview = AgentMarkdownDocument(source: source) else {
        return Task.isCancelled ? nil : .text(document)
      }
      return .markdown(preview, source: document)
    }
  }
}

/// The lifetime of one playback and its audio session follows the loaded content.
@MainActor @Observable final class FilePlayback: Equatable {
  nonisolated static func == (lhs: FilePlayback, rhs: FilePlayback) -> Bool { lhs === rhs }

  /// The holder keeping the audio session, reachable from `deinit`.
  private nonisolated final class HolderBox: Sendable {
    private let holder = Mutex<AudioSessionOwner.Holder?>(nil)

    var current: AudioSessionOwner.Holder? { holder.withLock { $0 } }
    func hold(_ new: AudioSessionOwner.Holder) { holder.withLock { $0 = new } }

    func take() -> AudioSessionOwner.Holder? {
      holder.withLock { holder in
        defer { holder = nil }
        return holder
      }
    }

    /// Forgets `old`, unless another has taken its place.
    func forget(_ old: AudioSessionOwner.Holder) {
      holder.withLock { if $0 === old { $0 = nil } }
    }
  }

  let player: AVPlayer
  let loader: StreamingFileLoader?
  private let cacheLease: VideoStreamCache.Lease?
  private(set) var isItemReady = false
  private(set) var failure: AgentFileError?
  /// The item can play, and says what tracks it has.
  @ObservationIgnored var onReady: (@MainActor () -> Void)?
  /// The item failed. Called once, on a later turn.
  @ObservationIgnored var onFailure: (@MainActor (AgentFileError) -> Void)?
  /// A call, dictation or another clip took the audio session.
  @ObservationIgnored var onSuperseded: (@MainActor () -> Void)?
  @ObservationIgnored private var observations = Set<AnyCancellable>()
  @ObservationIgnored private var activationToken = 0
  private let holders = HolderBox()
  private let audio: MediaPlaybackAudio
  private let sessionOwner: AudioSessionOwner

  /// `autoplays` starts it at once, taking the audio session unless it's
  /// muted. `pausesInlineMedia` stops whatever the transcript is playing.
  init(
    player: AVPlayer,
    loader: StreamingFileLoader? = nil,
    cacheLease: VideoStreamCache.Lease? = nil,
    audio: MediaPlaybackAudio? = nil,
    autoplays: Bool = true,
    pausesInlineMedia: Bool = true,
    owner: AudioSessionOwner? = nil
  ) {
    @Dependency(\.audioSessionOwner) var defaultOwner
    @Dependency(\.mediaPlaybackAudio) var defaultAudio
    if pausesInlineMedia {
      @Dependency(\.inlineAudioPlayer) var inlineAudio
      @Dependency(\.inlineVideoPlayer) var inlineVideo
      inlineAudio.pause()
      inlineVideo.pause()
    }
    self.player = player
    self.loader = loader
    self.cacheLease = cacheLease
    self.audio = audio ?? defaultAudio
    sessionOwner = owner ?? defaultOwner
    // An Apple TV fetches the address itself: it can't read our own scheme.
    player.allowsExternalPlayback = loader == nil
    player.publisher(for: \.currentItem)
      .map { @Sendable item in
        item?.publisher(for: \.status).eraseToAnyPublisher() ?? Just(.unknown).eraseToAnyPublisher()
      }
      .switchToLatest()
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          // A queued notification may belong to the previous item.
          let status = self.player.currentItem?.status
          let ready = status == .readyToPlay
          if isItemReady != ready {
            isItemReady = ready
            if ready { onReady?() }
          }
          if status == .failed, self.failure == nil {
            let failure = Self.playbackFailure(itemError: self.player.currentItem?.error, loader: self.loader)
            self.failure = failure
            onFailure?(failure)
          }
        }
      }
      .store(in: &observations)
    if loader != nil {
      player.publisher(for: \.timeControlStatus)
        .sink { @Sendable [weak self] _ in
          Task { @MainActor [weak self] in self?.pushLoaderHint() }
        }
        .store(in: &observations)
      let hintTask = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(500))
          guard !Task.isCancelled, let self else { return }
          self.pushLoaderHint()
        }
      }
      AnyCancellable { hintTask.cancel() }.store(in: &observations)
    }
    if autoplays { play() }
  }

  private func pushLoaderHint() {
    guard let loader else { return }
    let item = player.currentItem
    let rawDuration = item?.duration
    let duration = (rawDuration?.isNumeric == true && (rawDuration?.seconds ?? 0) > 0) ? rawDuration?.seconds : nil
    let rawTime = item?.currentTime()
    let fraction: Double? = if let duration, let rawTime, rawTime.isNumeric { rawTime.seconds / duration } else { nil }
    let status = player.timeControlStatus
    loader.updatePlayback(
      fraction: fraction,
      isPaused: status == .paused,
      isWaiting: status == .waitingToPlayAtSpecifiedRate,
      duration: duration
    )
  }

  /// Starts the player, taking the audio session first unless it's muted.
  func play() {
    guard !player.isMuted else { return audio.play(player) }
    setAudioActive(true) { [weak self] in
      guard let self else { return }
      audio.play(player)
    }
  }

  /// Takes the audio session (true) or gives it up (false), off the main
  /// thread, then runs `then` back on it. Only the latest call's `then` runs,
  /// so quick plays, pauses and mutes can't overtake each other. A call or
  /// dictation already holding the session keeps its category.
  func setAudioActive(_ active: Bool, then: (@MainActor @Sendable () -> Void)? = nil) {
    activationToken &+= 1
    let token = activationToken
    let finish: @Sendable () -> Void = { [weak self] in
      guard let then else { return }
      Task { @MainActor [weak self] in
        guard let self, activationToken == token else { return }
        then()
      }
    }
    guard active else {
      guard let holder = holders.take() else { return finish() }
      return audio.perform {
        holder.release()
        finish()
      }
    }
    let holder = holders.current ?? makeHolder()
    audio.perform { [holders, audio, sessionOwner] in
      do {
        try holder.activate { try audio.activate(sessionOwner.activeCount > 1) }
      } catch {
        // Released for good: the next activation needs a new one.
        holders.forget(holder)
        holder.release()
      }
      finish()
    }
  }

  private func makeHolder() -> AudioSessionOwner.Holder {
    let identity = UUID()
    let holder = sessionOwner.holder(deactivate: audio.deactivate, onSuperseded: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, holderIdentity == identity, holders.current != nil else { return }
        onSuperseded?()
      }
    })
    holderIdentity = identity
    holders.hold(holder)
    return holder
  }

  /// The holder in `holders`: one already given up has nothing to say.
  @ObservationIgnored private var holderIdentity: UUID?

  /// Maps an `AVPlayerItem` failure and any `StreamingFileLoader` status rejection
  /// into a sanitized `AgentFileError`, logging the underlying error description safely.
  nonisolated static func playbackFailure(
    itemError: (any Error)?,
    loader: StreamingFileLoader?,
    logPrefix: String = "File playback failed"
  ) -> AgentFileError {
    if let loaderError = loader?.failureError {
      return loaderError
    }
    if let fileError = itemError as? AgentFileError {
      return fileError
    }
    let streaming = loader != nil
    if let itemError {
      AppLog.network.error("\(logPrefix): streaming=\(streaming) \(OpenCodeClient.logDescription(itemError))")
    } else {
      AppLog.network.error("\(logPrefix): streaming=\(streaming)")
    }
    return .network(AgentFileError.playbackFailedMessage)
  }

  nonisolated deinit {
    player.pause()
    loader?.invalidate()
    cacheLease?.release()
    if let holder = holders.take() { audio.perform { holder.release() } }
  }
}
