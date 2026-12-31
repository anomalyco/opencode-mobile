import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

extension AgentFileCacheAndLimitTests {
  @Test func storedPreviewCopyWritesBytesAndValidatorsWithinItsLimit() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "agent-file-store-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: folder) }
    let destination = folder.appending(path: "key").appending(path: "sample.png")
    let sidecar = destination.appendingPathExtension("validators")
    let data = Data([1, 2, 3, 4])
    let validators = AgentFileLoader.Validators(entityTag: "\"v1\"", lastModified: "Wed, 01 Jan 2026 00:00:00 GMT")

    let earlier = Date().addingTimeInterval(-120)
    let later = Date().addingTimeInterval(120)
    AgentFileLoader.store(data, at: destination, validators: validators, maxBytes: 4, readAt: earlier)
    #expect(try Data(contentsOf: destination) == data)
    #expect(try JSONDecoder().decode(AgentFileLoader.Validators.self, from: Data(contentsOf: sidecar)) == validators)

    // A read that started before the copy was written doesn't replace it.
    AgentFileLoader.store(
      Data([5, 6]), at: destination, validators: AgentFileLoader.Validators(entityTag: "\"old\"", lastModified: nil),
      maxBytes: 4, readAt: earlier
    )
    #expect(try Data(contentsOf: destination) == data)
    #expect(try JSONDecoder().decode(AgentFileLoader.Validators.self, from: Data(contentsOf: sidecar)) == validators)

    // Over its limit: the previous copy and validators stay as they were.
    AgentFileLoader.store(
      Data([5, 6, 7, 8, 9]), at: destination, validators: AgentFileLoader.Validators(entityTag: "\"v2\"", lastModified: nil),
      maxBytes: 4, readAt: later
    )
    #expect(try Data(contentsOf: destination) == data)
    #expect(try JSONDecoder().decode(AgentFileLoader.Validators.self, from: Data(contentsOf: sidecar)) == validators)

    // No validators: the old sidecar is removed so it can't confirm another version.
    AgentFileLoader.store(
      Data([9]), at: destination, validators: AgentFileLoader.Validators(entityTag: nil, lastModified: nil), maxBytes: 4, readAt: later
    )
    #expect(try Data(contentsOf: destination) == Data([9]))
    #expect(!fm.fileExists(atPath: sidecar.path))
  }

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

// MARK: - Video headers

