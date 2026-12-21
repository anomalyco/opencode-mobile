import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

extension AgentFileCacheAndLimitTests {
  @Test func trimEvictsOldestFoldersIncludingSidecarsAndKeepsKeptFolder() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "agent-file-trim-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    func populate(_ key: String, age: TimeInterval) throws {
      let folder = dir.appending(path: key, directoryHint: .isDirectory)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      var file = folder.appending(path: "doc.bin")
      var sidecar = file.appendingPathExtension("validators")
      try Data(repeating: 1, count: 100).write(to: file)
      try Data(repeating: 2, count: 25).write(to: sidecar)
      let date = Date().addingTimeInterval(-age)
      var values = URLResourceValues()
      values.contentAccessDate = date
      values.contentModificationDate = date
      try file.setResourceValues(values)
      try sidecar.setResourceValues(values)
    }

    try populate("kept", age: 500)
    try populate("old", age: 300)
    try populate("mid", age: 100)

    #expect(AgentFileLoader.trim(dir, to: 500) == 375)
    #expect(AgentFileLoader.trim(dir, to: 250, keeping: "kept") == 250)
    #expect(!fm.fileExists(atPath: dir.appending(path: "old").path))
    #expect(!fm.fileExists(atPath: dir.appending(path: "old/doc.bin.validators").path))
    #expect(fm.fileExists(atPath: dir.appending(path: "mid/doc.bin").path))
    #expect(fm.fileExists(atPath: dir.appending(path: "kept/doc.bin").path))

    #expect(AgentFileLoader.trim(dir, to: 0, keeping: "kept") == 125)
    #expect(!fm.fileExists(atPath: dir.appending(path: "mid").path))
    #expect(fm.fileExists(atPath: dir.appending(path: "kept/doc.bin").path))
  }

  @Test func notModified304PreservesModificationDate() async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "agent-file-304-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }

    var destination = folder.appending(path: "note.txt")
    try Data("cached".utf8).write(to: destination)
    let sidecar = destination.appendingPathExtension("validators")
    try JSONEncoder().encode(AgentFileLoader.Validators(entityTag: "\"v1\"", lastModified: nil)).write(to: sidecar)
    let originalModified = Date(timeIntervalSince1970: 1_700_000_000)
    var values = URLResourceValues()
    values.contentModificationDate = originalModified
    values.contentAccessDate = originalModified
    try destination.setResourceValues(values)

    let request = URLRequest(url: try #require(URL(string: "https://example.invalid/note.txt")))
    let returned = try await AgentFileLoader.download(request, to: destination, transfer: { req, _ in
      #expect(req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
      let temp = FileManager.default.temporaryDirectory.appending(path: "agent-file-empty-\(UUID().uuidString)")
      try Data().write(to: temp)
      let response = HTTPURLResponse(url: req.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: nil)!
      return (temp, response)
    }, progress: { _, _ in })

    #expect(returned == destination)
    destination.removeAllCachedResourceValues()
    let updatedModified = try destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    #expect(updatedModified == originalModified)
  }

  @Test func downloadPreservesExceededLimitForDeclaredAndUnknownSizes() async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "agent-file-exceeded-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: folder) }
    let destination = folder.appending(path: "payload.bin")

    let fixture = WireFixture { req in
      if req.path == "/known" {
        return .open(status: 200, body: String(repeating: "a", count: 32), headers: ["Content-Length": "500", "Content-Type": "application/octet-stream"])
      }
      return .open(status: 200, body: String(repeating: "b", count: 120), headers: ["Content-Type": "application/octet-stream"])
    }
    defer { fixture.close() }

    await #expect(throws: AgentFileError.exceededLimit(bytes: 500)) {
      let url = try #require(URL(string: "https://\(fixture.host)/known"))
      _ = try await AgentFileLoader.download(URLRequest(url: url), to: destination, maxBytes: 100, progress: { _, _ in })
    }
    await #expect(throws: AgentFileError.exceededLimit(bytes: nil)) {
      let url = try #require(URL(string: "https://\(fixture.host)/unknown"))
      _ = try await AgentFileLoader.download(URLRequest(url: url), to: destination, maxBytes: 100, progress: { _, _ in })
    }
    #expect(!fm.fileExists(atPath: destination.path))
  }

  @Test func cachedFileGrowthRoutesToConfirmLargeAndProceedsWhenConfirmed() async throws {
    let fm = FileManager.default
    let grown = String(repeating: "g", count: 200)
    let knownHits = LockIsolated(0)
    let unknownHits = LockIsolated(0)
    let fixture = WireFixture { req in
      // Disable CFNetwork's 512-byte text/plain MIME-sniff buffer on held-open
      // replies so URLSession delivers the first chunk instead of waiting 60 s.
      if req.path == "/api/fs/read/known.txt" {
        let hit = knownHits.withValue { $0 += 1; return $0 }
        if hit == 1 {
          return .open(status: 200, body: String(repeating: "g", count: 32), headers: ["Content-Length": "200", "Content-Type": "text/plain", "X-Content-Type-Options": "nosniff"])
        }
        return .json(status: 200, body: grown, headers: ["Content-Length": "200", "Content-Type": "text/plain"])
      }
      let hit = unknownHits.withValue { $0 += 1; return $0 }
      if hit == 1 {
        return .open(status: 200, body: String(repeating: "u", count: 120), headers: ["Content-Type": "text/plain", "X-Content-Type-Options": "nosniff"])
      }
      return .json(status: 200, body: grown, headers: ["Content-Type": "text/plain"])
    }
    let knownFile = ViewerFile(reference: AgentFileReference(path: "known.txt"), directory: "/work")
    let unknownFile = ViewerFile(reference: AgentFileReference(path: "unknown.txt"), directory: "/work")
    let knownCached = AgentFileLoader.cacheURL(server: fixture.server, absolutePath: "/work/known.txt", name: "known.txt")
    let unknownCached = AgentFileLoader.cacheURL(server: fixture.server, absolutePath: "/work/unknown.txt", name: "unknown.txt")
    defer {
      fixture.close()
      try? fm.removeItem(at: knownCached.deletingLastPathComponent())
      try? fm.removeItem(at: unknownCached.deletingLastPathComponent())
    }
    for url in [knownCached, unknownCached] {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("old".utf8).write(to: url)
    }

    var knownPhases: [ViewerFile.Phase] = []
    for await phase in knownFile.phases(server: fixture.server, confirmedSize: nil, confirmationBytes: 64) {
      knownPhases.append(phase)
    }
    #expect(knownPhases.last == .confirmLarge(size: 200))
    #expect(try Data(contentsOf: knownCached) == Data("old".utf8))

    var confirmedKnown: [ViewerFile.Phase] = []
    for await phase in knownFile.phases(server: fixture.server, confirmedSize: 200, confirmationBytes: 64) {
      confirmedKnown.append(phase)
    }
    #expect(confirmedKnown.first == .downloading(received: 0, expected: 200))
    if case let .ready(.text(doc), localURL) = confirmedKnown.last {
      #expect(doc.lines.map { String($0.characters) }.joined(separator: "\n") == grown && localURL == knownCached)
    } else {
      Issue.record("Expected ready text after confirming cached growth, got \(confirmedKnown)")
    }
    #expect(try Data(contentsOf: knownCached) == Data(grown.utf8))

    var unknownPhases: [ViewerFile.Phase] = []
    for await phase in unknownFile.phases(server: fixture.server, confirmedSize: nil, confirmationBytes: 64) {
      unknownPhases.append(phase)
    }
    #expect(unknownPhases.last == .confirmLarge(size: nil))

    var confirmedUnknown: [ViewerFile.Phase] = []
    for await phase in unknownFile.phases(server: fixture.server, confirmedSize: 0, confirmationBytes: 64) {
      confirmedUnknown.append(phase)
    }
    #expect(confirmedUnknown.first == .downloading(received: 0, expected: nil))
    #expect(try Data(contentsOf: unknownCached) == Data(grown.utf8))
  }

  @Test func unknownLengthColdDownloadRoutesToConfirmLargeAndProceedsWhenConfirmed() async throws {
    let fm = FileManager.default
    let fullBody = String(repeating: "u", count: 120)
    let downloadHits = LockIsolated(0)
    let fixture = WireFixture { req in
      if req.headers["Range"] != nil {
        return .json(status: 200, body: "", headers: ["Content-Type": "text/plain"])
      }
      let hit = downloadHits.withValue { $0 += 1; return $0 }
      if hit == 1 {
        // Disable CFNetwork's 512-byte text/plain MIME-sniff buffer on the held-open reply.
        return .open(status: 200, body: fullBody, headers: ["Content-Type": "text/plain", "X-Content-Type-Options": "nosniff"])
      }
      return .json(status: 200, body: fullBody, headers: ["Content-Type": "text/plain"])
    }
    let file = ViewerFile(reference: AgentFileReference(path: "stream.txt"), directory: "/work")
    let cached = AgentFileLoader.cacheURL(server: fixture.server, absolutePath: "/work/stream.txt", name: "stream.txt")
    defer {
      fixture.close()
      try? fm.removeItem(at: cached.deletingLastPathComponent())
    }

    var phases: [ViewerFile.Phase] = []
    for await phase in file.phases(server: fixture.server, confirmedSize: nil, confirmationBytes: 64) {
      phases.append(phase)
    }
    #expect(phases == [.downloading(received: 0, expected: nil), .confirmLarge(size: nil)])
    #expect(!fm.fileExists(atPath: cached.path))

    var confirmedPhases: [ViewerFile.Phase] = []
    for await phase in file.phases(server: fixture.server, confirmedSize: 0, confirmationBytes: 64) {
      confirmedPhases.append(phase)
    }
    #expect(confirmedPhases.first == .downloading(received: 0, expected: nil))
    if case let .ready(.text(doc), localURL) = confirmedPhases.last {
      #expect(doc.lines.map { String($0.characters) }.joined(separator: "\n") == fullBody && localURL == cached)
    } else {
      Issue.record("Expected ready text after confirming unknown-length download, got \(confirmedPhases)")
    }
    #expect(try Data(contentsOf: cached) == Data(fullBody.utf8))

    // Confirming an unknown-size prompt through FullscreenViewerFeature passes confirmedSize = 0 (unbounded, indeterminate).
    try fm.removeItem(at: cached.deletingLastPathComponent())
    let preview = TranscriptImagePreview(file: file.reference, server: fixture.server, directory: "/work")
    var initial = FullscreenViewerFeature.State(preview: preview)
    initial.preview.pages[0].phase = .confirmLarge(size: nil)
    let store = TestStore(initialState: initial) { FullscreenViewerFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.loadFile(confirmed: true)) {
      $0.selectedPage?.phase = .opening
    }
    await store.receive(\.fileUpdated) {
      $0.selectedPage?.phase = .downloading(received: 0, expected: nil)
    }
    await store.receive(\.fileUpdated)
    await store.finish()
    if case let .ready(.text(doc), localURL) = store.state.selectedPage?.phase {
      #expect(doc.lines.map { String($0.characters) }.joined(separator: "\n") == fullBody && localURL == cached)
    } else {
      Issue.record("Expected reducer to finish confirmed unknown-length download, got \(String(describing: store.state.selectedPage?.phase))")
    }
  }
}
