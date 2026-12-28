import ComposableArchitecture
import SwiftUI
import Testing
import UIKit

@testable import OpenCode

/// A session tapped in the drawer with Quick Session Opening (`SessionOpening`, `TranscriptListViewController+Opening`).
@MainActor
struct SessionOpeningTests {
  private static let paragraph = (1...6).map { "Line \($0): a reply that wraps over several lines, much taller than its estimate." }.joined(separator: "\n")

  private func items(_ prefix: String, _ count: Int) -> [OpenCodeTranscriptItem] {
    (0..<count).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "\(prefix)\(index)", text: "Question \(index)")
        : .assistantMarkdown(id: "\(prefix)\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer \(index)\n\(Self.paragraph)"))
    }
  }

  private func opened(count: Int = 30, new: Int? = nil) throws -> (TranscriptListViewController, TranscriptListViewController.Configuration, UICollectionView, UIWindow) {
    let clock = TestMotionClock()
    clock.schedulesDisplayLink = true
    let (controller, configuration, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "old", count: 12)
    }
    var next = configuration
    next.sessionID = "new"
    next.opensInSteps = true
    let items = items("n", count)
    next.entries = TranscriptEntry.build(from: items)
    if let new {
      let mark = NewMessagesMark(itemID: items[new].id, lastItemID: items.last?.id, generation: 1)
      next.newMessages = NewMessagesPlacement.resolve(mark, items: items, entries: next.entries)
    }
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()
    return (controller, next, list, window)
  }

  private func screenTops(_ controller: TranscriptListViewController, _ list: UICollectionView) -> [String: CGFloat] {
    list.visibleCells.reduce(into: [:]) { tops, cell in
      guard let path = list.indexPath(for: cell), let item = controller.dataSource.itemIdentifier(for: path) else { return }
      tops["\(item)"] = cell.frame.minY - list.contentOffset.y
    }
  }

  @Test func theRowsThatFillTheScreenComeFirstAndTheRestMovesNoText() throws {
    let (controller, next, list, window) = try opened()
    defer { window.isHidden = true }
    #expect(controller.heldConfiguration?.entries.count == next.entries.count)
    #expect(controller.configuration.entries.count < next.entries.count)
    #expect(abs(list.contentOffset.y - listBottom(list)) <= 1)
    let before = screenTops(controller, list)
    #expect(before.values.contains { $0 <= 0 }, "The first frame has text up to its top edge")
    controller.finishOpening()
    list.layoutIfNeeded()
    #expect(controller.heldConfiguration == nil)
    #expect(controller.configuration.entries == next.entries)
    let after = screenTops(controller, list)
    for (item, top) in before { #expect(abs((after[item] ?? .infinity) - top) <= 1, "\(item) moved") }
  }

  @Test func theRestFollowsByItself() async throws {
    let (controller, next, _, window) = try opened()
    defer { window.isHidden = true }
    for _ in 0..<100 where controller.heldConfiguration != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(controller.configuration.entries.count == next.entries.count)
  }

  @Test func whatArrivesBetweenTheStepsIsNotLost() throws {
    let (controller, next, _, window) = try opened()
    defer { window.isHidden = true }
    var later = next
    later.entries = TranscriptEntry.build(from: items("n", 31))
    controller.update(configuration: later, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(controller.configuration.entries.count < next.entries.count)
    controller.finishOpening()
    #expect(controller.configuration.entries == later.entries)
  }

  @Test func anotherSessionDropsTheRestOfTheLast() throws {
    let (controller, next, _, window) = try opened()
    defer { window.isHidden = true }
    var other = next
    other.sessionID = "other"
    other.entries = TranscriptEntry.build(from: items("o", 2))
    controller.update(configuration: other, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(controller.heldConfiguration == nil)
    controller.finishOpening()
    #expect(controller.configuration.entries == other.entries)
  }

  @Test func theFirstRowsReachUpToWhatIsNew() throws {
    let (controller, next, _, window) = try opened(new: 9)
    defer { window.isHidden = true }
    let mark = try #require(next.newMessages)
    #expect(controller.configuration.entries.contains { $0.id == mark.entryID })
    #expect(controller.configuration.entries.count < next.entries.count)
  }

  @Test func fewRowsComeAtOnce() throws {
    let (controller, next, _, window) = try opened(count: 3)
    defer { window.isHidden = true }
    #expect(controller.heldConfiguration == nil)
    #expect(controller.configuration.entries.count == next.entries.count)
  }

  @Test func theSameSessionTappedAgainIsAlreadyOnItsWay() async throws {
    let (opening, bridge, window) = try answering()
    defer { window.isHidden = true }
    var hidden: [Bool] = [], opened = 0
    bridge.onHideRows = { hidden.append($0) }
    for _ in 0..<2 { opening.answer("a", as: arrival("a")) { nil } current: { nil } then: { opened += 1 } }
    #expect(hidden == [true])
    for _ in 0..<100 where opening.isAnswering { try await Task.sleep(for: .milliseconds(20)) }
    #expect(opened == 1 && opening.sessionID == nil)
  }

  @Test func somethingElseOpeningPutsTheScreenBack() async throws {
    let (opening, bridge, window) = try answering()
    defer { window.isHidden = true }
    var hidden: [Bool] = [], opened = false
    bridge.onHideRows = { hidden.append($0) }
    opening.answer("a", as: arrival("a")) { nil } current: { nil } then: { opened = true }
    opening.cancel()
    #expect(hidden == [true, false])
    #expect(opening.arriving == nil && !bridge.holdsRows && !opening.isAnswering)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!opened)
    // A tap that only the drawer answers clears the last one's name.
    opening.answer("a", as: arrival("a")) { nil } current: { nil } then: {}
    opening.answer("b", as: nil) { nil } current: { nil } then: { opened = true }
    #expect(opening.arriving == nil && !bridge.holdsRows && hidden == [true, false, true, false])
    opening.finish()
    #expect(opened)
  }

  /// Its last frame never comes once the screen is out of its window.
  @Test func aScreenLeavingItsWindowStillOpensIt() async throws {
    let (opening, bridge, window) = try answering()
    defer { window.isHidden = true }
    var opened = false
    let session = OpenCodeSession(id: "a", title: "a", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let detail = SessionFeature.State(server: .init(url: "http://localhost:4096", username: "", password: ""), session: session, cachedItems: [])
    let rows = SessionTranscriptView(
      store: Store(initialState: detail) { EmptyReducer() }, scrollEdgeBridge: bridge, dismissKeyboard: {}, onPreviewImage: { _ in },
      onOpenFile: { _ in }, top: .init(), holdsWorking: false
    )
    opening.answer("a", as: arrival("a")) {
      window.rootViewController = nil
      return rows
    } current: { nil } then: { opened = true }
    for _ in 0..<100 where !opened { try await Task.sleep(for: .milliseconds(20)) }
    #expect(opened)
  }
  /// The store has the old session until the new one opens: what the new rows report meanwhile waits for it.
  @Test(arguments: [true, false]) func whatRowsReportAheadGoesToTheirSession(opens: Bool) async throws {
    let clock = TestMotionClock()
    clock.schedulesDisplayLink = true
    let (controller, configuration, _, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "old", count: 12)
    }
    defer { window.isHidden = true }
    try await Task.sleep(for: .milliseconds(200))
    var old: [SessionFeature.Action] = [], new: [SessionFeature.Action] = []
    controller.send = { old.append($0) }
    let bridge = controller.scrollEdgeBridge
    func rows(_ id: String) -> TranscriptListViewController.Configuration {
      var next = configuration
      next.sessionID = id
      next.transcriptIdentity = .init(serverID: "s", visit: 1, sessionID: id)
      next.entries = TranscriptEntry.build(from: items(id, 30))
      return next
    }
    bridge.holdsRows = true
    bridge.onHideRows?(true)
    bridge.onShowRows?(rows("new"), nil)
    #expect(controller.view.alpha == 1)
    for _ in 0..<100 where controller.heldActions?.actions.isEmpty != false { try await Task.sleep(for: .milliseconds(20)) }
    #expect(controller.heldActions?.actions.contains { $0.is(\.firstContentFrameRendered) } == true)
    bridge.holdsRows = false
    controller.send = { new.append($0) }
    controller.update(configuration: rows(opens ? "new" : "other"), composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    if !opens { controller.firstContentFrameLink?.invalidate() }
    controller.releaseHeldActions()
    #expect(controller.heldActions == nil)
    try await Task.sleep(for: .milliseconds(100))
    #expect(old.isEmpty)
    #expect(new.contains { $0.is(\.firstContentFrameRendered) } == opens)
  }

  /// Hidden once more for rows that are already there, they show again.
  @Test func hiddenRowsAlwaysComeBack() throws {
    let (controller, next, _, window) = try opened()
    defer { window.isHidden = true }
    let bridge = controller.scrollEdgeBridge
    bridge.onHideRows?(true)
    bridge.onShowRows?(next, nil)
    #expect(controller.view.alpha == 1)
    bridge.onHideRows?(true)
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(controller.view.alpha == 1)
  }

  @Test func leavingTheScreenPutsTheRestInPlace() throws {
    let (controller, next, _, window) = try opened()
    defer { window.isHidden = true }
    var tuned = TranscriptLayoutTuning()
    tuned.h1Size += 4
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, layoutTuning: tuned, jumpRequest: 0)
    #expect(controller.heldConfiguration != nil)
    #expect(controller.layoutTuning == tuned && !controller.reduceMotion)
    controller.landOffscreenMotion()
    #expect(controller.heldConfiguration == nil && !controller.visit.pendingRowRedraw)
    #expect(controller.configuration.entries == next.entries)
  }

  private func arrival(_ id: String) -> SessionOpening.Arrival {
    .init(identity: .init(serverID: "s", visit: 0, sessionID: id), title: id)
  }

  private func answering() throws -> (SessionOpening, SessionScrollEdgeBridge, UIWindow) {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.makeKeyAndVisible()
    let bridge = SessionScrollEdgeBridge()
    let opening = SessionOpening()
    opening.view = window.rootViewController?.view
    opening.transcript = bridge
    return (opening, bridge, window)
  }

  @Test func aSecondTapOpensOnlyItsSession() async throws {
    let (opening, bridge, window) = try answering()
    defer { window.isHidden = true }
    var opened: [String] = []
    opening.answer("a", as: arrival("a")) { nil } current: { nil } then: { opened.append("a") }
    #expect(opening.arriving?.title == "a" && bridge.holdsRows && opened.isEmpty)
    opening.answer("b", as: arrival("b")) { nil } current: { nil } then: { opened.append("b") }
    #expect(opening.arriving?.title == "b")
    for _ in 0..<100 where opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(opened == ["b"])
    #expect(opening.arriving == nil && !bridge.holdsRows && !opening.isAnswering)
    opening.finish()
    #expect(opened == ["b"])
  }

  @Test func rowsWithoutIdentityStillDoNotReportToTheOldSession() async throws {
    let (controller, configuration, _, window) = try makeTranscriptListHarness(id: "old", count: 4)
    defer { window.isHidden = true }
    var old: [SessionFeature.Action] = [], new: [SessionFeature.Action] = []
    controller.send = { old.append($0) }
    let bridge = controller.scrollEdgeBridge
    var next = configuration
    next.sessionID = "new"
    next.transcriptIdentity = nil
    next.entries = TranscriptEntry.build(from: items("n", 2))
    bridge.holdsRows = true
    bridge.onShowRows?(next, nil)
    controller.send(.showEarlierTapped)
    try await Task.sleep(for: .milliseconds(50))
    #expect(old.isEmpty)
    #expect(controller.heldActions != nil)
    bridge.holdsRows = false
    controller.send = { new.append($0) }
    controller.releaseHeldActions()
    try await Task.sleep(for: .milliseconds(50))
    #expect(controller.heldActions == nil)
    #expect(old.isEmpty)
    #expect(!new.contains { $0.is(\.showEarlierTapped) })
  }

  @Test func puttingBackUsesCurrentSendAndReleasesMatchingActions() async throws {
    let (controller, configuration, _, window) = try makeTranscriptListHarness(id: "old", count: 4)
    defer { window.isHidden = true }
    var old: [SessionFeature.Action] = [], current: [SessionFeature.Action] = []
    controller.send = { old.append($0) }
    let bridge = controller.scrollEdgeBridge
    var next = configuration
    next.sessionID = "new"
    next.transcriptIdentity = .init(serverID: "s", visit: 0, sessionID: "new")
    next.entries = TranscriptEntry.build(from: items("n", 2))
    bridge.holdsRows = true
    bridge.onShowRows?(next, nil)
    controller.send(.showEarlierTapped)
    try await Task.sleep(for: .milliseconds(50))
    #expect(old.isEmpty)
    // Restoring the same session (e.g. opened externally while rows were held)
    // routes its buffered actions to the current store, not the old one.
    bridge.holdsRows = false
    bridge.onShowRows?(next, { current.append($0) })
    #expect(controller.heldActions == nil)
    try await Task.sleep(for: .milliseconds(50))
    #expect(old.isEmpty)
    #expect(current.contains { $0.is(\.showEarlierTapped) })
  }

  @Test func puttingBackADifferentSessionDropsHeldActionsAndSwitchesSend() async throws {
    let (controller, configuration, _, window) = try makeTranscriptListHarness(id: "old", count: 4)
    defer { window.isHidden = true }
    var old: [SessionFeature.Action] = [], other: [SessionFeature.Action] = []
    controller.send = { old.append($0) }
    let bridge = controller.scrollEdgeBridge
    var ahead = configuration
    ahead.sessionID = "new"
    ahead.transcriptIdentity = .init(serverID: "s", visit: 0, sessionID: "new")
    ahead.entries = TranscriptEntry.build(from: items("n", 2))
    bridge.holdsRows = true
    bridge.onShowRows?(ahead, nil)
    controller.send(.showEarlierTapped)
    var restored = configuration
    restored.sessionID = "other"
    restored.transcriptIdentity = .init(serverID: "s", visit: 0, sessionID: "other")
    restored.entries = TranscriptEntry.build(from: items("o", 2))
    bridge.holdsRows = false
    bridge.onShowRows?(restored, { other.append($0) })
    #expect(controller.heldActions == nil)
    controller.send(.transcriptBrowsingChanged(true))
    try await Task.sleep(for: .milliseconds(50))
    #expect(old.isEmpty)
    #expect(!other.contains { $0.is(\.showEarlierTapped) })
    #expect(other.contains { $0.is(\.transcriptBrowsingChanged) })
  }

  @Test func puttingBackWithoutCurrentRowsRestoresSend() throws {
    let (controller, configuration, _, window) = try makeTranscriptListHarness(id: "old", count: 4)
    defer { window.isHidden = true }
    var old: [SessionFeature.Action] = []
    controller.send = { old.append($0) }
    let bridge = controller.scrollEdgeBridge
    var ahead = configuration
    ahead.sessionID = "new"
    ahead.transcriptIdentity = .init(serverID: "s", visit: 0, sessionID: "new")
    ahead.entries = TranscriptEntry.build(from: items("n", 2))
    let opening = SessionOpening()
    opening.transcript = bridge
    bridge.holdsRows = true
    bridge.onHideRows?(true)
    bridge.onShowRows?(ahead, nil)
    #expect(controller.heldActions != nil)
    opening.putBack()
    #expect(controller.heldActions == nil && controller.view.alpha == 1 && !bridge.holdsRows)
    controller.send(.showEarlierTapped)
    #expect(old.contains { $0.is(\.showEarlierTapped) })
  }

  @Test func withoutAScreenItOpensAtOnce() {
    let opening = SessionOpening()
    var opened = false
    opening.answer("a", as: nil) { nil } current: { nil } then: { opened = true }
    #expect(opened)
  }
}
