import CryptoKit
import Foundation
import Synchronization
import UIKit

typealias MediaShape = AgentImageSizeCache.MediaShape

/// Shapes of images and videos read before, so a preview opens at its own
/// shape before anything is read again. Keyed by a hash of the server and path.
///
/// The file is read once, off the main thread, when the cache is made: a view
/// body asks `size(for:)` while it draws, and that only ever reads memory.
nonisolated final class AgentImageSizeCache: Sendable {
  /// What's remembered about an image or video: enough to hold its place, and
  /// for a video to say how long it is and whether it plays.
  struct MediaShape: Equatable, Sendable {
    var size: CGSize
    var duration: Double? = nil
    var isPlayable: Bool? = nil
    /// The ETag it was read under, to revalidate it with.
    var entityTag: String? = nil
  }

  /// Lab runs that keep no transcript on disk keep no shapes either, so one
  /// run never opens with another's.
  static let live = AgentImageSizeCache(
    url: LabTranscriptDiskCache.isDisabled ? nil
      : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "AgentImageSizes.json")
  )
  static let limit = 4_096

  /// The file. `durations` and `playable` came later: older files lack them,
  /// and older builds ignore them.
  private struct Stored: Codable {
    var sizes: [String: [Double]] = [:]
    var order: [String] = []
    var tags: [String: String]? = [:]
    var durations: [String: Double]? = nil
    var playable: [String: Bool]? = nil
  }

  private enum LoadState {
    /// The file hasn't been opened.
    case cold
    /// Being read: what's stored meanwhile is kept, and merged over it.
    case reading
    /// Everything the file held is in memory, so a save loses nothing.
    case ready
  }

  private struct State {
    var shapes = RecencyMap<String, MediaShape>()
    var loadState: LoadState
    /// Forgotten before the file was read: its copy goes too.
    var removed: Set<String> = []

    mutating func trim() {
      while shapes.count > AgentImageSizeCache.limit { shapes.removeOldest() }
    }
  }

  private let url: URL?
  private let state: Mutex<State>
  private let reading = Mutex<Task<Void, Never>?>(nil)
  private let pendingSave = Mutex(false)

  init(url: URL?) {
    self.url = url
    state = Mutex(State(loadState: url == nil ? .ready : .cold))
    warm()
  }

  static var inMemory: AgentImageSizeCache { AgentImageSizeCache(url: nil) }

  /// Reads the shapes remembered on disk, on a utility task, once.
  @discardableResult
  func warm() -> Task<Void, Never>? {
    reading.withLock { reading in
      if let reading { return reading }
      guard url != nil else { return nil }
      let task = Task.detached(priority: .utility) { [self] in readFromDisk() }
      reading = task
      return task
    }
  }

  /// Returns once the shapes on disk are in memory.
  func waitUntilReady() async {
    await warm()?.value
  }

  private static func hash(_ key: AgentImagePreviews.Key) -> String {
    hash("\(key.server)|\(key.path)")
  }

  private static func hash(_ rawKey: String) -> String {
    SHA256.hash(data: Data(rawKey.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: Reading (memory only; a use, but never a save)

  func size(for key: AgentImagePreviews.Key) -> CGSize? { shape(hash: Self.hash(key))?.size }

  func entityTag(for key: AgentImagePreviews.Key) -> String? { shape(hash: Self.hash(key))?.entityTag }

  func shape(for key: AgentImagePreviews.Key) -> MediaShape? { shape(hash: Self.hash(key)) }

  /// The shape stored for any other kind of source, such as a remote URL.
  func shape(forRawKey rawKey: String) -> MediaShape? { shape(hash: Self.hash(rawKey)) }

  private func shape(hash: String) -> MediaShape? {
    state.withLock { $0.shapes.value(forKey: hash) }
  }

  // MARK: Writing

  /// The size alone: what else is known of the file is kept.
  func store(_ size: CGSize, for key: AgentImagePreviews.Key) {
    update(Self.hash(key)) { shape in
      if shape == nil { shape = MediaShape(size: size) } else { shape?.size = size }
    }
  }

  /// The ETag the stored shape belongs to (nil forgets it).
  func store(entityTag: String?, for key: AgentImagePreviews.Key) {
    update(Self.hash(key)) { $0?.entityTag = entityTag }
  }

  func store(shape: MediaShape, for key: AgentImagePreviews.Key) {
    update(Self.hash(key)) { $0 = shape }
  }

  func store(shape: MediaShape, forRawKey rawKey: String) {
    update(Self.hash(rawKey)) { $0 = shape }
  }

  func remove(for key: AgentImagePreviews.Key) {
    update(Self.hash(key)) { $0 = nil }
  }

  func remove(forRawKey rawKey: String) {
    update(Self.hash(rawKey)) { $0 = nil }
  }

  private func update(_ hash: String, _ change: (inout MediaShape?) -> Void) {
    let changed = state.withLock { state -> Bool in
      let old = state.shapes.value(forKey: hash)
      var shape = old
      change(&shape)
      if let size = shape?.size,
         !(size.width > 0 && size.height > 0 && size.width.isFinite && size.height.isFinite) { return false }
      if state.loadState != .ready {
        if shape == nil { state.removed.insert(hash) } else { state.removed.remove(hash) }
      }
      guard shape != old else { return false }
      if let shape { state.shapes.set(shape, forKey: hash) } else { state.shapes.remove(hash) }
      state.trim()
      return true
    }
    if changed { save() }
  }

  // MARK: Disk

  /// The file's shapes arrive under whatever was stored while it was read. The
  /// file is read and decoded outside the lock, so a body asking `size(for:)`
  /// while the launch warm runs never waits on the disk.
  private func readFromDisk() {
    let started = state.withLock { state -> Bool in
      guard state.loadState == .cold else { return false }
      state.loadState = .reading
      return true
    }
    guard started else { return }
    let disk = url.flatMap { try? Data(contentsOf: $0) }
      .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
    let hasPendingWrites = state.withLock { state -> Bool in
      let pending = state.shapes
      let removed = state.removed
      var merged = RecencyMap<String, MediaShape>()
      for hash in disk.order where !removed.contains(hash) {
        guard let shape = Self.shape(hash, in: disk) else { continue }
        merged.set(shape, forKey: hash)
      }
      for hash in pending.keysOldestFirst {
        if let shape = pending.peek(hash) { merged.set(shape, forKey: hash) }
      }
      state.shapes = merged
      state.trim()
      state.removed = []
      state.loadState = .ready
      return !pending.isEmpty || !removed.isEmpty
    }
    // Shapes stored before the file was read are in the file it now holds.
    if hasPendingWrites { save() }
  }

  private static func shape(_ hash: String, in stored: Stored) -> MediaShape? {
    guard let pair = stored.sizes[hash], pair.count == 2, pair[0] > 0, pair[1] > 0 else { return nil }
    return MediaShape(
      size: CGSize(width: pair[0], height: pair[1]),
      duration: stored.durations?[hash],
      isPlayable: stored.playable?[hash],
      entityTag: stored.tags?[hash]
    )
  }

  private static func stored(_ shapes: RecencyMap<String, MediaShape>) -> Stored {
    var stored = Stored(durations: [:], playable: [:])
    stored.order = shapes.keysOldestFirst
    for hash in stored.order {
      guard let shape = shapes.peek(hash) else { continue }
      stored.sizes[hash] = [Double(shape.size.width), Double(shape.size.height)]
      stored.tags?[hash] = shape.entityTag
      // JSON has no infinity or NaN; one would lose the whole file.
      stored.durations?[hash] = shape.duration.flatMap { $0.isFinite ? $0 : nil }
      stored.playable?[hash] = shape.isPlayable
    }
    return stored
  }

  private func save() {
    guard let url else { return }
    // Before the file is read, a save would write away the shapes it holds.
    guard state.withLock({ $0.loadState == .ready }) else { return }
    let scheduled = pendingSave.withLock { pending -> Bool in
      defer { pending = true }
      return !pending
    }
    guard scheduled else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
      pendingSave.withLock { $0 = false }
      let snapshot = state.withLock { $0.shapes }
      do {
        let data = try JSONEncoder().encode(Self.stored(snapshot))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      } catch {
        AppLog.app.error("Image size cache: couldn’t save (\((error as NSError).code))")
      }
    }
  }
}
