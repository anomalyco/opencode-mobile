import AVFoundation
import ComposableArchitecture
import Foundation
import Synchronization

// Remote dictation: the opt-in server transcription path. Everything here is
// nonisolated so it runs off the main actor, like DictationClient's live path.

nonisolated let remoteDictationRequestTimeout: Duration = .seconds(120)
nonisolated let remoteDictationFinishTimeout: Duration = .seconds(130)
nonisolated let remoteDictationNoServerMessage = "Connect to an OpenCode server to use remote dictation."
nonisolated let remoteDictationFailedMessage = "Couldn’t transcribe dictation."

nonisolated struct DictationContext: Equatable, Sendable {
  var server: OpenCodeServer? = nil
  var directory: String? = nil
  var turns: [TranscriptionTurn] = []
  var draft: String = ""
}

nonisolated struct FailedDictationRecording: Equatable, Sendable {
  var audioFile: String
  var delivery: OpenCodeDelivery?
  var base: String
  var sessionID: String?
  var isAnsweringRequest: Bool
  var directory: String?
  var draft: String
  var requestID: String? = nil
}

nonisolated enum DictationRetryCancelID: Hashable, Sendable {
  case retry
}

nonisolated func remoteDictationAudioFormat() -> AVAudioFormat {
  AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
}

/// WAV files kept for a manual retry after remote transcription fails. Lives in
/// Caches, so the system may purge it; a missing file reports retryMissing.
nonisolated struct DictationRetryAudioClient: Sendable {
  var save: @Sendable (Data) async -> String?
  var read: @Sendable (String) async -> Data?
  var delete: @Sendable (String) async -> Void
  var clearAll: @Sendable () async -> Void

  static func disk(directory: URL) -> Self {
    let created = Mutex<Set<String>>([])
    return Self(
      save: { data in
        let fileManager = FileManager.default
        do {
          try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
          let file = directory.appending(path: "\(UUID().uuidString).wav", directoryHint: .notDirectory)
          let name = file.lastPathComponent
          created.withLock { _ = $0.insert(name) }
          do {
            try data.write(to: file, options: .atomic)
            return file.path
          } catch {
            created.withLock { _ = $0.remove(name) }
            throw error
          }
        } catch {
          logDictationRetryFileError("Couldn’t save dictation retry audio", error)
          return nil
        }
      },
      read: { path in
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        do {
          return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
          let ns = error as NSError
          if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return nil }
          logDictationRetryFileError("Couldn’t read dictation retry audio", error)
          return nil
        }
      },
      delete: { path in
        let name = URL(fileURLWithPath: path).lastPathComponent
        do {
          try FileManager.default.removeItem(atPath: path)
          created.withLock { _ = $0.remove(name) }
        } catch {
          let ns = error as NSError
          if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError {
            created.withLock { _ = $0.remove(name) }
            return
          }
          logDictationRetryFileError("Couldn’t delete dictation retry audio", error)
        }
      },
      clearAll: {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        do {
          let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
          let keep = created.withLock { $0 }
          for entry in entries where !keep.contains(entry.lastPathComponent) {
            do {
              try fileManager.removeItem(at: entry)
            } catch {
              let ns = error as NSError
              if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError { continue }
              logDictationRetryFileError("Couldn’t clear dictation retry audio", error)
            }
          }
        } catch {
          let ns = error as NSError
          if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return }
          logDictationRetryFileError("Couldn’t clear dictation retry audio", error)
        }
      }
    )
  }

  static func memory() -> Self {
    let store = InMemoryDictationRetryStore()
    return Self(
      save: { data in store.save(data) },
      read: { path in store.read(path) },
      delete: { path in store.delete(path) },
      clearAll: { store.clearAll() }
    )
  }
}

nonisolated private func logDictationRetryFileError(_ message: String, _ error: any Error) {
  let ns = error as NSError
  AppLog.voice.error("\(message): \(ns.domain) \(ns.code)")
}

nonisolated final class InMemoryDictationRetryStore: @unchecked Sendable {
  private let files = Mutex<[String: Data]>([:])

  func save(_ data: Data) -> String {
    let path = UUID().uuidString + ".wav"
    files.withLock { $0[path] = data }
    return path
  }

  func read(_ path: String) -> Data? {
    files.withLock { $0[path] }
  }

  func delete(_ path: String) {
    files.withLock { _ = $0.removeValue(forKey: path) }
  }

  func clearAll() {
    files.withLock { $0.removeAll() }
  }
}

