import Dependencies
import Foundation
import Synchronization

/// Whether files outside the session's folder exist, from their folder's
/// listing: `GET /api/fs/list?path=<folder>` with no location, so asking never
/// starts one on the server (reading the file itself would).
///
/// A folder can hold tens of thousands of files. The reply is read as it
/// arrives, one entry at a time, and only a 64-bit hash of each name is kept.
/// Files named together share one request, and so do later ones until
/// `forget(server:)`.
actor FolderListingScanner {
  nonisolated enum Presence: Equatable, Sendable {
    case present
    /// The whole folder was read without it, or the folder isn't there.
    case missing
    /// No answer: never a reason to hide a file.
    case indeterminate
  }

  nonisolated struct Folder: Hashable, Sendable {
    /// `/Users/kit/Downloads`, `C:/Users/kit`, or `lnx:/home/kit` on a paired machine.
    var path: String
    var isOnMachine = false

    /// Windows compares names without regard to case.
    var isCaseless: Bool {
      let local = isOnMachine ? MachinePath(path)?.path ?? path : path
      return MachinePath.isDrive(local) || local.hasPrefix("~\\")
    }

    /// The folder holding `target`, and its name there; nil at a root.
    static func holding(_ target: AgentFileReference.Target) -> (folder: Folder, name: String)? {
      if let machine = target.machine {
        guard let parent = machine.parent else { return nil }
        return (Folder(path: parent.query, isOnMachine: true), machine.name)
      }
      let path = target.absolutePath
      guard let slash = path.lastIndex(of: "/") else { return nil }
      let name = String(path[path.index(after: slash)...])
      var folder = String(path[..<slash])
      // `/` and `C:/` keep their separator.
      if folder.isEmpty || folder.hasSuffix(":") { folder += "/" }
      return name.isEmpty ? nil : (Folder(path: folder), name)
    }
  }

  static let maxBytes = 16 * 1024 * 1024
  static let timeout: Duration = .seconds(10)
  /// Cards that appear in the same frames ask in one request.
  static let batchWindow: Duration = .milliseconds(50)
  static let concurrentScans = 2
  /// Names hashed per folder; past it only the files asked about are answered.
  static let maxNames = 32_768
  static let maxFolders = 4
  /// How long "not there" is believed without a new look.
  static let missingLifetime: Duration = .seconds(30)

  private struct Key: Hashable {
    var server: String
    var folder: Folder
  }

  private struct Known {
    var present: Set<UInt64> = []
    var absent: Set<UInt64> = []
    /// Every name in the folder is in `present`.
    var isWhole = false
    var readAt: ContinuousClock.Instant
  }

  private struct Running {
    var id: UUID
    var scan: FolderListingScan
    var task: Task<FolderListingScan.Outcome, Never>
    var waiters = 0
  }

  private var known = RecencyMap<Key, Known>()
  private var running: [Key: Running] = [:]
  private let slots = ThumbnailDecodeLimiter(maxConcurrent: concurrentScans)
  private let memoryWarning = MemoryWarningObserver()
  private let sleep: @Sendable (Duration) async throws -> Void

  init(
    notificationCenter: NotificationCenter = .default,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.sleep = sleep
    memoryWarning.start(center: notificationCenter) { [weak self] in
      Task { [weak self] in await self?.forgetAll() }
    }
  }

  func presence(of target: AgentFileReference.Target, server: OpenCodeServer) async -> Presence {
    guard let (folder, name) = Folder.holding(target) else { return .indeterminate }
    return await presence(of: name, in: folder, server: server)
  }

  func presence(of name: String, in folder: Folder, server: OpenCodeServer) async -> Presence {
    let key = Key(server: server.persistenceID, folder: folder)
    let hash = FolderListingScan.hash(name, caseless: folder.isCaseless)
    if let answer = answer(key, hash) { return answer }
    let (id, task) = join(key, hash: hash, server: server)
    let outcome = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      Task { await self.leave(key, id: id) }
    }
    switch outcome {
    case let .listed(names): return names.found.contains(hash) ? .present : .missing
    case .folderMissing: return .missing
    case .indeterminate: return .indeterminate
    }
  }

  /// Something may have written files there: every folder is read again.
  func forget(server: String) {
    for key in known.keysOldestFirst where key.server == server { known.remove(key) }
    // Reads already under way answer who asked, and nobody after.
    for key in running.keys.filter({ $0.server == server }) { running[key] = nil }
  }

  private func forgetAll() { known.removeAll() }

  private func answer(_ key: Key, _ hash: UInt64) -> Presence? {
    guard let known = known.value(forKey: key) else { return nil }
    if known.present.contains(hash) { return .present }
    guard known.isWhole || known.absent.contains(hash), ContinuousClock.now - known.readAt < Self.missingLifetime else { return nil }
    return .missing
  }

  /// The read under way when it can still answer for `hash`, else one that
  /// starts after it.
  private func join(_ key: Key, hash: UInt64, server: OpenCodeServer) -> (UUID, Task<FolderListingScan.Outcome, Never>) {
    if var current = running[key], current.scan.join(hash) {
      current.waiters += 1
      running[key] = current
      return (current.id, current.task)
    }
    let previous = running[key]?.task
    let id = UUID()
    let scan = FolderListingScan(wanted: [hash], caseless: key.folder.isCaseless)
    let task = Task { () -> FolderListingScan.Outcome in
      _ = await previous?.value
      try? await sleep(Self.batchWindow)
      guard await slots.acquire() else { return .indeterminate }
      defer { slots.release() }
      let outcome = await Self.read(key.folder, server: server, into: scan)
      finish(key, id: id, outcome)
      return outcome
    }
    running[key] = Running(id: id, scan: scan, task: task, waiters: 1)
    return (id, task)
  }

  private func leave(_ key: Key, id: UUID) {
    guard var current = running[key], current.id == id else { return }
    current.waiters -= 1
    running[key] = current
    guard current.waiters <= 0 else { return }
    running[key] = nil
    current.task.cancel()
  }

  private func finish(_ key: Key, id: UUID, _ outcome: FolderListingScan.Outcome) {
    // Forgotten since it started: what it read may be out of date.
    guard running[key]?.id == id else { return }
    running[key] = nil
    let previous = known.peek(key)
    var next = Known(readAt: .now)
    switch outcome {
    case let .listed(names):
      next.present = names.hashes.union(names.found)
      next.isWhole = names.isWhole
      next.absent = names.absent
      // An early stop saw part of the folder; what an earlier one saw still holds.
      if !names.isWhole, next.present.count < Self.maxNames, let previous { next.present.formUnion(previous.present) }
    case .folderMissing:
      next.isWhole = true
    case .indeterminate:
      return
    }
    known.set(next, forKey: key)
    while known.count > Self.maxFolders { known.removeOldest() }
  }

  // MARK: The request

  static func request(_ folder: Folder, server: OpenCodeServer) -> URLRequest? {
    let path = folder.isOnMachine ? "/api/experimental/machine/file/list" : "/api/fs/list"
    guard let url = server.endpoint(path: path, query: [URLQueryItem(name: "path", value: folder.path)]) else { return nil }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    server.authorize(&request)
    return request
  }

  @concurrent
  private static func read(_ folder: Folder, server: OpenCodeServer, into scan: FolderListingScan) async -> FolderListingScan.Outcome {
    guard let request = request(folder, server: server) else { return .indeterminate }
    @Dependency(\.openCodeTransport) var sessions
    let route = await MediaRoute(request, server: server)
    let started = ContinuousClock.now
    let deadline = Task {
      try await Task.sleep(for: timeout)
      scan.stop(.failed(nil))
    }
    defer { deadline.cancel() }
    do {
      let end = try await route.run { try await scan.gate.run(sessions.media.dataTask(with: route.request), delegate: scan) }
      let elapsed = (ContinuousClock.now - started).logSummary
      switch end {
      case let .listed(names):
        route.answered()
        AppLog.network.info("Folder check: \(names.scannedBytes) bytes, whole=\(names.isWhole) after \(elapsed)")
        return .listed(names)
      case .folderMissing:
        route.answered()
        AppLog.network.info("Folder check: no such folder after \(elapsed)")
        return .folderMissing
      case .notThisServer:
        // Something else answers at this address: look for the server again.
        route.failed(.interrupted)
        AppLog.network.notice("Folder check: HTTP 404 without the server’s own error after \(elapsed)")
      case let .status(status):
        AppLog.network.notice("Folder check: HTTP \(status) after \(elapsed)")
      case let .failed(failure):
        route.failed(failure)
        AppLog.network.notice("Folder check: \(failure?.rawValue ?? "no answer") after \(elapsed)")
      }
    } catch {
      if !Task.isCancelled { route.failed(error) }
    }
    return .indeterminate
  }
}

