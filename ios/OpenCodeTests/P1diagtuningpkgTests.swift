import ComposableArchitecture
import Foundation
import Security
import Testing
@testable import OpenCode

struct P1DiagTuningPkgTests {
  @Test func diagnosticsJournalDropsEventsWhenDisabledConcurrently() async {
    for _ in 0..<40 {
      let directory = FileManager.default.temporaryDirectory
        .appending(component: "p1-diag-disable-\(UUID().uuidString)", directoryHint: .isDirectory)
      defer { try? FileManager.default.removeItem(at: directory) }
      let journal = DiagnosticsJournal(directory: directory, build: "1 (1)")
      let recorder = DiagnosticsRecorder(enabled: true, defaults: nil, defaultEnabled: true, journal: journal)

      await withTaskGroup(of: Void.self) { group in
        for writer in 0..<2 {
          group.addTask {
            await Task.detached {
              for index in 0..<25 {
                recorder.recordVoice("voice_user_transcript", sessionID: nil, excerpt: "secret-\(writer)-\(index)")
              }
            }.value
          }
        }
        group.addTask {
          await Task.detached {
            recorder.setEnabled(false)
          }.value
        }
      }

      journal.flush()
      #expect(recorder.snapshot().isEmpty)
      #expect(journal.currentRunEvents().isEmpty)
    }
  }

  @Test func diagnosticsJournalStripsExcerptsWhenTranscriptsDisabledConcurrently() async throws {
    for _ in 0..<40 {
      let directory = FileManager.default.temporaryDirectory
        .appending(component: "p1-diag-excerpt-\(UUID().uuidString)", directoryHint: .isDirectory)
      defer { try? FileManager.default.removeItem(at: directory) }
      let journal = DiagnosticsJournal(directory: directory, build: "1 (1)")
      let recorder = DiagnosticsRecorder(enabled: true, defaults: nil, defaultEnabled: true, journal: journal)

      await withTaskGroup(of: Void.self) { group in
        for writer in 0..<2 {
          group.addTask {
            await Task.detached {
              for index in 0..<25 {
                recorder.recordVoice("voice_user_transcript", sessionID: nil, excerpt: "secret-\(writer)-\(index)")
              }
            }.value
          }
        }
        group.addTask {
          await Task.detached {
            recorder.setIncludesTranscripts(false)
          }.value
        }
      }

      journal.flush()
      #expect(recorder.snapshot().allSatisfy { $0.excerpt == nil })
      #expect(journal.currentRunEvents().allSatisfy { $0.excerpt == nil })
      let onDisk = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .map { String(decoding: (try? Data(contentsOf: $0)) ?? Data(), as: UTF8.self) }
        .joined()
      #expect(!onDisk.contains("secret-"))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func developerModeBackfillExcludesPendingDeletionsWithoutManualDrain() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(component: "p1-diag-backfill-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let kept = VoiceCallLog(
      id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000), endedAt: Date(timeIntervalSince1970: 1_010),
      title: "Kept", engine: "gptLive", spans: [], notes: []
    )
    let deleted = VoiceCallLog(
      id: UUID(), startedAt: Date(timeIntervalSince1970: 2_000), endedAt: Date(timeIntervalSince1970: 2_010),
      title: "Deleted", engine: "gptLive", spans: [], notes: []
    )
    for log in [kept, deleted] {
      try encoder.encode(log).write(to: directory.appending(path: "\(log.id.uuidString).json"), options: .atomic)
    }

    let gate = DispatchSemaphore(value: 0)
    let blockNext = LockIsolated(true)
    let writeEntered = LockIsolated(false)
    let recorder = VoiceCallLogRecorder(
      directory: directory, liveInterval: 0, watchesNetwork: false,
      isDeveloperMode: { false }, upload: { _ in true },
      writeFile: { data, url in
        let shouldWait = blockNext.withValue { flag -> Bool in
          guard flag else { return false }
          flag = false
          return true
        }
        if shouldWait {
          writeEntered.withValue { $0 = true }
          gate.wait()
        }
        try data.write(to: url, options: .atomic)
      }
    )
    defer {
      gate.signal()
      recorder.waitForLiveWrites()
      try? FileManager.default.removeItem(at: directory)
    }

