import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct SessionSheetStaleTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")

  private func session(_ id: String = "ses_current", title: String = "Current") -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title, projectID: "prj", directory: "/work/app",
      updatedAt: Date(timeIntervalSince1970: 100)
    )
  }

  @Test func staleCompactForkExportAndAlwaysNotifyCompletionsAreIgnored() async {
    let removed = LockIsolated<[URL]>([])
    let exportedURL = FileManager.default.temporaryDirectory
      .appending(path: "stale-export-\(UUID().uuidString)", directoryHint: .isDirectory)
      .appending(path: "Session.md")
    let forked = session("ses_forked", title: "Forked")
    let error = OpenCodeClientError(message: "Boom")
    var initial = SessionSheetFeature.State(server: server, sessionID: "ses_current")
    initial.operation = .compacting
    initial.alwaysNotifyPending = true

    let store = TestStore(initialState: initial) {
      SessionSheetFeature()
    } withDependencies: {
      $0.haptics.play = { _ in Issue.record("Stale completion must stay quiet") }
      $0.sessionExport.remove = { url in removed.withValue { $0.append(url) } }
    }

    await store.send(.compactFinished(nil, model: model, sessionID: "ses_other"))
    await store.send(.compactFinished(error, model: nil, sessionID: "ses_other"))
    await store.send(.forkFinished(.success(forked), sessionID: "ses_other"))
    await store.send(.forkFinished(.failure(error), sessionID: "ses_other"))
    await store.send(.exportFinished(.success(exportedURL), sessionID: "ses_other"))
    await store.send(.exportFinished(.failure(error), sessionID: "ses_other"))
    await store.send(.alwaysNotifyFinished(false, nil, sessionID: "ses_other"))
    await store.send(.alwaysNotifyFinished(false, error, sessionID: "ses_other"))
    await store.finish()

    #expect(removed.value == [exportedURL])
    #expect(store.state.operation == .compacting)
    #expect(store.state.alwaysNotifyPending == true)
    #expect(store.state.exportedFile == nil)
    #expect(store.state.failure == nil)
  }

  @Test func cancellingExportRemovesFileReturnedAfterCancellation() async {
    let removed = LockIsolated<[URL]>([])
    let exportedURL = FileManager.default.temporaryDirectory
      .appending(path: "cancelled-export-\(UUID().uuidString)", directoryHint: .isDirectory)
      .appending(path: "Session.md")
    let writeStarted = LockIsolated(false)
    let gate = LockIsolated<(continuation: CheckedContinuation<URL, Never>?, cancelled: Bool)>((nil, false))

    let store = TestStore(initialState: SessionSheetFeature.State(server: server, sessionID: "ses_current")) {
      SessionSheetFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.exportSession = { _, _ in Data("{}".utf8) }
      $0.sessionExport.write = { _, _, _, _ in
        await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            let resumeNow = gate.withValue { state -> Bool in
              if state.cancelled { return true }
              state.continuation = continuation
              return false
            }
            writeStarted.setValue(true)
            if resumeNow { continuation.resume(returning: exportedURL) }
          }
        } onCancel: {
          let pending = gate.withValue { state -> CheckedContinuation<URL, Never>? in
            state.cancelled = true
            let current = state.continuation
            state.continuation = nil
            return current
          }
          pending?.resume(returning: exportedURL)
        }
      }
      $0.sessionExport.remove = { url in removed.withValue { $0.append(url) } }
    }

    let exportTask = await store.send(.exportTapped(.markdown, title: "Current")) {
      $0.operation = .exporting(.markdown)
    }
    #expect(await eventually { writeStarted.value })

    await exportTask.cancel()
    await store.finish()

    #expect(removed.value == [exportedURL])
    #expect(store.state.exportedFile == nil)
  }
}