nonisolated extension DictationRetryAudioClient: DependencyKey {
  static let liveValue = DictationRetryAudioClient.disk(
    directory: URL.cachesDirectory.appending(path: "OpenCode/dictation-retry", directoryHint: .isDirectory)
  )
  static var testValue: DictationRetryAudioClient { .memory() }
}

nonisolated extension DependencyValues {
  var dictationRetryAudio: DictationRetryAudioClient {
    get { self[DictationRetryAudioClient.self] }
    set { self[DictationRetryAudioClient.self] = newValue }
  }
}

nonisolated private struct RemoteDictationTimeoutError: Error {}

nonisolated private func withRemoteDictationTimeout<T: Sendable>(
  _ duration: Duration,
  operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask { try await operation() }
    group.addTask {
      try await Task.sleep(for: duration)
      throw RemoteDictationTimeoutError()
    }
    defer { group.cancelAll() }
    do {
      guard let value = try await group.next() else { throw CancellationError() }
      return value
    } catch is RemoteDictationTimeoutError {
      if Task.isCancelled { throw CancellationError() }
      throw RemoteDictationTimeoutError()
    }
  }
}

private nonisolated func probeTranscriptionSupport(
  server: OpenCodeServer,
  client: OpenCodeClient
) async throws -> TranscriptionSupport {
  let support = await withTaskGroup(of: TranscriptionSupport.self) { group in
    group.addTask {
      await client.transcriptionSupport(server)
    }
    group.addTask { () async -> TranscriptionSupport in
      do {
        try await Task.sleep(for: .seconds(10))
      } catch {
        return .unknown
      }
      return .unknown
    }
    defer { group.cancelAll() }
    return await group.next() ?? .unknown
  }
  if Task.isCancelled { throw CancellationError() }
  return support
}

nonisolated func transcribeWav(
  _ wav: Data,
  server: OpenCodeServer,
  context: DictationContext,
  client: OpenCodeClient,
  settingsByServer: [String: TranscriptionSettings]
) async throws -> String {
  let saved = settingsByServer[server.persistenceID] ?? TranscriptionSettings()
  let models: [TranscriptionModel]
  if saved.model == nil {
    models = try await client.transcriptionModels(server, nil)
  } else {
    models = []
  }
  let resolved = resolveTranscription(saved, models: models)
  let ref: OpenCodeModelRef
  if let model = resolved.model {
    ref = model
  } else {
    let support = try await probeTranscriptionSupport(server: server, client: client)
    if support == .unsupported {
      throw DictationError.serverUnsupported(TranscriptionCopy.unsupportedServer)
    }
    throw DictationError.serverModelMissing
  }
  let wireModel = models.findModel(ref)?.model.ref(variant: ref.variant) ?? ref
  let prompt = buildTranscriptionPrompt(
    directory: context.directory,
    turns: context.turns,
    draft: context.draft,
    customPrompt: resolved.prompt
  )
  return try await client.transcribe(
    server,
    TranscriptionRequest(model: wireModel, audio: wav, mime: "audio/wav", language: resolved.language, prompt: prompt)
  )
}

nonisolated func retryRemoteDictation(
  audioFile: String,
  context: DictationContext,
  client: OpenCodeClient,
  retryStore: DictationRetryAudioClient,
  settingsByServer: [String: TranscriptionSettings]
) async throws -> String {
  guard let server = context.server else {
    throw DictationError.serverFailed(remoteDictationNoServerMessage, retryFile: nil)
  }
  guard let wav = await retryStore.read(audioFile) else {
    throw DictationError.retryMissing
  }
  do {
    return try await withRemoteDictationTimeout(remoteDictationRequestTimeout) {
      try await transcribeWav(
        wav,
        server: server,
        context: context,
        client: client,
        settingsByServer: settingsByServer
      )
    }
  } catch is RemoteDictationTimeoutError {
    if Task.isCancelled { throw CancellationError() }
    throw DictationError.timedOut(retryFile: nil)
  } catch let error as OpenCodeClientError where error.isUnsupported {
    throw DictationError.serverUnsupported(error.message.isEmpty ? TranscriptionCopy.unsupportedServer : error.message)
  }
}

