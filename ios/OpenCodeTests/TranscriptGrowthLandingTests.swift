import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct TranscriptGrowthLandingTests {
  /// A reply that arrives faster than its row grows never stays screens behind it.
  @Test func aReplyFurtherAheadThanAScreenLands() async throws {
    let clock = TestMotionClock()
    let (controller, configuration, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "far-behind", count: 20, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let frames = MotionFrameSampler(controller, list, clock: clock)
    _ = frames.waitUntilSettledOnBottom()
    clock.now += 1
    let base = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var next = configuration
    next.isRunning = true
    func show(_ paragraphs: Int) {
      let text = (0..<paragraphs).map { "Paragraph \($0) of a reply that is written fast." }.joined(separator: "\n\n")
      next.entries = TranscriptEntry.build(from: base + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))])
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
    }
    show(4)
    for _ in 0..<3 { frames.stepFrame() }
    #expect(!controller.visit.growths.isEmpty, "Less than a screen behind, it grows")
    show(80)
    for _ in 0..<3 { frames.stepFrame() }
    #expect(controller.visit.growths.isEmpty)
    #expect(abs(list.contentOffset.y - listBottom(list)) <= 1)
  }
}