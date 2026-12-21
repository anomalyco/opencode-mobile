import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SubstratePolishTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func makeWindow(frame: CGRect = CGRect(x: 0, y: 0, width: 320, height: 480)) -> UIWindow {
    let window: UIWindow
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window = UIWindow(windowScene: scene)
      window.frame = frame
    } else {
      window = UIWindow(frame: frame)
    }
    return window
  }

  private func makeSession(_ id: String, title: String) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 1_000),
      idleMilliseconds: 2_000, viewedMilliseconds: 2_000
    )
  }

  // MARK: Error sanitization

  @Test func sanitizedDetailDropsRawTransportAndHTTPMessages() {
    #expect(ServerConnectionNotice.sanitizedDetail(nil) == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("   ") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("The server returned HTTP 500.") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("The operation couldn’t be completed. (NSURLErrorDomain error -1005.)") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("The operation couldn't be completed.") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("NSCocoaErrorDomain error 256") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("kCFErrorDomainCFNetwork error -1009") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("OpenCodeClientError(message: boom)") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("NSError code 42") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("Couldn’t connect to the server") == nil)
    #expect(ServerConnectionNotice.sanitizedDetail("  Offline  ") == "Offline")
    #expect(ServerConnectionNotice.sanitizedDetail("The folder is gone") == "The folder is gone")
  }

  @Test func folderBrowserSanitizesRawClientErrors() async {
    let route = FolderBrowserFeature.Route(path: "/srv/code")
    let rawError = OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500)
    let store = TestStore(initialState: FolderBrowserFeature.State(server: server)) {
      FolderBrowserFeature()
    } withDependencies: {
      $0.openCodeClient.listDirectory = { _, _ throws(OpenCodeClientError) in throw rawError }
    }
    await store.send(.folderAppeared(route)) {
      $0.listings[route] = .loading
    }
    await store.receive(\.listed) {
      $0.listings[route] = .failed("")
    }
  }

  @Test func inboxSidebarSanitizesRawArchiveAndUnarchiveErrors() async {
    let clock = TestClock()
    let rawHTTP = OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
    let rawNS = OpenCodeClientError(message: "The operation couldn’t be completed. (NSURLErrorDomain error -1005.)")
    let archived = makeSession("s_arch", title: "Archived")

    var initial = InboxSidebarFeature.State(server: server)
    initial.status.archivedIDs = ["s1", "s2", "s3"]
    initial.status.archived.unarchivingIDs = ["s_arch"]
    let store = TestStore(initialState: initial) {
      InboxSidebarFeature()
    } withDependencies: {
      $0.continuousClock = clock
    }

    await store.send(.archiveResponse(sessionID: "s1", title: "Alpha", error: rawHTTP)) {
      $0.status.archivedIDs = ["s2", "s3"]
      $0.status.archiveError = "Couldn’t archive “Alpha”"
    }
    await store.send(.archived(.unarchiveResponse(archived, error: rawNS))) {
      $0.status.archived.unarchivingIDs = []
      $0.status.archiveError = "Couldn’t unarchive “Archived”"
    }
    await store.send(.selection(.archiveFinished(archived: [], failed: [
      .init(sessionID: "s2", title: "Beta", error: rawHTTP),
      .init(sessionID: "s3", title: "Gamma", error: rawHTTP),
    ]))) {
      $0.status.archivedIDs = []
      $0.status.archiveError = "Couldn’t archive 2 sessions"
    }
    await clock.advance(by: .seconds(3))
    await store.receive(\.archiveErrorCleared) {
      $0.status.archiveError = nil
    }
    #expect(InboxSidebarFeature.errorMessage("Couldn’t delete “Beta”", for: rawHTTP) == "Couldn’t delete “Beta”")
    #expect(InboxSidebarFeature.errorMessage("Couldn’t delete 2 sessions", for: OpenCodeClientError(message: "Offline")) == "Couldn’t delete 2 sessions. Offline")
  }

  @Test func modelVisibilitySanitizesRawErrorsAndKeepsCleanDetail() async {
    let store = TestStore(initialState: ModelVisibilitySettingsFeature.State(server: server)) {
      ModelVisibilitySettingsFeature()
    }
    let clean = OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401)
    await store.send(.modelsLoaded(.failure(clean))) {
      $0.loadError = "The server rejected these credentials."
    }
    let raw = OpenCodeClientError(message: "The operation couldn’t be completed. (NSURLErrorDomain error -1001.)")
    await store.send(.modelsLoaded(.failure(raw))) {
      $0.loadError = ModelVisibilitySettingsFeature.fallbackLoadError
    }
  }

  // MARK: Drawer row emphasis

  @Test func drawerRowEmphasisWeightUsesSuppliedUnreadAndReadWeights() {
    #expect(DrawerRowEmphasis.selected.weight(unread: .semibold, read: .medium) == .semibold)
    #expect(DrawerRowEmphasis.active.weight(unread: .semibold, read: .medium) == .semibold)
    #expect(DrawerRowEmphasis.read.weight(unread: .semibold, read: .medium) == .medium)
    #expect(DrawerRowEmphasis.muted.weight(unread: .semibold, read: .medium) == .regular)
  }

  // MARK: Transcript selection anchor and bands

  @Test func transcriptSelectionAnchorSkipsRedundantNotifications() {
    let window = makeWindow()
    let collection = TranscriptCollectionView(frame: window.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    let anchor = TranscriptSelectionAnchorView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
    window.addSubview(collection)
    collection.addSubview(anchor)
    defer {
      collection.selectionRegistry.onChange = nil
      anchor.removeFromSuperview()
      collection.removeFromSuperview()
      window.isHidden = true
    }

    var notifications = 0
    collection.selectionRegistry.onChange = { notifications += 1 }

    let key = TranscriptSelectionLeafKey(itemID: "a1", blockID: 0)
    // Register notifies once; update does not double-notify.
    anchor.update(key: key, layout: nil)
    #expect(notifications == 1)
    // Identical update is a no-op.
    anchor.update(key: key, layout: nil)
    #expect(notifications == 1)

    // First layout pass notifies; repeated layout with the same frame/bounds does not.
    anchor.layoutSubviews()
    #expect(notifications == 2)
    anchor.layoutSubviews()
    #expect(notifications == 2)

    // Moving or resizing notifies once.
    anchor.frame = CGRect(x: 4, y: 8, width: 120, height: 20)
    anchor.layoutSubviews()
    #expect(notifications == 3)

    // Removing from the window stops layout notifications.
    anchor.removeFromSuperview()
    anchor.frame = CGRect(x: 0, y: 0, width: 80, height: 20)
    anchor.layoutSubviews()
    #expect(notifications == 3)

    // Clearing the key notifies once; repeating it does not.
    anchor.update(key: nil, layout: nil)
    #expect(notifications == 4)
    anchor.update(key: nil, layout: nil)
    #expect(notifications == 4)
  }

  @Test func transcriptReplySelectionPrunesInactiveAndDeallocatedBands() {
    let window = makeWindow()
    let collection = TranscriptCollectionView(frame: window.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    let selection = TranscriptReplySelectionView(frame: collection.bounds)
    selection.registry = collection.selectionRegistry
    selection.listView = collection
    window.addSubview(collection)
    collection.addSubview(selection)
    defer {
      selection.clearSelection()
      selection.removeFromSuperview()
      collection.removeFromSuperview()
      window.isHidden = true
    }

    let keyA = TranscriptSelectionLeafKey(itemID: "a1", blockID: 0)
    let keyB = TranscriptSelectionLeafKey(itemID: "a1", blockID: 1)
    let leafA = TranscriptSelectionLeaf(
      key: keyA, role: .code(language: nil), blockIndex: 0,
      text: "hello" as NSString,
      segments: [.init(drawn: 0..<5, text: 0..<5, isAtomic: false)]
    )
    let leafB = TranscriptSelectionLeaf(
      key: keyB, role: .code(language: nil), blockIndex: 1,
      text: "world" as NSString,
      segments: [.init(drawn: 0..<5, text: 0..<5, isAtomic: false)]
    )
    selection.setDocument(TranscriptSelectionDocument(leaves: [leafA, leafB]))

    let bandA = UIScrollView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
    let anchorA = TranscriptSelectionAnchorView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
    bandA.addSubview(anchorA)
    collection.addSubview(bandA)
    anchorA.update(key: keyA, layout: nil)

    let bandB = UIScrollView(frame: CGRect(x: 0, y: 30, width: 120, height: 24))
    let anchorB = TranscriptSelectionAnchorView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
    bandB.addSubview(anchorB)
    collection.addSubview(bandB)
    anchorB.update(key: keyB, layout: nil)

    // Selecting leaf A observes band A once.
    selection.select(NSRange(location: 0, length: 5))
    _ = selection.selectionRects(NSRange(location: 0, length: 5))
    _ = selection.selectionRects(NSRange(location: 0, length: 5))
    #expect(selection.observedBandCount == 1)

    // Querying a disjoint band does not observe it.
    _ = selection.selectionRects(NSRange(location: 6, length: 5))
    #expect(selection.observedBandCount == 1)

    // Moving selection to leaf B drops band A; measuring leaf B observes band B.
    selection.select(NSRange(location: 6, length: 5))
    #expect(selection.observedBandCount == 0)
    _ = selection.selectionRects(NSRange(location: 6, length: 5))
    #expect(selection.observedBandCount == 1)

    // Querying a subrange keeps other bands belonging to the active selection.
    selection.select(NSRange(location: 0, length: 11))
    _ = selection.selectionRects(NSRange(location: 0, length: 11))
    #expect(selection.observedBandCount == 2)
    _ = selection.selectionRects(NSRange(location: 0, length: 5))
    #expect(selection.observedBandCount == 2)

    // Collapsing selection to empty drops both bands, and subsequent queries observe nothing.
    selection.select(NSRange(location: 0, length: 0))
    #expect(selection.observedBandCount == 0)
    _ = selection.selectionRects(NSRange(location: 0, length: 5))
    #expect(selection.observedBandCount == 0)

    // Deallocated bands are weakly referenced and pruned.
    bandA.removeFromSuperview()
    bandB.removeFromSuperview()
    weak var weakBand: UIScrollView?
    autoreleasepool {
      let transient = UIScrollView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
      let anchor = TranscriptSelectionAnchorView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
      transient.addSubview(anchor)
      collection.addSubview(transient)
      anchor.update(key: keyA, layout: nil)
      weakBand = transient
      selection.select(NSRange(location: 0, length: 5))
      _ = selection.selectionRects(NSRange(location: 0, length: 5))
      #expect(selection.observedBandCount == 1)
      transient.removeFromSuperview()
      CATransaction.flush()
    }
    #expect(weakBand == nil)
    _ = selection.selectionRects(NSRange(location: 0, length: 5))
    #expect(selection.observedBandCount == 0)
  }

  // MARK: Composer file import

  @Test func composerFileImporterStagesRegularFilesAndRejectsSymlinksAndDirectories() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(path: "SubstratePolishImport-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let regular = tempDir.appending(path: "note.txt", directoryHint: .notDirectory)
    let payload = Data("hello world".utf8)
    try payload.write(to: regular, options: .atomic)

    let symlink = tempDir.appending(path: "link.txt", directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: regular)

    let directory = tempDir.appending(path: "folder.rtfd", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let importer = ComposerFileImporter()
    func stageOne(_ source: ComposerFileSource) async -> [ComposerStagedFile] {
      await withCheckedContinuation { continuation in
        importer.start(
          [source],
          onStaged: { continuation.resume(returning: $0) },
          onFailure: { _ in continuation.resume(returning: []) }
        )
      }
    }

    let stagedRegular = await stageOne(.url(regular))
    defer { stagedRegular.forEach { ComposerFileStaging.discard($0.url) } }
    #expect(stagedRegular.count == 1)
    #expect(stagedRegular.first?.size == Int64(payload.count))

    let stagedSymlink = await stageOne(.url(symlink))
    defer { stagedSymlink.forEach { ComposerFileStaging.discard($0.url) } }
    #expect(stagedSymlink.isEmpty)

    let stagedDirectory = await stageOne(.url(directory))
    defer { stagedDirectory.forEach { ComposerFileStaging.discard($0.url) } }
    #expect(stagedDirectory.isEmpty)

    let cancelled = await Task { @MainActor () -> ComposerStagedFile? in
      withUnsafeCurrentTask { $0?.cancel() }
      return ComposerFileImporter.stageRegularFile(regular)
    }.value
    if let cancelled { ComposerFileStaging.discard(cancelled.url) }
    #expect(cancelled == nil)
  }

  // MARK: Composer focus trace teardown

  #if DEBUG
  @Test func composerFocusTraceTearsDownOnLastDetachStopDeadViewsAndDeinit() {
    let window = makeWindow()
    let controller = UIViewController()
    controller.loadViewIfNeeded()
    window.rootViewController = controller
    window.isHidden = false
    window.layoutIfNeeded()
    let container = UIView(frame: window.bounds)
    controller.view.addSubview(container)
    let baselineSubviews = window.subviews.count
    defer {
      container.removeFromSuperview()
      window.isHidden = true
      window.rootViewController = nil
    }

    let trace = ComposerFocusTrace(isEnabled: true)
    defer { trace.stop() }
    let first = UIView()
    let second = UIView()
    container.addSubview(first)
    container.addSubview(second)

    trace.attach(first, role: .capsule)
    trace.attach(second, role: .plus)
    #expect(trace.isRunning)
    #expect(window.subviews.count == baselineSubviews + 1)

    trace.detach(first, role: .capsule)
    #expect(trace.isRunning)
    trace.detach(second, role: .plus)
    #expect(!trace.isRunning)
    #expect(window.subviews.count == baselineSubviews)

    // Re-attach with a view that gets released without calling detach.
    trace.attach(first, role: .capsule)
    autoreleasepool {
      let transient = UIView()
      container.addSubview(transient)
      trace.attach(transient, role: .mic)
      transient.removeFromSuperview()
      CATransaction.flush()
    }
    trace.detach(first, role: .capsule)
    #expect(!trace.isRunning)
    #expect(window.subviews.count == baselineSubviews)

    // Explicit stop tears down cleanly.
    trace.attach(first, role: .capsule)
    #expect(trace.isRunning)
    trace.stop()
    #expect(!trace.isRunning)
    #expect(window.subviews.count == baselineSubviews)

    // Deinit tears down cleanly.
    do {
      let scoped = ComposerFocusTrace(isEnabled: true)
      scoped.attach(first, role: .capsule)
      #expect(scoped.isRunning)
      #expect(window.subviews.count == baselineSubviews + 1)
    }
    #expect(window.subviews.count == baselineSubviews)
  }
  #endif

  // MARK: What’s New vocabulary

  @Test func breathPingCallSoundsUsesSessionVocabulary() {
    let entry = WhatsNewShipped.breathPingCallSounds
    #expect(entry.summary.contains("session"))
    #expect(!entry.summary.localizedCaseInsensitiveContains("conversation"))
  }
}