    // Stall liveQueue behind an in-progress write so deletions stay queued.
    recorder.begin(UUID(), title: "Blocker", engine: "gptLive", at: Date(timeIntervalSince1970: 3_000))
    for _ in 0..<500 where !writeEntered.value {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(writeEntered.value)

    let client = VoiceCallLogClient(recorder: recorder)
    client.delete(deleted.id)

    let uploaded = LockIsolated<[UUID]>([])
    let backfill = Task {
      await DiagnosticsClient.backfillCallLogs(from: client) { log in
        uploaded.withValue { $0.append(log.id) }
      }
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(uploaded.value.isEmpty)

    gate.signal()
    await backfill.value
    #expect(uploaded.value == [kept.id])

    writeEntered.withValue { $0 = false }
    blockNext.withValue { $0 = true }
    recorder.begin(UUID(), title: "Blocker 2", engine: "gptLive", at: Date(timeIntervalSince1970: 4_000))
    for _ in 0..<500 where !writeEntered.value {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(writeEntered.value)

    client.deleteAll()
    uploaded.withValue { $0.removeAll() }
    let secondBackfill = Task {
      await DiagnosticsClient.backfillCallLogs(from: client) { log in
        uploaded.withValue { $0.append(log.id) }
      }
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(uploaded.value.isEmpty)

    gate.signal()
    await secondBackfill.value
    #expect(uploaded.value.isEmpty)
  }

#if !APP_STORE
  @Test func teamFeedbackSupplementStripsVoiceExcerptsFromCurrentAndPreviousRuns() async throws {
    let enrollment = TeamFeedbackEnrollment(
      memberID: "alex",
      memberName: "Alex",
      token: "pbcap_testtoken123456",
      ingestURL: TeamFeedbackInvite.defaultIngestURL,
      enrolledAt: Date(timeIntervalSince1970: 5_000)
    )
    let device = ProblemReportDevice(
      appVersion: "0.1.0",
      build: "37",
      distribution: "TestFlight",
      system: "iOS 26.0",
      model: "iPhone18,2"
    )
    let recentWall = Date(timeIntervalSince1970: 1_792_411_195)
    let reportNow = Date(timeIntervalSince1970: 1_792_411_200)
    let currentExcerpt = "CURRENT_VOICE_SECRET_EXCERPT"
    let previousExcerpt = "PREVIOUS_VOICE_SECRET_EXCERPT"

    var diagnostics = DiagnosticsClient.testValue
    diagnostics.timeline = {
      [
        DiagnosticsEvent(
          id: UUID(),
          kind: .voice,
          monotonicSeconds: 2.0,
          wallDate: recentWall,
          name: "voice_user_transcript",
          sessionID: "ses_1",
          excerpt: currentExcerpt
        ),
      ]
    }
    diagnostics.previousRunEvents = {
      [
        DiagnosticsEvent(
          id: UUID(),
          kind: .voice,
          monotonicSeconds: 1.0,
          wallDate: recentWall,
          name: "voice_user_transcript",
          sessionID: "ses_1",
          excerpt: previousExcerpt
        ),
      ]
    }

    for crashedLastRun in [false, true] {
      let supplement = await TeamFeedbackRuntime.makeTimelineSupplement(
        existing: ["screens": [["t": 0.0, "name": "Session"]]],
        enrollment: enrollment,
        practiceLane: false,
        reportID: UUID(),
        device: device,
        crashedLastRun: crashedLastRun,
        now: reportNow,
        diagnostics: diagnostics
      )
      let serialized = String(decoding: try JSONSerialization.data(withJSONObject: supplement), as: UTF8.self)
      #expect(!serialized.contains(currentExcerpt), "crashedLastRun=\(crashedLastRun)")
      #expect(!serialized.contains(previousExcerpt), "crashedLastRun=\(crashedLastRun)")
      #expect(serialized.contains("voice_user_transcript"), "crashedLastRun=\(crashedLastRun)")

      let report = try #require(supplement["problemReport"] as? [String: Any])
      let markdown = try #require(report["reportMarkdown"] as? String)
      let bundle = try #require(report["bundle"] as? [String: Any])
      let recentTimeline = try #require(bundle["recentTimeline"] as? [Any])
      let previousRun = try #require(bundle["previousRun"] as? String)
      #expect(!recentTimeline.isEmpty)
      #expect(!markdown.contains(currentExcerpt))
      #expect(!markdown.contains(previousExcerpt))
      #expect(!previousRun.contains(previousExcerpt))
    }
  }

  @Test func developerModeUploadRedactsVoiceCallLogSecrets() async throws {
    let log = VoiceCallLog(
      id: UUID(),
      startedAt: Date(timeIntervalSince1970: 1_000),
      endedAt: Date(timeIntervalSince1970: 1_010),
      title: "Call with sk-secret12345678",
      engine: "gptLive",
      spans: [
        VoiceCallLog.Span(
          id: "s1",
          track: .tool,
          start: 1,
          end: 2,
          label: "Bearer topsecret_token",
          detail: "https://user:pass@example.com/auth/connect/paircode123?api_key=k999"
        ),
      ],
      notes: [
        VoiceCallLog.Note(
          id: 1,
          t: 3,
          kind: .marker,
          text: "Basic dXNlcjpwYXNz 1234567890.abcdefghijklmnopqrstuv"
        ),
      ]
    )
    let captured = LockIsolated<Data?>(nil)
    let uploaded = await NetworkRetry.$policy.withValue(.once) {
      await DeveloperMode.upload(log) { request in
        captured.withValue { $0 = request.httpBody }
        let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
        return (Data(), response)
      }
    }
    #expect(uploaded)
    let body = try #require(captured.value)
    let text = String(decoding: body, as: UTF8.self)
    for secret in [
      "sk-secret12345678",
      "topsecret_token",
      "user:pass",
      "paircode123",
      "k999",
      "dXNlcjpwYXNz",
      "1234567890.abcdefghijklmnopqrstuv",
    ] {
      #expect(!text.contains(secret), "Leaked secret: \(secret)")
    }
    #expect(text.contains("sk-<redacted>"))
    #expect(text.contains("Bearer <redacted>"))
  }

  @MainActor
  @Test func developerModeOwnerReturnsNilWithoutPersistingWhenRandomBytesFails() {
    let keychain = KeychainStorage.inMemory()
    withDependencies {
      $0.keychainStorage = keychain
    } operation: {
      let failed = DeveloperMode.owner { buffer in
        for index in buffer.indices { buffer[index] = 0xAB }
        return errSecIO
      }
      #expect(failed == nil)
      #expect(keychain.data(for: "voice-call-upload-owner") == nil)

      let created = DeveloperMode.owner { buffer in
        for index in buffer.indices { buffer[index] = 0x2A }
        return errSecSuccess
      }
      #expect(created == String(repeating: "2a", count: 32))
      #expect(DeveloperMode.owner() == created)
    }
  }

  @Test func tuningLinkRejectsPrivateIPPrefixedPublicHosts() {
    for host in [
      "10.0.0.1.evil.com",
      "127.0.0.1.attacker.com",
      "evil.192.168.1.1.com",
      "10.0.0.1..",
    ] {
      #expect(!TuningLink.isPrivate(host), "\(host)")
      #expect(TuningLink("opencode://tune?u=wss://\(host)/phone&c=K7Q2MX") == nil, "\(host)")
    }
    for host in ["127.0.0.1", "100.101.102.103", "192.168.1.20", "10.0.0.4", "my-mac.tail1234.ts.net", "my-mac.local", "my-mac", "[::1]"] {
      #expect(TuningLink("opencode://tune?u=ws://\(host):4791/phone&c=K7Q2MX") != nil, "\(host)")
    }
  }
#endif
}