/// One folder's listing as it arrives. It stops as soon as every file asked
/// about has been seen; until it does, more can be asked (`join`).
nonisolated final class FolderListingScan: NSObject, URLSessionDataDelegate, Sendable {
  enum Outcome: Equatable, Sendable {
    case listed(Names)
    case folderMissing
    case indeterminate
  }

  struct Names: Equatable, Sendable {
    /// Every name seen, up to `FolderListingScanner.maxNames`.
    var hashes: Set<UInt64> = []
    /// The names asked about that are there, and those that aren't.
    var found: Set<UInt64> = []
    var absent: Set<UInt64> = []
    /// The listing was read to its end, and `hashes` holds all of it.
    var isWhole = false
    var scannedBytes = 0
  }

  enum End: Equatable, Sendable {
    case listed(Names)
    case folderMissing
    /// A 404 that isn't the server's own.
    case notThisServer
    case status(Int)
    case failed(TransportFailure?)
  }

  private struct State {
    var tokenizer = FolderEntryTokenizer()
    var names = Names()
    /// Asked about and not seen yet.
    var remaining: Set<UInt64>
    var hasOverflowed = false
    var isFinished = false
    var isNotFound = false
    var errorBody = Data()
  }

  let gate = CancellableTaskGate<End>()
  private let state: Mutex<State>
  private let caseless: Bool
  private let maxBytes: Int
  private let maxNames: Int

  init(
    wanted: Set<UInt64>, caseless: Bool,
    maxBytes: Int = FolderListingScanner.maxBytes, maxNames: Int = FolderListingScanner.maxNames
  ) {
    state = Mutex(State(remaining: wanted))
    self.caseless = caseless
    self.maxBytes = maxBytes
    self.maxNames = maxNames
  }

  /// Asks about one more name: false once it's too late to tell.
  func join(_ hash: UInt64) -> Bool {
    state.withLock { state in
      guard !state.isFinished else { return false }
      if state.names.hashes.contains(hash) || state.names.found.contains(hash) {
        state.names.found.insert(hash)
        return true
      }
      if state.remaining.contains(hash) { return true }
      // Names past the limit went by unrecorded, this one perhaps among them.
      guard !state.hasOverflowed else { return false }
      state.remaining.insert(hash)
      return true
    }
  }

  func stop(_ end: End) {
    let isFirst = state.withLock { state -> Bool in
      defer { state.isFinished = true }
      return !state.isFinished
    }
    if isFirst { gate.finish(.success(end)) }
  }

  /// Reads the next bytes; the listing's result once it's decided.
  func consume(_ data: Data) -> End? {
    state.withLock { state -> End? in
      guard !state.isFinished else { return nil }
      state.names.scannedBytes += data.count
      var tokenizer = state.tokenizer
      state.tokenizer = FolderEntryTokenizer()
      tokenizer.feed(data) { path, isFile in
        guard isFile else { return true }
        let hash = Self.hash(path: path, caseless: caseless)
        if state.names.hashes.count < maxNames { state.names.hashes.insert(hash) } else { state.hasOverflowed = true }
        if state.remaining.remove(hash) != nil { state.names.found.insert(hash) }
        return !state.remaining.isEmpty
      }
      state.tokenizer = tokenizer
      let end: End?
      if state.remaining.isEmpty || tokenizer.isComplete {
        state.names.absent = state.remaining
        state.names.isWhole = tokenizer.isComplete && !state.hasOverflowed
        end = .listed(state.names)
      } else if tokenizer.isMalformed || state.names.scannedBytes >= maxBytes {
        end = .failed(nil)
      } else {
        end = nil
      }
      if end != nil { state.isFinished = true }
      return end
    }
  }

  // MARK: Names

  static func hash(_ name: String, caseless: Bool) -> UInt64 {
    hash(path: Array(name.utf8), caseless: caseless)
  }

  /// FNV-1a over the last component. A name outside ASCII is composed first:
  /// macOS may list "é" as two characters where the agent wrote one.
  static func hash(path: [UInt8], caseless: Bool) -> UInt64 {
    let start = path.lastIndex { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.map { $0 + 1 } ?? 0
    let name = path[start...]
    if name.allSatisfy({ $0 < 0x80 }) {
      return fnv(name.lazy.map { caseless && (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 })
    }
    let text = String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping
    return fnv((caseless ? text.lowercased() : text).utf8)
  }

  private static func fnv(_ bytes: some Sequence<UInt8>) -> UInt64 {
    bytes.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
  }

  // MARK: URLSessionDataDelegate

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    if status == 404 {
      // Its body says whether the folder is missing or the server is.
      state.withLock { $0.isNotFound = true }
      completionHandler(.allow)
    } else if (200..<300).contains(status) {
      completionHandler(.allow)
    } else {
      completionHandler(.cancel)
      stop(.status(status))
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let isErrorBody = state.withLock { state -> Bool in
      guard state.isNotFound else { return false }
      state.errorBody.append(data.prefix(max(0, AgentFileError.maxErrorBodyBytes - state.errorBody.count)))
      return true
    }
    if isErrorBody {
      if state.withLock({ $0.errorBody.count >= AgentFileError.maxErrorBodyBytes }) { stopNotFound() }
    } else if let end = consume(data) {
      gate.finish(.success(end))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if state.withLock({ $0.isNotFound }) {
      stopNotFound()
    } else {
      // With no error, the listing ended before its array did: no answer.
      stop(.failed(error.flatMap { TransportFailure($0) }))
    }
  }

  private func stopNotFound() {
    let body = state.withLock { $0.errorBody }
    stop(AgentFileError.isAuthoritativeNotFound(status: 404, body: body) ? .folderMissing : .notThisServer)
  }
}

/// Finds the entries of `{"data": [{"path": …, "type": …}]}` in JSON that
/// arrives in pieces, holding one entry's text at a time.
nonisolated struct FolderEntryTokenizer: Sendable {
  /// The `data` array was read to its end.
  private(set) var isComplete = false
  private(set) var isMalformed = false

  private enum Field { case data, path, type, other }
  private enum Escape: Equatable { case none, started, unicode(digits: Int) }

  private static let maxDepth = 64
  private static let maxTextBytes = 64 * 1024

  /// Open `{` and `[`, outermost first.
  private var open: [UInt8] = []
  private var expectsKey = false
  private var field: Field = .other
  private var isInData = false
  private var path: [UInt8] = []
  private var isFile = false

  private var isInString = false
  private var keepsText = false
  private var text: [UInt8] = []
  private var escape: Escape = .none
  private var unit: UInt32 = 0
  private var highSurrogate: UInt32?

  private var isInEntry: Bool { isInData && open.count == 3 }

  /// `entry` returns false to stop there.
  mutating func feed(_ data: Data, entry: (_ path: [UInt8], _ isFile: Bool) -> Bool) {
    data.withUnsafeBytes { bytes in
      for byte in bytes {
        guard !isComplete, !isMalformed else { return }
        if isInString {
          string(byte)
        } else if !structure(byte, entry: entry) {
          return
        }
      }
    }
  }

  private mutating func structure(_ byte: UInt8, entry: (_ path: [UInt8], _ isFile: Bool) -> Bool) -> Bool {
    switch byte {
    case UInt8(ascii: "\""):
      isInString = true
      text.removeAll(keepingCapacity: true)
      keepsText = expectsKey ? open.count == 1 || isInEntry : isInEntry && field != .other
    case UInt8(ascii: "{"):
      push(byte)
      expectsKey = true
      field = .other
      if isInEntry {
        path.removeAll(keepingCapacity: true)
        isFile = false
      }
    case UInt8(ascii: "["):
      if open.isEmpty { isMalformed = true }
      if open.count == 1, field == .data { isInData = true }
      push(byte)
      expectsKey = false
    case UInt8(ascii: "}"):
      let endsEntry = isInEntry
      pop(UInt8(ascii: "{"))
      field = .other
      expectsKey = false
      if endsEntry, !isMalformed, !path.isEmpty { return entry(path, isFile) }
    case UInt8(ascii: "]"):
      pop(UInt8(ascii: "["))
      field = .other
      if isInData, open.count == 1, !isMalformed { isComplete = true }
    case UInt8(ascii: ","):
      expectsKey = open.last == UInt8(ascii: "{")
      field = .other
    case UInt8(ascii: ":"):
      expectsKey = false
    default:
      // Anything before the object isn't JSON (a sign-in page, say).
      if open.isEmpty, ![0x20, 0x09, 0x0A, 0x0D].contains(byte) { isMalformed = true }
    }
    return true
  }

  private mutating func push(_ byte: UInt8) {
    guard open.count < Self.maxDepth else { return isMalformed = true }
    open.append(byte)
  }

  private mutating func pop(_ byte: UInt8) {
    if open.popLast() != byte { isMalformed = true }
  }

  private mutating func string(_ byte: UInt8) {
    switch escape {
    case .none:
      if byte == UInt8(ascii: "\"") {
        endString()
      } else if byte == UInt8(ascii: "\\") {
        escape = .started
      } else {
        append(byte)
      }
    case .started:
      escape = .none
      switch byte {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): append(byte)
      case UInt8(ascii: "b"): append(0x08)
      case UInt8(ascii: "f"): append(0x0C)
      case UInt8(ascii: "n"): append(0x0A)
      case UInt8(ascii: "r"): append(0x0D)
      case UInt8(ascii: "t"): append(0x09)
      case UInt8(ascii: "u"):
        unit = 0
        escape = .unicode(digits: 0)
      default: isMalformed = true
      }
    case let .unicode(digits):
      guard let value = Self.hex(byte) else { return isMalformed = true }
      unit = unit << 4 | value
      guard digits == 3 else { return escape = .unicode(digits: digits + 1) }
      escape = .none
      endUnicode()
    }
  }

  private static func hex(_ byte: UInt8) -> UInt32? {
    switch byte {
    case 0x30...0x39: UInt32(byte - 0x30)
    case 0x41...0x46: UInt32(byte - 0x41 + 10)
    case 0x61...0x66: UInt32(byte - 0x61 + 10)
    default: nil
    }
  }

  /// UTF-16 code units: a character past U+FFFF comes as two.
  private mutating func endUnicode() {
    switch unit {
    case 0xD800...0xDBFF:
      flushSurrogate()
      highSurrogate = unit
    case 0xDC00...0xDFFF:
      if let high = highSurrogate {
        highSurrogate = nil
        append(scalar: 0x10000 + (high - 0xD800) << 10 + (unit - 0xDC00))
      } else {
        append(scalar: 0xFFFD)
      }
    default:
      flushSurrogate()
      append(scalar: unit)
    }
  }

  private mutating func flushSurrogate() {
    guard highSurrogate != nil else { return }
    highSurrogate = nil
    append(scalar: 0xFFFD)
  }

  private mutating func append(scalar: UInt32) {
    guard keepsText, let scalar = Unicode.Scalar(scalar) else { return }
    text.append(contentsOf: Array(String(Character(scalar)).utf8))
  }

  private mutating func append(_ byte: UInt8) {
    guard keepsText else { return }
    flushSurrogate()
    guard text.count < Self.maxTextBytes else { return isMalformed = true }
    text.append(byte)
  }

  private mutating func endString() {
    flushSurrogate()
    isInString = false
    if expectsKey {
      field = keepsText ? key() : .other
    } else if keepsText {
      switch field {
      case .path: path = text
      case .type: isFile = text.elementsEqual("file".utf8)
      default: break
      }
    }
  }

  private func key() -> Field {
    if open.count == 1 { return text.elementsEqual("data".utf8) ? .data : .other }
    if text.elementsEqual("path".utf8) { return .path }
    return text.elementsEqual("type".utf8) ? .type : .other
  }
}
