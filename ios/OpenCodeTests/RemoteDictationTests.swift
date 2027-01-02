import AVFoundation
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct RemoteDictationModelTests {
  private let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")

  private func buffer(format: AVAudioFormat, frames: Int = 480) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    if let data = buffer.floatChannelData?[0] {
      for index in 0..<frames { data[index] = 0.25 }
    } else if let data = buffer.int16ChannelData?[0] {
      for index in 0..<frames { data[index] = 1_000 }
    }
    return buffer
  }

  private func settings(model: OpenCodeModelRef? = OpenCodeModelRef(id: "gemini-helium", providerID: "opencode"), prompt: String? = "names") -> TranscriptionSettings {
    TranscriptionSettings(model: model, language: "en", prompt: prompt)
  }

  private func collectError(_ stream: AsyncThrowingStream<DictationResult, Error>) async -> DictationError? {
    do {
      for try await _ in stream {}
      return nil
    } catch {
      return error as? DictationError
    }
  }

  @Test func remoteModelTranscribesPinned16kWavWithoutSaving() async throws {
    let context = DictationContext(
      server: server,
      directory: "/repo/demo",
      turns: [TranscriptionTurn(isUser: true, text: "Earlier question")],
      draft: "Draft"
    )
    var client = OpenCodeClient.testValue
    let captured = LockIsolated<TranscriptionRequest?>(nil)
    client.transcribe = { _, request in
      captured.setValue(request)
      return "  hello world  "
    }
    let saved = LockIsolated(false)
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let configured = [server.persistenceID: settings()]
    let model = makeRemoteDictationModel(
      context: context,
      client: client,
      retryStore: retryStore,
      settings: { configured },
      requestTimeout: .seconds(1),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let stream = try await model.start(input, inputFormat)
    input.append(buffer(format: inputFormat))
    input.end()
    var results: [DictationResult] = []
    for try await result in stream { results.append(result) }
    await model.finish()

    #expect(results == [DictationResult(text: "hello world", isFinal: true)])
    let request = try #require(captured.value)
    #expect(request.mime == "audio/wav")
    #expect(request.audio.prefix(4) == Data("RIFF".utf8))
    #expect(request.audio.count > 44)
    #expect(Array(request.audio[22..<24]) == [1, 0])
    #expect(Array(request.audio[24..<28]) == [0x80, 0x3E, 0x00, 0x00])
    #expect(Array(request.audio[34..<36]) == [16, 0])
    #expect(request.model == OpenCodeModelRef(id: "gemini-helium", providerID: "opencode"))
    #expect(request.language == "en")
    #expect(request.prompt?.contains("directory: /repo/demo") == true)
    #expect(request.prompt?.contains("User: Earlier question") == true)
    #expect(request.prompt?.hasSuffix("Draft\nnames") == true)
    #expect(!saved.value)
    let savedAudio = await retryStore.read("/retry.wav")
    #expect(savedAudio == nil)
  }

  @Test func unsupportedProbeReportsUnsupportedWithoutSaving() async throws {
    let context = DictationContext(server: server, directory: "/repo/demo", draft: "Draft")
    var client = OpenCodeClient.testValue
    client.transcriptionModels = { _, _ in [] }
    client.transcriptionSupport = { _ in .unsupported }
    let saved = LockIsolated(false)
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let model = makeRemoteDictationModel(
      context: context,
      client: client,
      retryStore: retryStore,
      settings: { [:] },
      requestTimeout: .seconds(1),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let format = remoteDictationAudioFormat()
    let stream = try await model.start(input, format)
    input.append(buffer(format: format, frames: 160))
    input.end()
    let error = await collectError(stream)
    #expect(error == .serverUnsupported(TranscriptionCopy.unsupportedServer))
    #expect(error?.retryFile == nil)
    #expect(!saved.value)
    await model.finish()
  }

  @Test func unsupportedRouteReportsUnsupportedWithoutSaving() async throws {
    let context = DictationContext(server: server, directory: "/repo/demo", draft: "Draft")
    let helium = TranscriptionModel(
      model: OpenCodeModel(modelID: "gemini-helium", providerID: "opencode", name: "Gemini Helium"),
      isDedicated: false
    )
    var client = OpenCodeClient.testValue
    client.transcriptionModels = { _, _ in [helium] }
    client.transcribe = { _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: TranscriptionCopy.unsupportedServer, isUnsupported: true)
    }
    let saved = LockIsolated(false)
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let model = makeRemoteDictationModel(
      context: context,
      client: client,
      retryStore: retryStore,
      settings: { [:] },
      requestTimeout: .seconds(1),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let format = remoteDictationAudioFormat()
    let stream = try await model.start(input, format)
    input.append(buffer(format: format, frames: 160))
    input.end()
    let error = await collectError(stream)
    #expect(error == .serverUnsupported(TranscriptionCopy.unsupportedServer))
    #expect(error?.retryFile == nil)
    #expect(!saved.value)
    await model.finish()
  }

  @Test func missingServerSavesRetryAudioAndReportsNoServer() async throws {
    let context = DictationContext(server: nil, directory: "/repo/demo", draft: "Draft")
    let saved = LockIsolated<Data?>(nil)
    let retryStore = DictationRetryAudioClient(
      save: { data in saved.setValue(data); return "/tmp/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let model = makeRemoteDictationModel(
      context: context,
      client: OpenCodeClient.testValue,
      retryStore: retryStore,
      settings: { [:] },
      requestTimeout: .seconds(1),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let format = remoteDictationAudioFormat()
    let stream = try await model.start(input, format)
    input.append(buffer(format: format, frames: 160))
    input.end()
    let error = await collectError(stream)
    #expect(error == .serverFailed(remoteDictationNoServerMessage, retryFile: "/tmp/retry.wav"))
    #expect(saved.value?.prefix(4) == Data("RIFF".utf8))
    await model.finish()
  }

  @Test func overlongRecordingReportsAudioTooLongWithoutSaving() async throws {
    let context = DictationContext(server: server)
    let saved = LockIsolated(false)
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let model = makeRemoteDictationModel(
      context: context,
      client: OpenCodeClient.testValue,
      retryStore: retryStore,
      settings: { [:] },
      requestTimeout: .seconds(1),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let format = remoteDictationAudioFormat()
    let frames = buffer(format: format, frames: 16_000)
    for _ in 0..<660 { input.append(frames) }
    let stream = try await model.start(input, format)
    input.end()
    let error = await collectError(stream)
    #expect(error == .audioTooLong)
    #expect(error?.retryFile == nil)
    #expect(!saved.value)
    await model.finish()
  }

  @Test func requestTimeoutSavesRetryAudio() async throws {
    let context = DictationContext(
      server: server,
      directory: "/repo/demo",
      draft: "Draft"
    )
    var client = OpenCodeClient.testValue
    client.transcribe = { _, _ throws(OpenCodeClientError) in
      do {
        try await Task.sleep(for: .seconds(5))
      } catch {
        return "late"
      }
      return "late"
    }
    let saved = LockIsolated(false)
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/tmp/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let configured = [server.persistenceID: settings()]
    let model = makeRemoteDictationModel(
      context: context,
      client: client,
      retryStore: retryStore,
      settings: { configured },
      requestTimeout: .milliseconds(60),
      finishTimeout: .seconds(2)
    )
    let input = DictationInput(context: context)
    let format = remoteDictationAudioFormat()
    let stream = try await model.start(input, format)
    input.append(buffer(format: format, frames: 160))
    input.end()
    let error = await collectError(stream)
    #expect(error == .timedOut(retryFile: "/tmp/retry.wav"))
    #expect(saved.value)
    await model.finish()
  }

  @Test func retryRemoteDictationMissingFileThrowsRetryMissing() async {
    let context = DictationContext(server: server)
    await #expect(throws: DictationError.retryMissing) {
      _ = try await retryRemoteDictation(
        audioFile: "/missing.wav",
        context: context,
        client: OpenCodeClient.testValue,
        retryStore: .memory(),
        settingsByServer: [:]
      )
    }
  }

  @Test func voicePromptAudioFinishClearsItsBuffer() {
    var audio = VoicePromptAudio()
    let format = remoteDictationAudioFormat()
    let pcm = buffer(format: format, frames: 2)
    let appended = audio.append(pcm)
    #expect(appended)
    let first = audio.finish()
    #expect(first?.count == 48)
    let second = audio.finish()
    #expect(second == nil)
  }

  @Test func clearAllKeepsRetryFilesCreatedBySameDisk() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(
      path: "dictation-retry-\(UUID().uuidString)", directoryHint: .isDirectory
    )
    defer {
      do { try FileManager.default.removeItem(at: directory) } catch {
        Issue.record("Couldn’t clean up retry test directory: \(error)")
      }
    }
    let store = DictationRetryAudioClient.disk(directory: directory)
    let savedPath = await store.save(Data([1, 2, 3]))
    let saved = try #require(savedPath)
    let foreign = directory.appending(path: "foreign.wav", directoryHint: .notDirectory)
    try Data([4, 5]).write(to: foreign)
    await store.clearAll()
    #expect(FileManager.default.fileExists(atPath: saved))
    #expect(!FileManager.default.fileExists(atPath: foreign.path))
    await store.delete(saved)
    #expect(!FileManager.default.fileExists(atPath: saved))
  }
}

/// A fake microphone/engine for LiveDictation's remote branch.
nonisolated private final class RemoteLiveFake: Sendable {
  let owner = LockIsolated(0)
  let claims = LockIsolated(0)
  let releases = LockIsolated<[DictationEnd]>([])
  let localLoads = LockIsolated(0)
  let serverLoads = LockIsolated(0)
  let serverModel: @Sendable (DictationContext) -> DictationModel

  init(serverModel: @escaping @Sendable (DictationContext) -> DictationModel) {
    self.serverModel = serverModel
  }

  var engine: DictationEngine {
    DictationEngine(
      isPermissionGranted: { true },
      requestPermission: { true },
      claimSession: {
        self.claims.withValue { $0 += 1 }
        return self.owner.withValue { $0 += 1; return $0 }
      },
      sessionOwner: { self.owner.value },
      startCapture: { _, _, _ in
        DictationCapture(format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!) {}
      },
      releaseSession: { end, _ in self.releases.withValue { $0.append(end) } },
      loadModel: {
        self.localLoads.withValue { $0 += 1 }
        return DictationModel(
          start: { _, _ in AsyncThrowingStream { $0.finish() } },
          finish: {},
          cancel: {}
        )
      },
      loadServerModel: { context in
        self.serverLoads.withValue { $0 += 1 }
        return self.serverModel(context)
      }
    )
  }
}

struct RemoteLiveDictationTests {
  private let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")

  private func buffer(format: AVAudioFormat, frames: Int = 480) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    if let data = buffer.floatChannelData?[0] {
      for index in 0..<frames { data[index] = 0.25 }
    } else if let data = buffer.int16ChannelData?[0] {
      for index in 0..<frames { data[index] = 1_000 }
    }
    return buffer
  }

  @Test func remotePressSkipsLocalModelAndWarmsNothing() async throws {
    let context = DictationContext(server: server, directory: "/project", draft: "")
    var client = OpenCodeClient.testValue
    client.transcribe = { _, _ in "remote words" }
    let modelClient = client
    let retryStore = DictationRetryAudioClient.memory()
    let settings = [server.persistenceID: TranscriptionSettings(
      model: OpenCodeModelRef(id: "gemini-helium", providerID: "opencode"),
      language: nil,
      prompt: nil
    )]
    let fake = RemoteLiveFake { context in
      makeRemoteDictationModel(
        context: context,
        client: modelClient,
        retryStore: retryStore,
        settings: { settings },
        requestTimeout: .seconds(1),
        finishTimeout: .seconds(2)
      )
    }
    let live = LiveDictation(engine: fake.engine)
    let input = DictationInput(context: context)
    let press = live.begin(input: input)
    let stream = try await live.start(press)
    let captureFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    input.append(buffer(format: captureFormat))
    let collector = Task {
      var results: [String] = []
      for try await result in stream { results.append(result) }
      return results
    }
    await live.stop(press)
    let results = try await collector.value

    #expect(results == ["remote words"])
    #expect(fake.localLoads.value == 0)
    #expect(fake.serverLoads.value == 1)
    #expect(fake.releases.value == [.insert])
  }

  @Test func outerFinishTimeoutReportsTimedOutAndReleasesFailed() async throws {
    let context = DictationContext(server: server, directory: "/project", draft: "")
    var client = OpenCodeClient.testValue
    client.transcribe = { _, _ throws(OpenCodeClientError) in
      do {
        try await Task.sleep(for: .seconds(5))
      } catch {
        return "late"
      }
      return "late"
    }
    let saved = LockIsolated(false)
    let modelClient = client
    let retryStore = DictationRetryAudioClient(
      save: { _ in saved.setValue(true); return "/tmp/retry.wav" },
      read: { _ in nil },
      delete: { _ in },
      clearAll: {}
    )
    let settings = [server.persistenceID: TranscriptionSettings(
      model: OpenCodeModelRef(id: "gemini-helium", providerID: "opencode"),
      language: nil,
      prompt: nil
    )]
    let fake = RemoteLiveFake { context in
      makeRemoteDictationModel(
        context: context,
        client: modelClient,
        retryStore: retryStore,
        settings: { settings },
        requestTimeout: .seconds(5),
        finishTimeout: .milliseconds(300)
      )
    }
    let live = LiveDictation(engine: fake.engine)
    let input = DictationInput(context: context)
    let press = live.begin(input: input)
    let stream = try await live.start(press)
    let captureFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    input.append(buffer(format: captureFormat))
    let collector = Task {
      do {
        for try await _ in stream {}
        return nil as DictationError?
      } catch {
        return error as? DictationError
      }
    }
    await live.stop(press)
    let error = await collector.value

    #expect(error == .timedOut(retryFile: "/tmp/retry.wav"))
    #expect(saved.value)
    #expect(fake.localLoads.value == 0)
    #expect(fake.serverLoads.value == 1)
    #expect(fake.releases.value == [.failed])
  }
}

@MainActor
extension SessionFeatureTests {
  private func failedRetryState(
    session: OpenCodeSession,
    draft: String = "",
    delivery: OpenCodeDelivery? = .steer
  ) -> SessionFeature.State {
    var state = makeState(session: session, draft: draft)
    state.dictation.retry = FailedDictationRecording(
      audioFile: "/tmp/retry.wav",
      delivery: delivery,
      base: "",
      sessionID: session.id,
      isAnsweringRequest: false,
      directory: session.directory,
      draft: ""
    )
    state.dictationError = "Couldn’t transcribe dictation."
    return state
  }

  @Test func failedSendRetrySendsOnceAndDeletesAudio() async {
    let session = testSession()
    let state = failedRetryState(session: session)
    let sent = LockIsolated<[String]>([])
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.retry = { file, context in
        #expect(file == "/tmp/retry.wav")
        #expect(context.directory == session.directory)
        #expect(context.draft == "")
        return "retried words"
      }
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.dictation(.retryTapped)) {
      $0.dictation.isRetrying = true
    }
    await store.receive(.dictation(.retryFinished(text: "retried words", error: nil, canRetry: false)))
    await store.receive(.deferredSendReady(.steer, voice: nil))
    await store.finish()
    #expect(sent.value == ["retried words"])
    #expect(deleted.value == ["/tmp/retry.wav"])
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictationError == nil)
  }

  @Test func manualDraftEditKeepsRetryAndRetryAppendsWithoutSending() async {
    let session = testSession()
    let state = failedRetryState(session: session)
    let sent = LockIsolated<[String]>([])
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.retry = { _, _ in "retried words" }
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(\.binding.draft, "Edited") {
      $0.draft = "Edited"
    }
    #expect(store.state.dictationError == "Couldn’t transcribe dictation.")
    #expect(store.state.dictation.retry?.audioFile == "/tmp/retry.wav")
    await store.send(.dictation(.retryTapped))
    await store.receive(.dictation(.retryFinished(text: "retried words", error: nil, canRetry: false)))
    for _ in 0..<200 where deleted.value.isEmpty { await Task.yield() }
    #expect(store.state.draft == "Edited retried words")
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictationError == nil)
    #expect(deleted.value == ["/tmp/retry.wav"])
    #expect(sent.value.isEmpty)
  }

  @Test func dismissingRetryClearsStateAndDeletesAudio() async {
    let session = testSession()
    var state = failedRetryState(session: session)
    state.dictation.isRetrying = true
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
    }
    await store.send(.dictation(.errorDismissed)) {
      $0.dictationError = nil
      $0.dictation.retry = nil
      $0.dictation.isRetrying = false
    }
    await store.finish()
    #expect(deleted.value == ["/tmp/retry.wav"])
  }

  @Test func backgroundDuringRetryKeepsResultInDraftWithoutSending() async {
    let session = testSession()
    let state = failedRetryState(session: session)
    let sent = LockIsolated<[String]>([])
    let deleted = LockIsolated<[String]>([])
    let gate = LiveDictationTests.Gate()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.retry = { _, _ in
        await gate.wait()
        return "retried words"
      }
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictation(.retryTapped)) {
      $0.dictation.isRetrying = true
    }
    await store.send(.sceneEnteredBackground)
    #expect(store.state.dictation.retry?.delivery == nil)
    await gate.open()
    await store.receive(.dictation(.retryFinished(text: "retried words", error: nil, canRetry: false)))
    for _ in 0..<200 where deleted.value.isEmpty { await Task.yield() }
    #expect(store.state.draft == "retried words")
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictationError == nil)
    #expect(sent.value.isEmpty)
    #expect(deleted.value == ["/tmp/retry.wav"])
  }

  @Test func retryUnsupportedClearsRetryAndDeletesAudioWhileKeepingError() async {
    let session = testSession()
    var state = failedRetryState(session: session)
    state.dictation.isRetrying = true
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
    }
    let message = DictationError.serverUnsupported(TranscriptionCopy.unsupportedServer).errorDescription
    await store.send(.dictation(.retryFinished(text: nil, error: message, canRetry: false))) {
      $0.dictation.retry = nil
      $0.dictation.isRetrying = false
      $0.dictationError = message
    }
    await store.finish()
    #expect(deleted.value == ["/tmp/retry.wav"])
  }

  @Test func missingRetryFileHidesRetryAndKeepsError() async {
    let session = testSession()
    let state = failedRetryState(session: session)
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.retry = { _, _ in throw DictationError.retryMissing }
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictation(.retryTapped)) {
      $0.dictation.isRetrying = true
    }
    await store.receive(.dictation(.retryFinished(
      text: nil,
      error: DictationError.retryMissing.errorDescription,
      canRetry: false
    ))) {
      $0.dictation.retry = nil
      $0.dictation.isRetrying = false
      $0.dictationError = DictationError.retryMissing.errorDescription
    }
    for _ in 0..<200 where deleted.value.isEmpty { await Task.yield() }
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictation.isRetrying == false)
    #expect(store.state.dictationError == DictationError.retryMissing.errorDescription)
    #expect(deleted.value == ["/tmp/retry.wav"])
  }

  @Test func failedSendingDictationWithRetryRestoresDraftAndAttachments() async {
    let session = testSession()
    var state = makeState(session: session)
    let attachment = OpenCodeOutgoingAttachment(
      id: UUID(1), data: Data([1, 2, 3]), mime: "image/png", name: "shot.png"
    )
    var draft = SessionFeature.State.DraftState()
    draft.text = "First message"
    draft.attachments = [attachment]
    state.sendingDictation = .init(
      recording: 1,
      draft: draft,
      delivery: .steer,
      base: "",
      sessionID: session.id
    )
    state.dictationRecording = 2
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.dictation(.stopped(
      errorMessage: "Couldn’t transcribe dictation.",
      recording: 1,
      retryFile: "/tmp/retry.wav"
    )))
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.draft == "First message")
    #expect(store.state.pendingAttachments == [attachment])
    #expect(store.state.dictation.retry?.audioFile == "/tmp/retry.wav")
    #expect(store.state.dictation.retry?.draft == "First message")
    await store.finish()
  }

  @Test func retryRespectsRequestAndComposerBoundaries() async {
    let session = testSession()
    let form = try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_retry","sessionID":"\#(session.id)","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","title":"Question","custom":true}]}"#.utf8))

    // A message retry while a request owns the bar updates the parked composer, never the answer.
    var parkedState = makeState(session: session, draft: "Hello")
    parkedState.formRequests = [form]
    parkedState.formAnswers[form.id] = form.defaultAnswers
    parkedState.beginAnswering()
    parkedState.dictation.retry = FailedDictationRecording(
      audioFile: "/tmp/retry.wav",
      delivery: .steer,
      base: "",
      sessionID: session.id,
      isAnsweringRequest: false,
      directory: session.directory,
      draft: "Hello"
    )
    parkedState.dictationError = "Couldn’t transcribe dictation."
    let parkedDeleted = LockIsolated<[String]>([])
    let parkedSent = LockIsolated<[String]>([])
    let parked = TestStore(initialState: parkedState) { SessionFeature() } withDependencies: {
      $0.dictation.deleteRetry = { path in parkedDeleted.withValue { $0.append(path) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in parkedSent.withValue { $0.append(text) } }
      $0.openCodeClient.replyForm = { _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    parked.exhaustivity = .off(showSkippedAssertions: false)
    await parked.send(.dictation(.retryFinished(text: "Retried", error: nil, canRetry: false)))
    for _ in 0..<200 where parkedDeleted.value.isEmpty { await Task.yield() }
    #expect(parked.state.draft == "")
    #expect(parked.state.parkedComposer?.text == "Retried")
    #expect(parked.state.sessionComposer.text == "Retried")
    #expect(parkedSent.value.isEmpty)
    #expect(parked.state.dictation.retry == nil)
    #expect(parkedDeleted.value == ["/tmp/retry.wav"])
    await parked.finish()

    // An answer retry from a different request is discarded instead of filling this bar.
    var staleState = makeState(session: session, draft: "")
    staleState.formRequests = [form]
    staleState.formAnswers[form.id] = form.defaultAnswers
    staleState.beginAnswering()
    staleState.draft = "Original answer"
    staleState.dictation.retry = FailedDictationRecording(
      audioFile: "/tmp/retry.wav",
      delivery: .steer,
      base: "",
      sessionID: session.id,
      isAnsweringRequest: true,
      directory: session.directory,
      draft: "Original answer",
      requestID: "frm_other"
    )
    staleState.dictationError = "Couldn’t transcribe dictation."
    let staleDeleted = LockIsolated<[String]>([])
    let replied = LockIsolated(false)
    let stale = TestStore(initialState: staleState) { SessionFeature() } withDependencies: {
      $0.dictation.deleteRetry = { path in staleDeleted.withValue { $0.append(path) } }
      $0.openCodeClient.replyForm = { _, _, _, _ in replied.setValue(true) }
    }
    stale.exhaustivity = .off(showSkippedAssertions: false)
    await stale.send(.dictation(.retryFinished(text: "Stale answer", error: nil, canRetry: false)))
    for _ in 0..<200 where staleDeleted.value.isEmpty { await Task.yield() }
    #expect(stale.state.draft == "Original answer")
    #expect(stale.state.dictation.retry == nil)
    #expect(stale.state.dictationError == nil)
    #expect(staleDeleted.value == ["/tmp/retry.wav"])
    #expect(!replied.value)
    await stale.finish()
  }

  @Test func manualSendClearsStaleDictationRetryAndDeletesAudio() async {
    let session = testSession()
    var state = makeState(session: session, draft: "Send this")
    state.dictation.retry = FailedDictationRecording(
      audioFile: "/tmp/retry.wav",
      delivery: .steer,
      base: "",
      sessionID: session.id,
      isAnsweringRequest: false,
      directory: session.directory,
      draft: "Send this"
    )
    state.dictationError = "Couldn’t transcribe dictation."
    let deleted = LockIsolated<[String]>([])
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    for _ in 0..<200 where deleted.value.isEmpty { await Task.yield() }
    await store.finish()
    #expect(store.state.dictationError == nil)
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictation.isRetrying == false)
    #expect(deleted.value == ["/tmp/retry.wav"])
    #expect(store.state.draft == "")
    #expect(sent.value == ["Send this"])
  }

  @Test func foreignSideQuestionFailureDeletesRetryAudioWithoutRetry() async throws {
    let root = testSession(id: "ses_root", title: "Root")
    let other = testSession(id: "ses_other", title: "Other", updatedAt: .distantPast)
    var state = makeState(session: other, draft: "")
    state.familySessions = [root, other]
    state.familyDrafts[root.id] = .init(text: "/btw ")
    state.dictationRecording = 1
    state.dictationPhase = .recording
    state.dictation.foreign = DictationFeature.State.Foreign(
      sessionID: root.id,
      base: "/btw ",
      transcript: "partial words",
      wasSendIntended: true
    )
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.cancel = { _ in }
      $0.dictation.deleteRetry = { path in deleted.withValue { $0.append(path) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictation(.stopped(
      errorMessage: "Dictation failed",
      recording: 1,
      audio: Data([9]),
      retryFile: "/tmp/retry.wav"
    )))
    for _ in 0..<200 where deleted.value.isEmpty { await Task.yield() }
    await store.finish()
    #expect(deleted.value == ["/tmp/retry.wav"])
    #expect(store.state.draft.isEmpty)
    #expect(store.state.pendingAttachments.isEmpty)
    #expect(store.state.dictation.retry == nil)
    #expect(store.state.dictationError == "Dictation failed")
    #expect(store.state.familyDrafts[root.id]?.text == "/btw partial words")
  }
}