/// Builds the boxes of an MP4, small enough to read here.
private nonisolated enum MP4Fixture {
  static func word(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
  static func long(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
  static func box(_ type: String, _ body: [UInt8]) -> [UInt8] { word(UInt32(body.count + 8)) + Array(type.utf8) + body }

  static let upright: [Int32] = [1, 0, 0, 1]
  static let quarterTurn: [Int32] = [0, 1, -1, 0]
  static let threeQuarterTurn: [Int32] = [0, -1, 1, 0]

  static let ftyp = box("ftyp", Array("isom".utf8) + word(512) + Array("isomavc1".utf8))

  static func mvhd(duration: UInt32, timescale: UInt32 = 600) -> [UInt8] {
    box("mvhd", word(0) + word(0) + word(0) + word(timescale) + word(duration) + [UInt8](repeating: 0, count: 80))
  }

  static func trak(
    _ handler: String = "vide", codec: String = "avc1", width: UInt32 = 320, height: UInt32 = 100,
    matrix: [Int32] = upright, duration: UInt32 = 0, enabled: Bool = true,
    tables: Int = 0, notes: Int = 0
  ) -> [UInt8] {
    let m = matrix.map { word(UInt32(bitPattern: $0 * 65_536)) }
    let turn = m[0] + m[1] + word(0) + m[2] + m[3] + word(0) + word(0) + word(0) + word(0x4000_0000)
    let tkhd = word(enabled ? 1 : 0) + [UInt8](repeating: 0, count: 36) + turn + word(width << 16) + word(height << 16)
    let mdhd = word(0) + word(0) + word(0) + word(600) + word(duration) + word(0)
    let hdlr = word(0) + word(0) + Array(handler.utf8) + [UInt8](repeating: 0, count: 13)
    let entry = box(codec, [UInt8](repeating: 0, count: 78))
    let stbl = box("stsd", word(0) + word(1) + entry) + box("stsz", [UInt8](repeating: 0, count: tables))
    return box("trak", box("tkhd", tkhd) + box("mdia", box("mdhd", mdhd) + box("hdlr", hdlr) + box("free", [UInt8](repeating: 0, count: notes)) + box("minf", box("stbl", stbl))))
  }

  static func moov(_ children: [UInt8]...) -> [UInt8] { box("moov", children.flatMap(\.self)) }

  static func parse(_ bytes: [UInt8], total: Int? = nil) -> MP4HeaderParser.Result {
    MP4HeaderParser.parse(chunks: [.init(offset: 0, data: Data(bytes))], totalSize: UInt64(total ?? bytes.count))
  }

  static func shape(_ bytes: [UInt8]) -> CGSize? {
    if case let .parsed(header) = parse(bytes) { header.size } else { nil }
  }
}

extension AgentFileCacheAndLimitTests {
  @Test func aVideosFirstBytesGiveItsShapeAndLength() {
    typealias F = MP4Fixture
    let mdat = F.box("mdat", [UInt8](repeating: 1, count: 5_000))
    let expected = MP4HeaderParser.VideoHeader(size: CGSize(width: 320, height: 100), duration: 2.56, codecFourCC: "avc1", isPlayable: true)
    #expect(F.parse(F.ftyp + F.moov(F.mvhd(duration: 1_536), F.trak()) + mdat) == .parsed(expected))
    // Audio first, and boxes this doesn't know.
    #expect(F.parse(F.ftyp + F.box("free", [0, 0]) + F.moov(F.mvhd(duration: 1_536), F.box("iods", [1]), F.trak("soun", codec: "mp4a"), F.trak()) + mdat) == .parsed(expected))

    // A phone held upright records on its side and says so.
    #expect(F.shape(F.ftyp + F.moov(F.mvhd(duration: 1), F.trak(matrix: F.quarterTurn))) == CGSize(width: 100, height: 320))
    #expect(F.shape(F.ftyp + F.moov(F.mvhd(duration: 1), F.trak(matrix: F.threeQuarterTurn))) == CGSize(width: 100, height: 320))
    // A cover that's switched off isn't the picture.
    #expect(F.shape(F.ftyp + F.moov(F.mvhd(duration: 1), F.trak(width: 64, height: 64, enabled: false), F.trak())) == CGSize(width: 320, height: 100))

    // Fragmented: the header doesn't know how long it runs.
    let fragmented = F.parse(F.ftyp + F.moov(F.mvhd(duration: 0), F.trak(duration: 600), F.box("mvex", [])))
    #expect(fragmented == .parsed(.init(size: expected.size, duration: nil, codecFourCC: "avc1", isPlayable: true)))
    let fromTrack = F.parse(F.ftyp + F.moov(F.mvhd(duration: 0), F.trak(duration: 600)))
    #expect(fromTrack == .parsed(.init(size: expected.size, duration: 1, codecFourCC: "avc1", isPlayable: true)))
    // A codec AVFoundation has to judge.
    #expect(F.parse(F.ftyp + F.moov(F.mvhd(duration: 600), F.trak(codec: "hev1"))) == .parsed(.init(size: expected.size, duration: 1, codecFourCC: "hev1", isPlayable: nil)))
    #expect(F.parse(F.ftyp + F.moov(F.mvhd(duration: 600), F.trak("soun", codec: "mp4a"))) == .needsAVFoundation, "never hidden")
  }

  @Test func aVideoStillBeingWrittenIsToldApart() {
    typealias F = MP4Fixture
    let head = F.ftyp + F.word(100_000) + Array("mdat".utf8) + [UInt8](repeating: 1, count: 400)
    #expect(F.parse(head, total: 200_000) == .needRange(offset: UInt64(F.ftyp.count) + 100_000, length: 65_536), "its index is at the end")
    #expect(F.parse(head, total: 50_000) == .incomplete, "cut short inside its samples")
    #expect(F.parse(head, total: F.ftyp.count + 100_000) == .incomplete, "all samples, no index")
    #expect(F.parse(F.ftyp + F.word(0) + Array("mdat".utf8) + [1, 2, 3], total: 90_000) == .incomplete, "a recorder fills in the size when it stops")
    #expect(F.parse(F.ftyp) == .incomplete)
    let moov = F.moov(F.mvhd(duration: 600), F.trak())
    #expect(F.parse(F.ftyp + moov.dropLast(200)) == .incomplete)

    #expect(F.parse(Array("<!doctype html><html>…</html>".utf8)) == .notISOBMFF)
    #expect(F.parse([UInt8](repeating: 0, count: 4_096)) == .notISOBMFF)
    #expect(F.parse([1, 2, 3]) == .notISOBMFF)
    // Sizes that would wrap around, or that say a box is smaller than its own header.
    #expect(F.parse(F.ftyp + F.word(1) + Array("mdat".utf8) + F.long(.max) + [0, 0], total: 90_000) == .incomplete)
    #expect(F.parse(F.ftyp + F.word(1) + Array("mdat".utf8) + F.long(4) + [0, 0], total: 90_000) == .incomplete)
    #expect(F.parse(F.ftyp + F.word(3) + Array("free".utf8) + [0, 0], total: 90_000) == .incomplete)
    #expect(F.parse(F.ftyp + F.moov(F.word(9_999) + Array("trak".utf8))) == .incomplete)
  }

  @Test func aVideosIndexIsReachedInAFewSmallReads() async throws {
    typealias F = MP4Fixture
    func probe(_ file: [UInt8], ranges: Bool = true) async throws -> (MP4HeaderParser.Result, [UInt64]) {
      let reads = LockIsolated<[UInt64]>([])
      let result = try await MP4HeaderParser.probe(initial: Data(file.prefix(65_536)), totalSize: UInt64(file.count)) { offset, length in
        reads.withValue { $0.append(offset) }
        guard ranges else { return nil }
        #expect(length <= MP4HeaderParser.headerReadBytes)
        return Data(file.dropFirst(Int(offset)).prefix(length))
      }
      return (result, reads.value)
    }
    let mdat = F.box("mdat", [UInt8](repeating: 1, count: 300_000))
    let tail = F.ftyp + mdat + F.moov(F.mvhd(duration: 1_536), F.trak())
    let (parsed, reads) = try await probe(tail)
    #expect(parsed == .parsed(.init(size: CGSize(width: 320, height: 100), duration: 2.56, codecFourCC: "avc1", isPlayable: true)))
    #expect(reads == [UInt64(F.ftyp.count + mdat.count)])
    #expect(try await probe(tail, ranges: false).0 == .needsAVFoundation)
    #expect(try await probe(F.ftyp + mdat).0 == .incomplete)

    // A long film's sound comes first, with a table longer than all this may read: it's stepped over.
    let film = F.ftyp + F.moov(F.mvhd(duration: 1_536), F.trak("soun", codec: "mp4a", tables: 900_000), F.trak()) + mdat
    let (long, hops) = try await probe(film)
    #expect(long == parsed)
    #expect(hops.count == 1)
    // More hops than it's allowed: AVFoundation's to open, not a reason to hide it.
    let samples = (0..<6).flatMap { _ in F.box("mdat", [UInt8](repeating: 1, count: 70_000)) }
    let (scattered, tries) = try await probe(F.ftyp + samples + F.moov(F.mvhd(duration: 1), F.trak()))
    #expect(scattered == .needsAVFoundation)
    #expect(tries.count == MP4HeaderParser.maxRequests - 1)
  }

  // MARK: Folder listings

  private nonisolated static func listing(_ names: [String], folder: String = "Downloads") -> Data {
    let entries = names.map { #"{"type":"file","path":"\#(folder)/\#($0)"}"# }.joined(separator: ",")
    return Data(#"{"location":{"directory":"/home/kit","data":[{"path":"no.png","type":"file"}]},"data":[\#(entries)]}"#.utf8)
  }

  private nonisolated static func scan(_ data: Data, for names: [String], caseless: Bool = false, step: Int = 16_384, maxBytes: Int = .max, maxNames: Int = 32_768) -> (FolderListingScan.End?, FolderListingScan) {
    let scan = FolderListingScan(
      wanted: Set(names.map { FolderListingScan.hash($0, caseless: caseless) }), caseless: caseless, maxBytes: maxBytes, maxNames: maxNames
    )
    for start in stride(from: 0, to: data.count, by: step) {
      if let end = scan.consume(data.subdata(in: start..<min(start + step, data.count))) { return (end, scan) }
    }
    return (nil, scan)
  }

  @Test func aLongListingIsReadPieceByPieceAndNoFurtherThanNeeded() throws {
    let data = Self.listing((0..<20_000).map { "render-\($0).png" })
    let hash = { FolderListingScan.hash($0, caseless: false) }
    guard case let .listed(early)? = Self.scan(data, for: ["render-3.png", "render-40.png"]).0 else {
      Issue.record("Expected a listing")
      return
    }
    #expect(early.found == [hash("render-3.png"), hash("render-40.png")])
    #expect(early.scannedBytes == 16_384 && !early.isWhole)

    guard case let .listed(whole)? = Self.scan(data, for: ["render-3.png", "gone.png"], step: 7_777).0 else {
      Issue.record("Expected a listing")
      return
    }
    #expect(whole.found == [hash("render-3.png")] && whole.absent == [hash("gone.png")])
    #expect(whole.isWhole && whole.hashes.count == 20_000)

    #expect(Self.scan(data, for: ["gone.png"], maxBytes: 100_000).0 == .failed(nil), "past the limit it's no answer, never missing")
    #expect(Self.scan(data.dropLast(1_000), for: ["gone.png"]).0 == nil, "nor is one that was cut short")
    #expect(Self.scan(Data("<html>Sign in</html>".utf8), for: ["gone.png"]).0 == .failed(nil))

    // Asked while it's read: answered by the same read, unless the name may have gone by unseen.
    let (_, running) = Self.scan(data.prefix(200_000), for: ["gone.png"])
    #expect(running.join(hash("render-1.png")) && running.join(hash("render-19999.png")))
    guard case let .listed(joined)? = running.consume(data.dropFirst(200_000)) else {
      Issue.record("Expected a listing")
      return
    }
    #expect(joined.found == [hash("render-1.png"), hash("render-19999.png")])
    #expect(!running.join(hash("late.png")), "it's over")
    let (_, crowded) = Self.scan(data.prefix(200_000), for: ["gone.png"], maxNames: 100)
    #expect(!crowded.join(hash("render-500.png")))
  }

  @Test func namesAreReadThroughEscapesAndCompared() {
    let json = #"""
    {"data":[{"meta":{"path":"nested.png","type":"file"},"path":"a\/b \"c\" \\d.png","type":"file"},
    {"path":"caf\u00e9.png","type":"file"},{"path":"\ud83d\ude80.png","type":"file"},
    {"path":"C:\\Users\\Kit\\Shot.PNG","type":"file"},{"path":"folder.png\/","type":"directory"},{"path":"docs.png","type":"directory"}],
    "location":{}}
    """#
    func finds(_ name: String, caseless: Bool = false) -> Bool {
      // A byte at a time: an escape may be split anywhere.
      guard case let .listed(names)? = Self.scan(Data(json.utf8), for: [name], caseless: caseless, step: 1).0 else { return false }
      return !names.found.isEmpty
    }
    #expect(finds("café.png"))
    #expect(finds("cafe\u{301}.png"), "however its accent is written")
    #expect(finds("🚀.png"))
    #expect(finds("d.png"))
    #expect(!finds("nested.png"), "only an entry's own path counts")
    #expect(!finds("docs.png"), "a folder isn't a file")
    #expect(finds("shot.png", caseless: true) && !finds("shot.png"))
  }

  @Test func filesOutsideTheProjectShareOneListingAndStartNoLocation() async {
    let status = LockIsolated(200)
    let fixture = WireFixture { request in
      switch request.queryValue("path") {
      case "/Users/kit/a+b":
        .json(status: status.value, body: String(decoding: Self.listing((0..<9).map { "clip-\($0).mp4" }), as: UTF8.self))
      case "/Users/kit/gone": .json(status: 404, body: #"{"_tag":"FileNotFoundError","path":"/Users/kit/gone","message":"Directory not found"}"#)
      case "/Users/kit/elsewhere": .json(status: 404, body: "<h1>Not Found</h1>")
      default: .json(status: 500, body: #"{"name":"UnknownError"}"#)
      }
    }
    defer { fixture.close() }
    let scanner = FolderListingScanner(notificationCenter: NotificationCenter())
    let server = fixture.server
    func presence(_ path: String) async -> FolderListingScanner.Presence {
      guard let target = AgentFileReference(path: path).target(in: "/Users/kit/app") else { return .indeterminate }
      return await scanner.presence(of: target, server: server)
    }
    let answers = await withTaskGroup(of: (Int, FolderListingScanner.Presence).self) { group in
      for index in 0..<10 { group.addTask { (index, await presence("/Users/kit/a+b/clip-\(index).mp4")) } }
      var answers: [Int: FolderListingScanner.Presence] = [:]
      for await (index, answer) in group { answers[index] = answer }
      return answers
    }
    #expect(answers.filter { $0.value == .present }.count == 9 && answers[9] == .missing)
    #expect(fixture.requests.count == 1, "ten cards ask once")
    #expect(fixture.requests.allSatisfy { $0.path == "/api/fs/list" && $0.queryValue("location[directory]") == nil })
    // The whole folder is known now.
    #expect(await presence("/Users/kit/a+b/other.mp4") == .missing)
    #expect(fixture.requests.count == 1)

    // A failure afterwards says nothing.
    status.setValue(503)
    await scanner.forget(server: server.persistenceID)
    #expect(await presence("/Users/kit/a+b/clip-1.mp4") == .indeterminate)
    #expect(await presence("/Users/kit/gone/a.png") == .missing)
    #expect(await presence("/Users/kit/elsewhere/a.png") == .indeterminate, "a 404 that isn’t the server’s own")
    #expect(await presence("/Users/kit/odd/a.png") == .indeterminate)
  }

  @Test func foldersAreNamedAsTheServerLists() throws {
    func holding(_ path: String, _ directory: String? = "/work") throws -> (FolderListingScanner.Folder, String) {
      let target = try #require(AgentFileReference(path: path).target(in: directory))
      return try #require(FolderListingScanner.Folder.holding(target))
    }
    let root = try holding("/a.png"), nested = try holding("/tmp/x/a.png"), machine = try holding("lnx:/home/k/a.mp4")
    #expect(root.0.path == "/" && root.1 == "a.png")
    #expect(nested.0.path == "/tmp/x" && nested.1 == "a.png" && !nested.0.isCaseless)
    #expect(machine.0 == .init(path: "lnx:/home/k", isOnMachine: true) && machine.1 == "a.mp4")
    let windows = try holding(#"D:\shots\A.png"#, #"C:\Users\kit\app"#), drive = try holding(#"D:\A.png"#, #"C:\Users\kit\app"#)
    #expect(windows.0.path == "D:/shots" && windows.1 == "A.png" && windows.0.isCaseless)
    #expect(drive.0.path == "D:/")
  }

  @Test func onlyTheServersOwnErrorMeansNotFound() {
    func says(_ body: String?, status: Int = 404) -> Bool {
      AgentFileError.isAuthoritativeNotFound(status: status, body: body.map { Data($0.utf8) })
    }
    #expect(says(#"{"_tag":"FileNotFoundError","path":"a.png","message":"File not found: a.png"}"#))
    #expect(says(#"{"name":"FileNotFoundError","data":{"path":"a.png"}}"#))
    #expect(says(#"{"_tag":"BlobNotFoundError"}"#))
    #expect(says(#"{"_tag":"LocationNotFoundError"}"#))
    #expect(says(#"{"_tag":"MachineNotFoundError"}"#))
    #expect(says(#"{"_tag":"DeviceNotFoundError"}"#))
    #expect(!says(#"{"_tag":"SessionNotFoundError"}"#))
    #expect(!says(#"{"message":"FileNotFoundError"}"#))
    #expect(!says("<h1>404</h1>") && !says("") && !says(nil))
    #expect(!says(#"{"_tag":"FileNotFoundError"}"#, status: 500))
  }
}

// MARK: - Which files are there

/// A server's files, answered from memory.
private nonisolated final class FakeFiles: Sendable {
  let answers = LockIsolated<[String: MediaChecker.Answer]>([:])
  let listings = LockIsolated<[String: FolderListingScanner.Presence]>([:])
  let found = LockIsolated<[String]?>([])
  let reads = LockIsolated<[String]>([])
  let finds = LockIsolated<[String]>([])
  let listed = LockIsolated<[String]>([])
  let running = LockIsolated((now: 0, most: 0))
  /// While true, reads don't answer.
  let isHeld = LockIsolated(false)

  static func media(_ path: String, size: CGSize? = nil) -> ResolvedMedia {
    let reference = AgentFileReference(path: path)
    return ResolvedMedia(reference: reference, kind: reference.kind, pixelSize: size)
  }

  var checker: MediaChecker {
    MediaChecker(
      read: { [self] read in
        let path = read.target?.absolutePath ?? read.reference.path
        reads.withValue { $0.append(path) }
        running.withValue { $0.now += 1; $0.most = max($0.most, $0.now) }
        defer { running.withValue { $0.now -= 1 } }
        while isHeld.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return switch answers.value[path] {
        case let .found(media)?: .found(ResolvedMedia(reference: read.reference, kind: read.reference.kind, pixelSize: media.pixelSize))
        case let answer?: answer
        case nil: .missing
        }
      },
      presence: { [self] target, _ in
        listed.withValue { $0.append(target.absolutePath) }
        return listings.value[target.absolutePath] ?? .missing
      },
      find: { [self] _, directory, query in
        finds.withValue { $0.append(query) }
        return found.value?.map { OpenCodeAutocompleteFile(relativePath: $0, absolutePath: directory + "/" + $0, directory: directory) }
      }
    )
  }
}

extension AgentFileCacheAndLimitTests {
  private nonisolated static let box = OpenCodeServer(url: "https://box", username: "opencode", password: "pw")
  private nonisolated static let work = "/Users/kit/app"

  private func availability(
    _ files: FakeFiles, sizes: AgentImageSizeCache = .inMemory, defers: LockIsolated<Bool> = LockIsolated(false),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(600)) }
  ) -> MediaAvailability {
    MediaAvailability(checker: files.checker, sizes: sizes, sleep: sleep, shouldDefer: { defers.value })
  }

  @discardableResult
  private func watch(_ path: String, in store: MediaAvailability, fallbacks: [String] = [], visible: Bool = true) -> UUID {
    let token = UUID()
    store.watch(AgentFileReference(path: path), server: Self.box, directory: Self.work, fallbackPaths: fallbacks, isVisible: visible, token: token)
    return token
  }

  private func state(_ path: String, in store: MediaAvailability) -> MediaState {
    store.state(for: AgentFileReference(path: path), server: Self.box, directory: Self.work)
  }

  @Test func eachFileIsFoundMissingUnreadyOrOutside() async {
    let files = FakeFiles()
    let size = CGSize(width: 640, height: 360)
    files.answers.setValue([
      "\(Self.work)/there.png": .found(FakeFiles.media("there.png", size: size)),
      "\(Self.work)/recording.mp4": .unready(tag: "\"1\""),
    ])
    files.listings.setValue(["/tmp/there.mp4": .present, "/tmp/unknown.mp4": .indeterminate])
    let sizes = AgentImageSizeCache.inMemory
    let gone = AgentImagePreviews.Key(server: Self.box.persistenceID, path: "/Users/kit/app/docs/gone.png")
    sizes.store(size, for: gone)
    let store = availability(files, sizes: sizes)
    var changed: Set<String> = []
    store.onLayoutChange = { changed.insert($0.path) }
    let paths = ["there.png", "/Users/kit/app/docs/gone.png", "recording.mp4", "/tmp/there.mp4", "/tmp/gone.mp4", "/tmp/unknown.mp4", "main.swift"]
    #expect(state("there.png", in: store) == .pending)
    for path in paths { watch(path, in: store) }
    #expect(await eventually { paths.allSatisfy { self.state($0, in: store) != .pending } })

    #expect(state("there.png", in: store) == .found(FakeFiles.media("there.png", size: size)))
    #expect(state(paths[1], in: store) == .missing(generation: 0))
    #expect(state("recording.mp4", in: store) == .unready(tag: "\"1\"", generation: 0))
    #expect(state("/tmp/there.mp4", in: store).media?.reference.path == "/tmp/there.mp4")
    if case .deferredOutside = state("/tmp/there.mp4", in: store) {} else { Issue.record("A file outside waits for a tap") }
    #expect(state("/tmp/gone.mp4", in: store) == .missing(generation: 0))
    #expect(state("/tmp/unknown.mp4", in: store) == .transient(attempt: 1), "no answer never hides a file")
    #expect(state("main.swift", in: store).media != nil, "source keeps its link, unasked")
    #expect(Set(files.reads.value) == ["\(Self.work)/there.png", paths[1], "\(Self.work)/recording.mp4"], "nothing outside is read")

    #expect(sizes.size(for: .init(server: Self.box.persistenceID, path: "\(Self.work)/there.png")) == size)
    #expect(sizes.size(for: gone) == nil, "a file that's gone holds no place")
    #expect(changed.contains("\(Self.work)/there.png") && !changed.contains("\(Self.work)/recording.mp4"))
    #expect(store.isKnownMissing(AgentFileReference(path: "/tmp/gone.mp4"), server: Self.box, directory: Self.work))
  }

  @Test func noAnswerIsAskedAgainAFewTimesAndARefusalIsnt() async {
    let files = FakeFiles()
    files.answers.setValue(["\(Self.work)/slow.png": .unavailable(canRetry: true), "\(Self.work)/locked.png": .unavailable(canRetry: false)])
    let waits = LockIsolated<[Duration]>([])
    let store = availability(files, sleep: { wait in waits.withValue { $0.append(wait) } })
    let slow = watch("slow.png", in: store)
    watch("locked.png", in: store)
    #expect(await eventually { self.state("slow.png", in: store) == .transient(attempt: 4) })
    #expect(waits.value == MediaAvailability.retryDelays)
    #expect(files.reads.value.filter { $0.hasSuffix("locked.png") }.count == 1)
    #expect(files.reads.value.count == 5)

    // What's been seen stays, whatever a later read runs into.
    let reference = AgentFileReference(path: "slow.png")
    store.record(.found(FakeFiles.media("slow.png")), for: reference, server: Self.box, directory: Self.work)
    store.record(.transient(attempt: 1), for: reference, server: Self.box, directory: Self.work)
    #expect(await eventually { self.state("slow.png", in: store).media != nil })
    store.unwatch(token: slow)
  }

  @Test func onlyMissingFilesOnScreenAreLookedForAgain() async {
    let files = FakeFiles()
    files.answers.setValue(["\(Self.work)/there.png": .found(FakeFiles.media("there.png")), "\(Self.work)/half.mp4": .unready(tag: nil)])
    let store = availability(files)
    for path in ["there.png", "docs/gone.png", "half.mp4"] { watch(path, in: store) }
    let away = watch("docs/away.png", in: store)
    #expect(await eventually { ["there.png", "docs/gone.png", "half.mp4", "docs/away.png"].allSatisfy { self.state($0, in: store) != .pending } })
    store.unwatch(token: away)
    files.reads.setValue([])

    files.answers.withValue { $0["\(Self.work)/docs/gone.png"] = .found(FakeFiles.media("docs/gone.png")) }
    store.bumpGeneration(serverID: Self.box.persistenceID, directory: "/Users/kit/other")
    store.bumpGeneration(serverID: "another", directory: nil)
    try? await Task.sleep(for: .milliseconds(20))
    #expect(files.reads.value.isEmpty, "another project's files changed")
    store.bumpGeneration(serverID: Self.box.persistenceID, directory: Self.work)
    #expect(state("docs/gone.png", in: store).isMissing, "it stays as it is until there's an answer")
    #expect(await eventually { self.state("docs/gone.png", in: store).media != nil && self.state("half.mp4", in: store) == .unready(tag: nil, generation: 1) })
    #expect(Set(files.reads.value) == ["\(Self.work)/docs/gone.png", "\(Self.work)/half.mp4"])

    // One off screen is asked about when it's back.
    watch("docs/away.png", in: store)
    #expect(await eventually { self.state("docs/away.png", in: store) == .missing(generation: 1) })
    files.reads.setValue([])
    // A tool wrote one path: that file, and no other.
    files.answers.withValue { $0["\(Self.work)/docs/away.png"] = .found(FakeFiles.media("docs/away.png")) }
    store.recheckPath(serverID: Self.box.persistenceID, directory: Self.work, path: "docs/away.png")
    #expect(await eventually { self.state("docs/away.png", in: store).media != nil })
    #expect(files.reads.value == ["\(Self.work)/docs/away.png"])

    store.markMissing(serverID: Self.box.persistenceID, absolutePath: "\(Self.work)/there.png")
    #expect(await eventually { self.state("there.png", in: store).isMissing })
  }

  @Test func aFileStillBeingWrittenIsLookedAtAgainWhileItChanges() async {
    let files = FakeFiles()
    let path = "\(Self.work)/recording.mp4"
    files.answers.setValue([path: .unready(tag: "1")])
    let waits = LockIsolated<[Duration]>([])
    let store = availability(files, sleep: { wait in
      waits.withValue { $0.append(wait) }
      files.answers.withValue { $0[path] = waits.value.count < 2 ? .unready(tag: "2") : .found(FakeFiles.media("recording.mp4")) }
    })
    watch("recording.mp4", in: store)
    #expect(await eventually { self.state("recording.mp4", in: store).media != nil })
    #expect(waits.value == Array(MediaAvailability.unreadyDelays.prefix(2)))
    // One that never changes is asked about once more, not three times.
    files.answers.setValue(["\(Self.work)/empty.png": .unready(tag: "same")])
    let still = availability(files, sleep: { _ in })
    files.reads.setValue([])
    watch("empty.png", in: still)
    #expect(await eventually { files.reads.value.count == 2 })
    try? await Task.sleep(for: .milliseconds(20))
    #expect(files.reads.value.count == 2)
  }

  @Test func aBareNameIsFoundWhereAToolPutItOrByItsOnlyMatch() async {
    let files = FakeFiles()
    files.answers.setValue([
      "\(Self.work)/out/demo.mp4": .found(FakeFiles.media("demo.mp4")),
      "\(Self.work)/renders/shot.png": .found(FakeFiles.media("shot.png", size: CGSize(width: 4, height: 3))),
    ])
    files.found.setValue(["renders/shot.png"])
    let store = availability(files)
    watch("demo.mp4", in: store, fallbacks: ["\(Self.work)/out/demo.mp4"])
    #expect(await eventually { self.state("demo.mp4", in: store).media?.reference.path == "out/demo.mp4" })
    #expect(files.finds.value.isEmpty, "a tool's path costs no search")
    watch("shot.png", in: store)
    #expect(await eventually { self.state("shot.png", in: store).media?.reference.path == "renders/shot.png" })
    #expect(files.finds.value == ["shot.png"])
    #expect(await store.resolve(AgentFileReference(path: "shot.png"), server: Self.box, directory: Self.work).media != nil)
    // Neither a full path nor one off screen is searched for.
    watch("\(Self.work)/nope/a.png", in: store)
    watch("later.png", in: store, visible: false)
    #expect(await eventually { files.reads.value.contains("\(Self.work)/later.png") && self.state("\(Self.work)/nope/a.png", in: store).isMissing })
    #expect(files.finds.value == ["shot.png"] && state("later.png", in: store) == .pending)
    // A search that fails says nothing.
    files.found.setValue(nil)
    watch("unsure.png", in: store)
    #expect(await eventually { self.state("unsure.png", in: store) == .transient(attempt: 1) })
  }

  @Test func aKnown404SkipsTheDirectReadAndUsesCandidates() async {
    let files = FakeFiles()
    files.answers.setValue([
      "\(Self.work)/demo.mp4": .found(FakeFiles.media("demo.mp4")),
      "\(Self.work)/out/demo.mp4": .found(FakeFiles.media("demo.mp4")),
    ])
    let store = availability(files)
    let state = await store.resolve(
      AgentFileReference(path: "demo.mp4"), server: Self.box, directory: Self.work,
      fallbackPaths: ["\(Self.work)/out/demo.mp4"], skippingDirectRead: true
    )
    #expect(state.media?.reference.path == "out/demo.mp4")
    #expect(files.reads.value == ["\(Self.work)/out/demo.mp4"], "the direct path that just 404ed is not read again")
  }

  @Test func watchKeepsFallbackPathsWhenNoneAreGiven() async {
    let files = FakeFiles()
    files.answers.setValue(["\(Self.work)/out/demo.mp4": .found(FakeFiles.media("demo.mp4"))])
    let store = availability(files)
    let reference = AgentFileReference(path: "demo.mp4")
    watch("demo.mp4", in: store, fallbacks: ["\(Self.work)/out/demo.mp4"])
    #expect(await eventually { self.state("demo.mp4", in: store).media?.reference.path == "out/demo.mp4" })
    store.record(.missing(generation: 0), for: reference, server: Self.box, directory: Self.work)
    #expect(await eventually { self.state("demo.mp4", in: store).isMissing })
    watch("demo.mp4", in: store)
    store.bumpGeneration(serverID: Self.box.persistenceID, directory: Self.work)
    #expect(await eventually { self.state("demo.mp4", in: store).media?.reference.path == "out/demo.mp4" })
    #expect(files.finds.value.isEmpty, "the kept candidate answered before a search")
  }

  @Test func searchesStopAfterTwentyFourFindNothing() async {
    let files = FakeFiles()
    let store = availability(files)
    let paths = (0..<40).map { "junk-\($0).png" }
    for path in paths { watch(path, in: store) }
    #expect(await eventually { paths.allSatisfy { self.state($0, in: store).isMissing } })
    #expect(files.finds.value.count == MediaAvailability.maxFindMisses)
    #expect(files.running.value.most <= MediaAvailability.concurrentReads)
    store.bumpGeneration(serverID: Self.box.persistenceID, directory: Self.work)
    #expect(await eventually { paths.allSatisfy { self.state($0, in: store) == .missing(generation: 1) } })
    #expect(files.finds.value.count == MediaAvailability.maxFindMisses * 2, "and start again once something may have changed")
  }

  @Test func sixReadsAtOnceTheNewestOnScreenFirst() async {
    let files = FakeFiles()
    files.answers.setValue(["\(Self.work)/docs/6.png": .found(FakeFiles.media("docs/6.png"))])
    files.isHeld.setValue(true)
    let store = availability(files)
    var tokens: [UUID] = []
    for index in 0..<8 { tokens.append(watch("docs/\(index).png", in: store, visible: false)) }
    #expect(await eventually { files.reads.value.count == 6 && store.activeReadCount == 6 })
    let shown = watch("docs/shown.png", in: store)
    store.unwatch(token: tokens[7])
    // Scrolled away: its read stops, and the one on screen goes next.
    store.unwatch(token: tokens[0])
    #expect(await eventually { files.reads.value.count == 7 })
    #expect(files.reads.value.last == "\(Self.work)/docs/shown.png")
    #expect(files.running.value.most == 6)
    files.isHeld.setValue(false)
    #expect(await eventually { self.state("docs/6.png", in: store).media != nil && self.state("docs/shown.png", in: store).isMissing })
    #expect(state("docs/7.png", in: store) == .pending && state("docs/0.png", in: store) == .pending)
    store.unwatch(token: shown)
  }

  @Test func oneOutsideTheProjectNeverReadsAndLowDataModeWaits() async {
    let files = FakeFiles()
    files.answers.setValue(["\(Self.work)/a.png": .found(FakeFiles.media("a.png")), "\(Self.work)/a.pdf": .found(FakeFiles.media("a.pdf"))])
    let defers = LockIsolated(true)
    let store = availability(files, defers: defers)
    let resolve = { (path: String) in await store.resolve(AgentFileReference(path: path), server: Self.box, directory: Self.work) }
    #expect(await resolve("a.png") == .deferredConstrained(FakeFiles.media("a.png")))
    #expect(await resolve("a.pdf") == .found(FakeFiles.media("a.pdf")))
    #expect(await resolve("docs/gone.png") == .missing(generation: 0), "even then, a file that isn't there is hidden")
    defers.setValue(false)
    #expect(await resolve("a.png") == .found(FakeFiles.media("a.png")))
    // The system refused it all the same: asked once, not over and over.
    files.answers.withValue { $0["\(Self.work)/metered.png"] = .constrained }
    watch("metered.png", in: store)
    #expect(await eventually { self.state("metered.png", in: store) == .deferredConstrained(nil) })
    try? await Task.sleep(for: .milliseconds(20))
    #expect(files.reads.value.filter { $0.hasSuffix("metered.png") }.count == 1)
    // A home folder nobody knows isn't a sign that the file is missing.
    let tilde = await store.resolve(AgentFileReference(path: "~/x.png"), server: Self.box, directory: "/srv/app")
    #expect(tilde == .deferredOutside(MediaChecker.remembered(AgentFileReference(path: "~/x.png"), nil)))

    #expect(await MediaAvailability.testValue.resolve(AgentFileReference(path: "x.png"), server: Self.box, directory: nil).media != nil)
    #expect(AgentFileCheckClient.checks(AgentFileReference(path: "/tmp/outside.mp4"), directory: Self.work))
    #expect(!AgentFileCheckClient.checks(AgentFileReference(path: "a.swift"), directory: Self.work))
    let check = await withDependencies {
      $0.mediaAvailability = store
    } operation: {
      await AgentFileCheckClient.liveValue.check(Self.box, Self.work, AgentFileReference(path: "docs/gone.png"))
    }
    #expect(check == .missing)
  }

  @Test func aSmallReadTellsWhatsThere() async {
    typealias F = MP4Fixture
    // Padded so that every byte is under 128 and the fixture can send it as text.
    let moov = F.moov(F.mvhd(duration: 1_536), F.trak(tables: 250, notes: 72), F.box("free", [UInt8](repeating: 0, count: 32)))
    #expect(moov.allSatisfy { $0 < 128 })
    let clip = String(decoding: F.ftyp + moov + F.box("mdat", [UInt8](repeating: 1, count: 100)), as: UTF8.self)
    let recording = String(decoding: F.ftyp + F.word(0) + Array("mdat".utf8) + [UInt8](repeating: 1, count: 100), as: UTF8.self)
    let fixture = WireFixture { request in
      let name = String(request.path.split(separator: "/").last ?? "")
      func file(_ body: String) -> WireFixture.Reply {
        let bytes = Array(body.utf8)
        guard name != "whole.mp4", let range = request.headers["Range"]?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }), range.count == 2 else {
          return .json(status: 200, body: body, headers: ["Content-Length": "\(bytes.count)", "ETag": "\"1\""])
        }
        let part = bytes[min(range[0], bytes.count)..<min(range[1] + 1, bytes.count)]
        return .json(status: 206, body: String(decoding: part, as: UTF8.self), headers: [
          "Content-Range": "bytes \(range[0])-\(range[0] + part.count - 1)/\(bytes.count)", "ETag": "\"1\"",
        ])
      }
      switch name {
      case "clip.mp4", "whole.mp4": return request.headers["If-None-Match"] == "\"1\"" ? .status(304) : file(clip)
      case "recording.mp4": return file(recording)
      case "page.png", "clip.webm", "drawing.svg", "report.pdf": return file("<html>Not a picture</html>")
      case "empty.png": return .json(status: 416, body: "", headers: ["Content-Range": "bytes */0"])
      case "nothing.png": return .json(status: 200, body: "", headers: ["Content-Length": "0"])
      case "gone.png": return .json(status: 404, body: #"{"_tag":"FileNotFoundError","path":"gone.png","message":""}"#)
      case "locked.png": return .status(401)
      case "busy.png": return .status(503)
      case "dropped.png": return .failure(.networkConnectionLost)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    func read(_ path: String, known: MediaShape? = nil) async -> MediaChecker.Answer {
      let reference = AgentFileReference(path: path)
      return await MediaChecker.liveRead(.init(reference: reference, target: reference.target(in: "/work"), server: fixture.server, known: known))
    }
    for name in ["clip.mp4", "whole.mp4"] {
      guard case let .found(media) = await read(name) else {
        Issue.record("Expected \(name) to be found")
        continue
      }
      #expect(media.pixelSize == CGSize(width: 320, height: 100) && media.duration == 2.56 && media.isPlayable == true)
      #expect(media.byteCount == Int64(clip.utf8.count) && media.entityTag == "\"1\"" && media.supportsRanges == (name == "clip.mp4"))
    }
    let known = MediaShape(size: CGSize(width: 9, height: 9), duration: 3, isPlayable: true, entityTag: "\"1\"")
    guard case let .found(same) = await read("clip.mp4", known: known) else {
      Issue.record("Expected 304 to mean it's there")
      return
    }
    #expect(same.pixelSize == CGSize(width: 9, height: 9) && same.duration == 3)

    #expect(await read("recording.mp4") == .unready(tag: "\"1\""))
    #expect(await read("page.png") == .unready(tag: "\"1\""))
    #expect(await read("empty.png") == .unready(tag: nil))
    #expect(await read("nothing.png") == .unready(tag: nil))
    #expect(await read("gone.png") == .missing)
    #expect(await read("bare.png") == .unavailable(canRetry: true), "a 404 that isn't the server's own")
    #expect(await read("busy.png") == .unavailable(canRetry: true))
    #expect(await read("dropped.png") == .unavailable(canRetry: true))
    #expect(await read("locked.png") == .unavailable(canRetry: false))
    for name in ["clip.webm", "drawing.svg", "report.pdf"] {
      guard case let .found(media) = await read(name) else {
        Issue.record("Expected \(name) to be found")
        continue
      }
      #expect(media.isPlayable == (name == "report.pdf" ? nil : false))
    }
    #expect(fixture.requests.last?.headers["Range"] == "bytes=0-1", "two bytes tell whether a document is there")
  }

  @Test func anImagesReadTellsMissingFromUnreachable() async throws {
    let fixture = WireFixture { request in
      switch request.path {
      case "/api/fs/read/gone.png": .json(status: 404, body: #"{"name":"FileNotFoundError","data":{}}"#)
      case "/api/fs/read/empty.png": .json(status: 416, body: "", headers: ["Content-Range": "bytes */0"])
      case "/cdn/page.png": .json(status: 200, body: "<html>", headers: ["Content-Type": "text/html"])
      case "/cdn/retired.png": .status(410)
      case "/cdn/loop.png": .json(status: 302, body: "", headers: ["Location": "/cdn/loop.png"])
      case "/cdn/pair.png": .json(status: 302, body: "", headers: ["Location": "/auth/connect/ABCD-EFGH"])
      default: .status(404)
      }
    }
    defer { fixture.close() }
    func failure(_ path: String, isExternal: Bool = false) async -> AgentImageDownload.Failure? {
      do {
        _ = try await AgentImageDownload.load(
          URLRequest(url: URL(string: "https://\(fixture.host)\(path)")!), validators: nil, maxBytes: 1_000,
          isExternal: isExternal, server: isExternal ? nil : fixture.server, session: .shared
        ) { _ in }
        return nil
      } catch { return error as? AgentImageDownload.Failure }
    }
    #expect(await failure("/api/fs/read/gone.png") == .notFound)
    #expect(await failure("/api/fs/read/bare.png") == .failed)
    #expect(await failure("/api/fs/read/empty.png") == .empty)
    #expect(await failure("/cdn/bare.png", isExternal: true) == .notFound)
    #expect(await failure("/cdn/retired.png", isExternal: true) == .notFound)
    #expect(await failure("/cdn/page.png", isExternal: true) == .notImage)
    #expect(await failure("/cdn/loop.png", isExternal: true) == .notImage)
    #expect(fixture.requests.filter { $0.path == "/cdn/loop.png" }.count == 1 + RemoteImagePolicy.maxRedirects)
    #expect(await failure("/cdn/pair.png", isExternal: true) == .notImage)
    #expect(!fixture.requests.contains { $0.path.hasPrefix("/auth/") }, "a pairing code is never spent on a picture")

    let probe = { (path: String) in
      try await AgentImageProbe.load(URLRequest(url: URL(string: "https://\(fixture.host)\(path)")!), entityTag: nil, server: fixture.server)
    }
    #expect(try await probe("/api/fs/read/gone.png") == .notFound)
    #expect(try await probe("/api/fs/read/bare.png") == .unknown)
    await #expect(throws: AgentImageDownload.Failure.empty) { _ = try await probe("/api/fs/read/empty.png") }

    for allowed in ["https://example.com/a.png", "http://100.64.0.1:3000/a.png", "http://127.0.0.1:4096/a.png?sig=1"] {
      #expect(RemoteImagePolicy.allows(URL(string: allowed)!))
    }
    for refused in ["https://kit:secret@example.com/a.png", "https://box.ts.net/auth/connect/ABCD", "file:///etc/hosts", "data:image/png,x"] {
      #expect(!RemoteImagePolicy.allows(URL(string: refused)!))
    }
  }
}

// MARK: - Streaming

/// What AVFoundation would ask for, and what it was given.
private nonisolated final class FakeStreamingRequest: StreamingRequest, @unchecked Sendable {
  let wantedBytes: StreamingFileLoader.WantedBytes?
  let received = LockIsolated(Data())
  let length = LockIsolated<Int64?>(nil)
  let cancelled = LockIsolated(false)
  let result = LockIsolated<Result<Void, any Error>?>(nil)

  init(_ offset: Int64, _ length: Int, toEnd: Bool = false) { wantedBytes = .init(offset: offset, length: length, toEnd: toEnd) }

  var isCancelled: Bool { cancelled.value }
  func describe(contentType: String?, length: Int64?) { self.length.setValue(length) }
  func respond(with data: Data) { received.withValue { $0.append(data) } }
  func finish(_ error: (any Error)?) { result.setValue(error.map { .failure($0) } ?? .success(())) }
  var succeeded: Bool { if case .success? = result.value { true } else { false } }
  var failure: (any Error)? { if case let .failure(error)? = result.value { error } else { nil } }
}

extension AgentFileCacheAndLimitTests {
  @Test func aLongRangeIsReadInWindowsToItsEnd() {
    let mb: Int64 = 1_024 * 1_024
    typealias L = StreamingFileLoader
    #expect(L.window(offset: 0, end: nil, total: 40 * mb, isChunked: true) == 0...(16 * mb - 1))
    #expect(L.window(offset: 0, end: nil, total: 5 * mb, isChunked: true, windowBytes: 2 * mb) == 0...(2 * mb - 1))
    #expect(L.window(offset: 4 * mb, end: nil, total: 5 * mb, isChunked: true, windowBytes: 2 * mb) == (4 * mb)...(5 * mb - 1))
    #expect(L.window(offset: 5 * mb, end: nil, total: 5 * mb, isChunked: true) == nil)
    #expect(L.window(offset: 0, end: nil, total: nil, isChunked: true) == 0...(16 * mb - 1))
    #expect(L.window(offset: 10, end: 20, total: 15, isChunked: false) == 10...14)
    #expect(L.window(offset: 0, end: 3 * mb, total: nil, isChunked: false) == 0...(3 * mb - 1))

    func verdict(_ status: Int, tag: String? = nil, known: String? = nil, ifRange: Bool = false, delivered: Bool = true) -> L.Verdict {
      L.verdict(status: status, responseTag: tag, knownTag: known, sentIfRange: ifRange, hasDelivered: delivered)
    }
    #expect(verdict(206, tag: "W/\"1\"", known: "\"1\"") == .accept)
    #expect(verdict(206, tag: "\"2\"", known: "\"1\"") == .changed)
    #expect(verdict(206, tag: "\"2\"", known: "\"1\"", delivered: false) == .accept, "nothing of the old one was played")
    #expect(verdict(200, tag: "\"2\"", known: "\"1\"", ifRange: true) == .changed)
    #expect(verdict(200, tag: "\"2\"", known: "\"1\"", ifRange: true, delivered: false) == .readAgain(keepsTag: false))
    #expect(verdict(200, tag: "W/\"1\"", known: "W/\"1\"", ifRange: true) == .readAgain(keepsTag: true), "it doesn't compare weak tags")
    #expect(verdict(200) == .reject(.server(200)), "no ranges here: the caller downloads instead")
    #expect(verdict(404) == .reject(.notFound))
    #expect(verdict(503) == .retry(.server(503)))
  }

  @Test func streamingFollowsOneVersionOfTheFileToTheEnd() async throws {
    let body = String((0..<5_000_000).map { _ in "a" }) + "end"
    let bytes = Array(body.utf8)
    let tag = LockIsolated("\"1\"")
    let drops = LockIsolated(1)
    let fixture = WireFixture { request in
      guard let range = request.headers["Range"]?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }), range.count == 2 else { return .status(400) }
      if range[0] > 0, drops.withValue({ $0 -= 1; return $0 >= 0 }) { return .failure(.networkConnectionLost) }
      if let condition = request.headers["If-Range"], condition != tag.value { return .json(status: 200, body: "new", headers: ["ETag": tag.value]) }
      let end = min(range[1], bytes.count - 1)
      return .json(status: 206, body: String(decoding: bytes[range[0]...end], as: UTF8.self), headers: [
        "Content-Range": "bytes \(range[0])-\(end)/\(bytes.count)", "ETag": tag.value,
      ])
    }
    defer { fixture.close() }
    let url = try #require(URL(string: "https://\(fixture.host)/api/fs/read/film.mp4"))
    let loader = StreamingFileLoader(request: URLRequest(url: url), server: fixture.server, mime: "video/mp4", fileName: "film.mp4", windowBytes: 2 * 1_024 * 1_024)
    defer { loader.invalidate() }

    let whole = FakeStreamingRequest(0, 2, toEnd: true)
    loader.serve(whole)
    #expect(await eventually(timeout: .seconds(10), wallClock: true) { whole.result.value != nil })
    #expect(whole.succeeded && whole.received.value == Data(bytes))
    #expect(whole.length.value == Int64(bytes.count))
    let ranges = fixture.requests.compactMap { $0.headers["Range"] }
    #expect(ranges == ["bytes=0-2097151", "bytes=2097152-4194303", "bytes=2097152-4194303", "bytes=4194304-5000002"], "one dropped, and asked for again")
    #expect(fixture.requests.map { $0.headers["If-Range"] } == [nil, "\"1\"", "\"1\"", "\"1\""])
    #expect(fixture.requests.allSatisfy { $0.headers["Authorization"] == fixture.server.basicAuthorization })

    // Rendered again while it plays: the two are never joined.
    tag.setValue("\"2\"")
    let next = FakeStreamingRequest(1_000, 500)
    loader.serve(next)
    #expect(await eventually(timeout: .seconds(5), wallClock: true) { next.result.value != nil })
    #expect(next.failure != nil && next.received.value.isEmpty)
    #expect(loader.failureError == .network(AgentFileError.playbackFailedMessage))

    // A new player starts on the new version, though an earlier read saw the old one.
    let fresh = StreamingFileLoader(request: URLRequest(url: url), server: fixture.server, mime: "video/mp4", fileName: "film.mp4", entityTag: "\"1\"", totalLength: 9)
    defer { fresh.invalidate() }
    let start = FakeStreamingRequest(0, 2)
    fresh.serve(start)
    #expect(await eventually(timeout: .seconds(5), wallClock: true) { start.result.value != nil })
    #expect(start.succeeded && start.received.value == Data("aa".utf8) && start.length.value == Int64(bytes.count))

    let abandoned = FakeStreamingRequest(0, 2, toEnd: true)
    abandoned.cancelled.setValue(true)
    let sent = fixture.requests.count
    fresh.serve(abandoned)
    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.requests.count == sent && abandoned.result.value == nil)
  }

  @Test func droppedStreamsStopAfterTwoMoreTries() async throws {
    let fixture = WireFixture { request in request.path.hasSuffix("gone.mp4") ? .status(404) : .status(503) }
    defer { fixture.close() }
    func play(_ name: String) async throws -> (FakeStreamingRequest, StreamingFileLoader) {
      let url = try #require(URL(string: "https://\(fixture.host)/\(name)"))
      let loader = StreamingFileLoader(request: URLRequest(url: url), mime: nil, fileName: name)
      let request = FakeStreamingRequest(0, 2)
      loader.serve(request)
      #expect(await eventually(timeout: .seconds(5), wallClock: true) { request.result.value != nil })
      return (request, loader)
    }
    let (busy, loader) = try await play("busy.mp4")
    #expect(busy.failure != nil && loader.failureError == .server(503))
    #expect(fixture.requests.count == 3)
    let (_, missing) = try await play("gone.mp4")
    #expect(missing.failureError == .notFound && fixture.requests.count == 4, "nothing to try again")
  }
  @Test func videoStreamCacheCoalescesPersistsCompletesAndEvicts() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "vsc-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = VideoStreamCache(directory: dir, maxBytes: 1_000)
    let keyA = VideoStreamCache.cacheKey(serverID: "s1", source: "/Downloads/a.mp4", entityTag: "\"1\"")
    let keyB = VideoStreamCache.cacheKey(serverID: "s1", source: "/Downloads/b.mp4", entityTag: "\"1\"")
    let keyA2 = VideoStreamCache.cacheKey(serverID: "s1", source: "/Downloads/a.mp4", entityTag: "\"2\"")
    #expect(keyA != keyA2)
    #expect(VideoStreamCache.normalizedTag("W/\"abc\"") == "\"abc\"")

    // Out-of-order writes coalesce into one complete file and survive reopen.
    let leaseA = try #require(cache.open(key: keyA, totalLength: 600, entityTag: "\"1\"", mime: "video/mp4", fileName: "a.mp4"))
    #expect(!leaseA.entry.write(Data(repeating: 0x41, count: 200), at: 0))
    #expect(!leaseA.entry.write(Data(repeating: 0x43, count: 200), at: 400))
    #expect(leaseA.entry.availableLength(from: 0) == 200)
    #expect(leaseA.entry.availableLength(from: 200) == 0)
    #expect(leaseA.entry.missing(in: 0..<600) == [200..<400])
    #expect(cache.completeFileURL(key: keyA) == nil)
    #expect(leaseA.entry.write(Data(repeating: 0x42, count: 200), at: 200))
    #expect(leaseA.entry.isComplete && leaseA.entry.missing(in: 0..<600).isEmpty)
    #expect(leaseA.entry.read(at: 199, maxLength: 3) == Data([0x41, 0x42, 0x42]))
    leaseA.release()

    let reopened = VideoStreamCache(directory: dir, maxBytes: 1_000)
    let complete = try #require(reopened.completeFileURL(key: keyA, expectedLength: 600))
    #expect(try Data(contentsOf: complete).count == 600)
    #expect(reopened.retainedBytes == 600)

    // Writing B (600 B) exceeds 1,000 B cap and evicts unpinned A while keeping B.
    let leaseB = try #require(reopened.open(key: keyB, totalLength: 600, entityTag: "\"1\"", mime: "video/mp4", fileName: "b.mp4"))
    #expect(leaseB.entry.write(Data(repeating: 0x44, count: 600), at: 0))
    leaseB.release()
    #expect(reopened.completeFileURL(key: keyA) == nil)
    #expect(reopened.completeFileURL(key: keyB) != nil)
    #expect(reopened.retainedBytes == 600)
    // Files larger than the cache budget are skipped cleanly.
    #expect(reopened.open(key: keyA2, totalLength: 1_001, entityTag: "\"2\"", mime: "video/mp4", fileName: "a.mp4") == nil)
  }
  @Test func cachedStreamingCoalescesReadsServesSeekBackAndMaterializesGaps() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sfl-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
    let dest = FileManager.default.temporaryDirectory.appending(path: "sfl-out-\(UUID().uuidString)/clip.mp4")
    defer {
      try? FileManager.default.removeItem(at: dir)
      try? FileManager.default.removeItem(at: dest.deletingLastPathComponent())
    }
    let total = 300_000
    let bytes = Data((0..<total).map { UInt8(truncatingIfNeeded: ($0 * 31) & 0x7f) })
    let fixture = WireFixture { request in
      guard let range = request.headers["Range"]?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }), range.count == 2 else {
        return .status(400)
      }
      let end = min(range[1], total - 1)
      return .json(status: 206, body: String(decoding: bytes[range[0]...end], as: UTF8.self), headers: [
        "Content-Range": "bytes \(range[0])-\(end)/\(total)", "ETag": "W/\"v1\"",
      ])
    }
    defer { fixture.close() }
    let cache = VideoStreamCache(directory: dir, maxBytes: 10_000_000)
    let url = try #require(URL(string: "https://\(fixture.host)/api/fs/read/clip.mp4"))
    let loader = StreamingFileLoader(
      request: URLRequest(url: url), server: fixture.server, mime: "video/mp4", fileName: "clip.mp4",
      entityTag: "W/\"v1\"", totalLength: Int64(total), cache: cache, cacheSource: "/Downloads/clip.mp4",
      mode: .playback, trustsMetadata: true, windowBytes: 120_000
    )
    defer { loader.invalidate() }

    // Initial 2-byte read + small 64 KiB read coalesce into one 120 KB window.
    let head = FakeStreamingRequest(0, 2)
    loader.serve(head)
    #expect(await eventually(timeout: .seconds(5), wallClock: true) { head.succeeded })
    #expect(head.received.value == bytes.prefix(2) && head.length.value == Int64(total))
    let first = FakeStreamingRequest(10_000, 65_536)
    loader.serve(first)
    #expect(await eventually(timeout: .seconds(5), wallClock: true) { first.succeeded })
    #expect(first.received.value == bytes[10_000..<75_536])
    let afterFirst = fixture.requests.count
    #expect(afterFirst == 1, "coalesced into 1 upstream window: \(fixture.requests.compactMap { $0.headers["Range"] })")

    // Seek back inside the cached window hits disk with zero new HTTP requests.
    let back = FakeStreamingRequest(4_000, 20_000)
    loader.serve(back)
    #expect(await eventually(timeout: .seconds(5), wallClock: true) { back.succeeded })
    #expect(back.received.value == bytes[4_000..<24_000])
    #expect(fixture.requests.count == afterFirst)

    // Materialize downloads only the remaining uncached tail and keeps the filename.
    let probe = AgentFileProbe(size: Int64(total), mime: "video/mp4", supportsRanges: true, entityTag: "W/\"v1\"")
    let saved = try #require(try await StreamingFileLoader.materialize(
      request: URLRequest(url: url), server: fixture.server, source: "/Downloads/clip.mp4",
      probe: probe, fileName: "clip.mp4", to: dest, cache: cache, progress: { _, _ in }
    ))
    #expect(saved.lastPathComponent == "clip.mp4")
    #expect(try Data(contentsOf: saved) == bytes)
    #expect(fixture.requests.last?.headers["Range"] == "bytes=120000-299999")
    let beforeRepeat = fixture.requests.count
    // A second materialize is completely free (0 network requests).
    _ = try #require(try await StreamingFileLoader.materialize(
      request: URLRequest(url: url), server: fixture.server, source: "/Downloads/clip.mp4",
      probe: probe, fileName: "clip.mp4", to: dest, cache: cache, progress: { _, _ in }
    ))
    #expect(fixture.requests.count == beforeRepeat)
  }
}
