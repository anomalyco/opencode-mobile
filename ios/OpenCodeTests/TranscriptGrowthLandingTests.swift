import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct TranscriptGrowthLandingTests {
  /// A long transcript with a reply growing at its end, `below` it any rows.
  @MainActor
  private final class Harness {
    let controller: TranscriptListViewController
    let list: UICollectionView
    let window: UIWindow
    let frames: MotionFrameSampler
    private var configuration: TranscriptListViewController.Configuration

    init(id: String) throws {
      let clock = TestMotionClock()
      (controller, configuration, list, window) = try withDependencies {
        $0.transcriptMotionClock = clock.client
      } operation: {
        try makeTranscriptListHarness(id: id, count: 20, reduceMotion: false)
      }
      frames = MotionFrameSampler(controller, list, clock: clock)
      _ = frames.waitUntilSettledOnBottom()
      clock.now += 1
      configuration.isRunning = true
    }

    func show(_ paragraphs: Int, below: [String] = []) {
      let base = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
      let text = (0..<paragraphs).map { "Paragraph \($0) of a reply that is written fast." }.joined(separator: "\n\n")
      let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))
      configuration.entries = TranscriptEntry.build(from: base + [reply] + below.map { .userText(id: $0, text: $0) })
      controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
    }

    func step() {
      for _ in 0..<3 { frames.stepFrame() }
    }

    var replyCell: TranscriptHostingCell? {
      controller.visit.growths.keys.first.flatMap { controller.visibleCell(for: $0) as? TranscriptHostingCell }
    }

    var isPinnedAtRest: Bool {
      controller.visit.growths.isEmpty && controller.visit.bottomSpring == nil && controller.visit.ride.deficit == 0
        && abs(list.contentOffset.y - listBottom(list)) <= 1
    }
  }

  /// A reply that arrives faster than its row grows never stays screens behind it.
  @Test func aReplyFurtherAheadThanAScreenLands() throws {
    let harness = try Harness(id: "far-behind")
    defer { harness.window.isHidden = true }
    harness.show(4)
    harness.step()
    #expect(!harness.controller.visit.growths.isEmpty, "Less than a screen behind, it grows")
    harness.show(80)
    harness.step()
    #expect(harness.isPinnedAtRest)
  }

  /// Text adding up to more than a screen, no update of it that tall: it lands
  /// with the view on the end, not gliding to it, wherever the row is.
  @Test(arguments: [[], ["below"]]) func aReplyThatFallsBehindBitByBitLands(below: [String]) throws {
    let harness = try Harness(id: "bit-by-bit-\(below.count)")
    defer { harness.window.isHidden = true }
    harness.show(2, below: below)
    harness.step()
    let screen = harness.list.bounds.height
    var paragraphs = 2
    while !harness.controller.visit.growths.isEmpty, paragraphs < 200 {
      let growth = try #require(harness.controller.visit.growths.values.first)
      let behind = growth.target - growth.height
      #expect(behind <= screen)
      paragraphs += 6
      harness.show(paragraphs, below: below)
    }
    #expect(paragraphs > 14, "It took more than one update")
    #expect(harness.isPinnedAtRest)
    harness.step()
    #expect(harness.isPinnedAtRest)
  }

  /// The row below leaving in the same update doesn't keep the reply growing.
  @Test func aReplyClosingARemovedRowLandsToo() throws {
    let harness = try Harness(id: "closing")
    defer { harness.window.isHidden = true }
    harness.show(4, below: ["below"])
    harness.step()
    #expect(!harness.controller.visit.growths.isEmpty)
    harness.show(80)
    #expect(harness.isPinnedAtRest)
  }

  /// Content that turns out screens taller in a growth's own frame.
  @Test func aRowScreensTallerMidFrameLands() throws {
    let harness = try Harness(id: "mid-frame")
    defer { harness.window.isHidden = true }
    harness.show(4)
    harness.step()
    let cell = try #require(harness.replyCell)
    cell.invalidateMeasurement()
    cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: harness.list.bounds.height * 4) }.margins(.all, 0)
    harness.frames.stepFrame()
    #expect(harness.isPinnedAtRest)
  }
}
