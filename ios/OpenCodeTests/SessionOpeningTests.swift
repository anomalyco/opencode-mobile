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

  @Test func aSecondTapOpensOnlyItsSession() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    let bridge = SessionScrollEdgeBridge()
    let opening = SessionOpening()
    opening.view = window.rootViewController?.view
    opening.transcript = bridge
    var opened: [String] = []
    func arrival(_ id: String) -> SessionOpening.Arrival { .init(identity: .init(serverID: "s", visit: 0, sessionID: id), title: id) }
    opening.answer(arrival("a")) { nil } then: { opened.append("a") }
    #expect(opening.arriving?.title == "a" && bridge.holdsRows && opened.isEmpty)
    opening.answer(arrival("b")) { nil } then: { opened.append("b") }
    #expect(opening.arriving?.title == "b")
    for _ in 0..<100 where opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(opened == ["b"])
    #expect(opening.arriving == nil && !bridge.holdsRows && !opening.isAnswering)
    opening.finish()
    #expect(opened == ["b"])
  }

  @Test func withoutAScreenItOpensAtOnce() {
    let opening = SessionOpening()
    var opened = false
    opening.answer(nil) { nil } then: { opened = true }
    #expect(opened)
  }
}