/// One remote press: collects converted mono PCM16 when the input ends, then
/// transcribes it once. Mirrors Android's RemoteDictation.kt.
nonisolated final class RemoteDictationModel: @unchecked Sendable {
  private struct State: @unchecked Sendable {
    var wavBuffer = VoicePromptAudio()
    var overflowed = false
    var encodedWav: Data?
    var savedRetryPath: String?
    var retryClaimed = false
    var deliveredRetryFile: String?
    var cancelled = false
    var delivered = false
    var ended = false
    var done = false
    var continuation: AsyncThrowingStream<DictationResult, Error>.Continuation?
    var requestTask: Task<Void, Never>?
    var endWaiters: [CheckedContinuation<Void, Never>] = []
    var doneWaiters: [CheckedContinuation<Void, Never>] = []
  }

  private struct PersistState: Sendable {
    var task: Task<String?, Never>?
  }

  private let context: DictationContext
  private let client: OpenCodeClient
  private let retryStore: DictationRetryAudioClient
  private let settings: @Sendable () -> [String: TranscriptionSettings]
  private let requestTimeout: Duration
  private let finishTimeout: Duration
  private let state = Mutex(State())
  private let persistState = Mutex(PersistState())

  init(
    context: DictationContext,
    client: OpenCodeClient,
    retryStore: DictationRetryAudioClient,
    settings: @escaping @Sendable () -> [String: TranscriptionSettings],
    requestTimeout: Duration = remoteDictationRequestTimeout,
    finishTimeout: Duration = remoteDictationFinishTimeout
  ) {
    self.context = context
    self.client = client
    self.retryStore = retryStore
    self.settings = settings
    self.requestTimeout = requestTimeout
    self.finishTimeout = finishTimeout
  }

  var dictationModel: DictationModel {
    DictationModel(
      start: { [self] input, format in
        try await start(input: input, format: format)
      },
      finish: { [self] in
        await waitForDone()
      },
      cancel: { [self] in
        await cancel()
      },
      finishTimeout: finishTimeout,
      saveRetryAudio: { [self] in
        await persistRetryForTimeout()
      },
      discardTimeoutRetry: { [self] retryFile in
        await discardTimeoutRetry(retryFile)
      }
    )
  }

  private func start(
    input: DictationInput,
    format: AVAudioFormat
  ) async throws -> AsyncThrowingStream<DictationResult, Error> {
    let (stream, continuation) = AsyncThrowingStream<DictationResult, Error>.makeStream()
    let accepted = state.withLock { s -> Bool in
      guard !s.cancelled, !s.delivered else { return false }
      s.continuation = continuation
      return true
    }
    guard accepted else {
      continuation.finish()
      return stream
    }
    let converter = BufferConverter(from: format, to: remoteDictationAudioFormat())
    let connected = input.connect(
      converter: converter,
      deliver: { [weak self] buffer in self?.append(buffer) },
      finish: { [weak self] in self?.markEnded() }
    )
    if !connected { markEnded() }
    let task = Task<Void, Never> { [weak self] in
      guard let self else { return }
      await self.run(continuation: continuation)
    }
    let cancelled = state.withLock { s -> Bool in
      if s.cancelled { return true }
      s.requestTask = task
      return false
    }
    if cancelled { task.cancel() }
    return stream
  }

  private func append(_ buffer: AVAudioPCMBuffer) {
    state.withLock { s in
      guard !s.cancelled, !s.overflowed else { return }
      if !s.wavBuffer.append(buffer) {
        s.overflowed = true
        s.wavBuffer = VoicePromptAudio()
      }
    }
  }

  private func markEnded() {
    let shouldResume = state.withLock { s -> Bool in
      guard !s.ended else { return false }
      s.ended = true
      return true
    }
    if shouldResume { resumeEndWaiters() }
  }

  private func resumeEndWaiters() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      let current = s.endWaiters
      s.endWaiters.removeAll()
      return current
    }
    for waiter in waiters { waiter.resume() }
  }

  private func waitUntilEnded() async {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let resumeNow = state.withLock { s -> Bool in
          if s.ended || s.cancelled || Task.isCancelled { return true }
          s.endWaiters.append(continuation)
          return false
        }
        if resumeNow { continuation.resume() }
      }
    } onCancel: {
      resumeEndWaiters()
    }
  }

  private func markDone() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      s.done = true
      let current = s.doneWaiters
      s.doneWaiters.removeAll()
      return current
    }
    for waiter in waiters { waiter.resume() }
  }

  private func resumeDoneWaiters() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      let current = s.doneWaiters
      s.doneWaiters.removeAll()
      return current
    }
    for waiter in waiters { waiter.resume() }
  }

  private func waitForDone() async {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let resumeNow = state.withLock { s -> Bool in
          if s.done || s.cancelled || Task.isCancelled { return true }
          s.doneWaiters.append(continuation)
          return false
        }
        if resumeNow { continuation.resume() }
      }
    } onCancel: {
      resumeDoneWaiters()
    }
  }

  private func cancel() async {
    let (task, continuation, retryToDelete) = state.withLock { s -> (Task<Void, Never>?, AsyncThrowingStream<DictationResult, Error>.Continuation?, String?) in
      s.cancelled = true
      s.encodedWav = nil
      var savedToDelete: String?
      if !s.retryClaimed, let saved = s.savedRetryPath {
        s.retryClaimed = true
        s.savedRetryPath = nil
        savedToDelete = saved
      }
      let currentTask = s.requestTask
      s.requestTask = nil
      let currentContinuation = s.continuation
      return (currentTask, currentContinuation, savedToDelete)
    }
    task?.cancel()
    resumeEndWaiters()
    resumeDoneWaiters()
    if let continuation { await finishStream(continuation) }
    if let retryToDelete { await retryStore.delete(retryToDelete) }
  }

  private func clearEncodedWav() {
    state.withLock { $0.encodedWav = nil }
  }

  private func yieldFinal(
    _ text: String,
    continuation: AsyncThrowingStream<DictationResult, Error>.Continuation
  ) {
    state.withLock { s in
      guard !s.cancelled, !s.delivered else { return }
      continuation.yield(DictationResult(text: text, isFinal: true))
    }
  }

  private func finishStream(
    _ continuation: AsyncThrowingStream<DictationResult, Error>.Continuation,
    error: (any Error)? = nil
  ) async {
    let retryFile = (error as? DictationError)?.retryFile
    let result = state.withLock { s -> (finish: Bool, sendError: Bool, cleanup: String?) in
      guard !s.delivered else {
        var cleanup: String?
        if !s.retryClaimed, let saved = s.savedRetryPath {
          s.retryClaimed = true
          s.savedRetryPath = nil
          cleanup = saved
        }
        return (false, false, cleanup)
      }
      s.delivered = true
      let cancelled = s.cancelled
      s.continuation = nil
      s.requestTask = nil
      let sendError = !cancelled && error != nil
      if sendError, retryFile != nil {
        s.retryClaimed = true
        s.deliveredRetryFile = retryFile
        return (true, true, nil)
      }
      var cleanup: String?
      if !s.retryClaimed, let saved = s.savedRetryPath {
        s.retryClaimed = true
        s.savedRetryPath = nil
        cleanup = saved
      }
      return (true, sendError, cleanup)
    }
    if result.finish {
      if result.sendError, let error {
        continuation.finish(throwing: error)
      } else {
        continuation.finish()
      }
    }
    if let cleanup = result.cleanup {
      await retryStore.delete(cleanup)
    }
  }

  private func run(continuation: AsyncThrowingStream<DictationResult, Error>.Continuation) async {
    defer { markDone() }
    await waitUntilEnded()
    if Task.isCancelled || state.withLock({ $0.cancelled }) {
      clearEncodedWav()
      await finishStream(continuation)
      return
    }
    if state.withLock({ $0.overflowed }) {
      await finishStream(continuation, error: DictationError.audioTooLong)
      return
    }
    let wav: Data? = state.withLock { s in
      if s.cancelled { return nil }
      if let encoded = s.encodedWav { return encoded }
      let finished = s.wavBuffer.finish()
      s.encodedWav = finished
      return finished
    }
    guard let wav else {
      await finishStream(continuation)
      return
    }
    guard let server = context.server else {
      let retry = await persistRetryOnce()
      if Task.isCancelled || state.withLock({ $0.cancelled }) {
        clearEncodedWav()
        await finishStream(continuation)
        return
      }
      await finishStream(
        continuation,
        error: DictationError.serverFailed(remoteDictationNoServerMessage, retryFile: retry)
      )
      return
    }
    let context = self.context
    let client = self.client
    let settingsByServer = settings()
    do {
      let text = try await withRemoteDictationTimeout(requestTimeout) {
        try await transcribeWav(
          wav,
          server: server,
          context: context,
          client: client,
          settingsByServer: settingsByServer
        )
      }
      if Task.isCancelled || state.withLock({ $0.cancelled }) {
        clearEncodedWav()
        await finishStream(continuation)
        return
      }
      state.withLock { $0.encodedWav = nil }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { yieldFinal(trimmed, continuation: continuation) }
      await finishStream(continuation)
    } catch is RemoteDictationTimeoutError {
      if Task.isCancelled || state.withLock({ $0.cancelled }) {
        clearEncodedWav()
        await finishStream(continuation)
        return
      }
      let retry = await persistRetryOnce()
      if Task.isCancelled || state.withLock({ $0.cancelled }) {
        clearEncodedWav()
        await finishStream(continuation)
        return
      }
      await finishStream(continuation, error: DictationError.timedOut(retryFile: retry))
    } catch is CancellationError {
      clearEncodedWav()
      await finishStream(continuation)
    } catch {
      await handleFailure(error, continuation: continuation)
    }
  }

  private func handleFailure(
    _ error: any Error,
    continuation: AsyncThrowingStream<DictationResult, Error>.Continuation
  ) async {
    if Task.isCancelled || state.withLock({ $0.cancelled }) {
      clearEncodedWav()
      await finishStream(continuation)
      return
    }
    if let dictationError = error as? DictationError {
      if case let .serverUnsupported(message) = dictationError {
        clearEncodedWav()
        await finishStream(continuation, error: DictationError.serverUnsupported(message))
        return
      }
    }
    if let clientError = error as? OpenCodeClientError, clientError.isUnsupported {
      clearEncodedWav()
      let message = clientError.message.isEmpty ? TranscriptionCopy.unsupportedServer : clientError.message
      await finishStream(continuation, error: DictationError.serverUnsupported(message))
      return
    }
    let retry = await persistRetryOnce()
    if Task.isCancelled || state.withLock({ $0.cancelled }) {
      clearEncodedWav()
      await finishStream(continuation)
      return
    }
    var message = remoteDictationFailedMessage
    if let localized = (error as? LocalizedError)?.errorDescription {
      message = localized
    } else if let clientMessage = (error as? OpenCodeClientError)?.message {
      message = clientMessage
    }
    await finishStream(continuation, error: DictationError.serverFailed(message, retryFile: retry))
  }

  private func discardTimeoutRetry(_ retryFile: String) async {
    let toDelete = state.withLock { s -> String? in
      guard s.deliveredRetryFile != retryFile, s.savedRetryPath == retryFile else { return nil }
      s.retryClaimed = true
      s.savedRetryPath = nil
      return retryFile
    }
    if let toDelete { await retryStore.delete(toDelete) }
  }

  private func persistRetryForTimeout() async -> String? {
    guard let path = await persistRetryOnce() else { return nil }
    let usable = state.withLock { s -> Bool in
      guard !s.cancelled, s.savedRetryPath == path else { return false }
      s.retryClaimed = true
      return true
    }
    return usable ? path : nil
  }

  private func persistRetryOnce() async -> String? {
    let task = persistState.withLock { p -> Task<String?, Never> in
      if let existing = p.task { return existing }
      let created = Task<String?, Never> { [weak self] in
        guard let self else { return nil }
        defer { self.persistTaskFinished() }
        return await self.performPersistRetry()
      }
      p.task = created
      return created
    }
    return await task.value
  }

  private func persistTaskFinished() {
    persistState.withLock { $0.task = nil }
  }

  private func performPersistRetry() async -> String? {
    let initial = state.withLock { s -> (cancelled: Bool, saved: String?, bytes: Data?) in
      if s.cancelled { return (true, nil, nil) }
      if let saved = s.savedRetryPath { return (false, saved, nil) }
      if let encoded = s.encodedWav { return (false, nil, encoded) }
      if s.overflowed { return (false, nil, nil) }
      let finished = s.wavBuffer.finish()
      s.encodedWav = finished
      return (false, nil, finished)
    }
    if initial.cancelled { return nil }
    if let saved = initial.saved { return saved }
    guard let bytes = initial.bytes else { return nil }
    guard let saved = await retryStore.save(bytes) else { return nil }
    let discarded = state.withLock { s -> Bool in
      if s.cancelled { return true }
      s.savedRetryPath = saved
      s.encodedWav = nil
      return false
    }
    if discarded {
      await retryStore.delete(saved)
      return nil
    }
    return saved
  }
}

nonisolated func makeRemoteDictationModel(
  context: DictationContext,
  client: OpenCodeClient,
  retryStore: DictationRetryAudioClient,
  settings: @escaping @Sendable () -> [String: TranscriptionSettings],
  requestTimeout: Duration = remoteDictationRequestTimeout,
  finishTimeout: Duration = remoteDictationFinishTimeout
) -> DictationModel {
  RemoteDictationModel(
    context: context,
    client: client,
    retryStore: retryStore,
    settings: settings,
    requestTimeout: requestTimeout,
    finishTimeout: finishTimeout
  ).dictationModel
}
