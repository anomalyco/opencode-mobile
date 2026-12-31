import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct TranscriptTextRevealTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }

  @Test func onlyTextThatArrivesAfterTheFirstRenderFades() {
    let reveal = TranscriptTextReveal()
    // History, or a reply's first frame: nothing fades.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0).isEmpty)
    // The same render again records nothing.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0.01).isEmpty)
    // Growth fades from where the block ended.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
      == [0: [.init(offset: 5, time: 0.05)]])
    // Two chunks within the fade keep their own times; earlier text never fades again.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.1)
      == [0: [.init(offset: 5, time: 0.05), .init(offset: 11, time: 0.1)]])
    // A new block in a reply on screen arrives whole.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend\n\nNext"), now: 0.2)
      == [0: [.init(offset: 5, time: 0.05), .init(offset: 11, time: 0.1)], 1: [.init(offset: 0, time: 0.2)]])
    // Once the fade has run, a reload or reused cell draws it plainly.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend\n\nNext"), now: 1).isEmpty)
  }

  @Test func aBlockChangingKindReplacesItselfWithoutFading() {
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: blocks("Intro"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Intro\n\n| a | b |"), now: 0.5)
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Intro\n\n| a | b |\n| --- | --- |\n| 1 | 2 |"), now: 1.0).isEmpty)
  }

  @Test func aBlockMergedAwayAndStreamedInAgainFades() {
    func paragraph(_ id: Int, _ text: String) -> OpenCodeMarkdownBlock {
      OpenCodeMarkdownBlock(id: id, kind: .paragraph(AttributedString(text)))
    }
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello"), paragraph(1, "World")], now: 0)
    // The second block merges into the first…
    _ = reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello World")], now: 1)
    // …and a new one streams in at its index: it arrives whole.
    #expect(reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello World"), paragraph(1, "Next")], now: 2)
      == [1: [.init(offset: 0, time: 2)]])
  }

  @Test func shrinkingTextDropsArrivalsPastItsEnd() {
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: blocks("Some **bo"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Some **bold"), now: 0.05)
    // `**bold**` closes: two characters fewer are shown.
    let arrivals = reveal.arrivals(item: "reply", blocks: blocks("Some **bold**"), now: 0.06)
    #expect((arrivals[0] ?? []).allSatisfy { $0.offset < 9 })
  }

  @Test func singleOverlaySplitMatchesLegacyBoundaryAcrossShortAndLongBlocks() {
    let sample = AttributedString((0..<40).map { "Chunk \($0) with some words. " }.joined())
    let count = sample.characters.count
    for offset in [0, 5, count / 4, count / 2, count - 12, count] {
      let active = [TranscriptTextReveal.Arrival(offset: offset, time: 0.05)]
      let split = ArrivingText<Text>.split(sample, at: offset, knownLength: count)
      let legacyBase = ArrivingText<Text>.legacyShowing(sample, arrival: nil, of: active)
      let legacyOverlay = ArrivingText<Text>.legacyShowing(sample, arrival: active[0], of: active)
      #expect(split.count == count)
      #expect(split.base == legacyBase)
      #expect(split.overlay == legacyOverlay)
    }
    let multiActive = [
      TranscriptTextReveal.Arrival(offset: count - 30, time: 0.02),
      TranscriptTextReveal.Arrival(offset: count - 18, time: 0.08),
      TranscriptTextReveal.Arrival(offset: count - 6, time: 0.14),
    ]
    let multi = ArrivingText<Text>.splitChunks(sample, active: multiActive, knownLength: count)
    #expect(multi.base == ArrivingText<Text>.legacyShowing(sample, arrival: nil, of: multiActive))
    #expect(multi.overlays.count == 3)
    for (idx, arrival) in multiActive.enumerated() {
      #expect(multi.overlays[idx].text == ArrivingText<Text>.legacyShowing(sample, arrival: arrival, of: multiActive))
    }
    let step1Text = AttributedString("Each arriving chunk fades in over ")
    let step1Active = [
      TranscriptTextReveal.Arrival(offset: 0, time: 0.02),
      TranscriptTextReveal.Arrival(offset: 20, time: 0.08),
    ]
    let step1 = ArrivingText<Text>.splitChunks(step1Text, active: step1Active)
    let step2Text = AttributedString("Each arriving chunk fades in over **200 ms** while ")
    let step2Active = step1Active + [TranscriptTextReveal.Arrival(offset: 34, time: 0.14)]
    let step2 = ArrivingText<Text>.splitChunks(step2Text, active: step2Active)
    #expect(step1.overlays[0].key(holding: true) == step2.overlays[0].key(holding: true))
    #expect(step1.overlays[1].key(holding: true) == step2.overlays[1].key(holding: true))
    #expect(step1.overlays[0].heldText(holding: false) == step2.overlays[0].heldText(holding: false))
    #expect(step1.overlays[1].heldText(holding: false) == step2.overlays[1].heldText(holding: false))
  }

  @Test func twentyKilobyteStreamedReplyInTwoHundredChunksStaysWithinPerFlushBudget() {
    let chunkString = String(repeating: "token_stream_word ", count: 5) + "end_chunk " // 100 bytes
    #expect(chunkString.utf8.count == 100)
    let reveal = TranscriptTextReveal()
    reveal.chunkDuration = { 0.20 }
    reveal.chunkStagger = { 0 }

    var accumulated = ""
    accumulated.reserveCapacity(20_000)
    var attributed = AttributedString()
    let chunkAttributed = AttributedString(chunkString)

    var prevKeys: [Int: ArrivingText<Text>.ChunkKey] = [:]
    var flushMicros: [Double] = []
    flushMicros.reserveCapacity(200)

    for step in 0..<200 {
      accumulated += chunkString
      attributed += chunkAttributed
      let now = Double(step) * 0.05 // 4 active chunks in flight per flush
      let block = OpenCodeMarkdownBlock(id: 0, kind: .paragraph(attributed))
      let t0 = CACurrentMediaTime()
      let arrivalsByBlock = reveal.arrivals(item: "stream-20kb", blocks: [block], now: now)
      let active = (arrivalsByBlock[0] ?? []).filter { now - $0.time < $0.duration }
      let knownLength = reveal.length(item: "stream-20kb", blockID: 0)
      let chunks = ArrivingText<Text>.splitChunks(attributed, active: active, knownLength: knownLength)
      var nextKeys: [Int: ArrivingText<Text>.ChunkKey] = [:]
      for slice in chunks.overlays {
        let key = slice.key(holding: true)
        nextKeys[slice.offset] = key
        if let prev = prevKeys[slice.offset] {
          #expect(prev == key, "Existing active chunk key must stay O(1)-equal across flushes")
        } else {
          // Only a newly mounted ArrivalFade evaluates its lazy held slice.
          _ = slice.heldText(holding: true)
        }
      }
      prevKeys = nextKeys
      let elapsedUs = (CACurrentMediaTime() - t0) * 1_000_000
      flushMicros.append(elapsedUs)
    }

    let sorted = flushMicros.sorted()
    let medianUs = sorted[sorted.count / 2]
    let p95Us = sorted[Int(Double(sorted.count - 1) * 0.95)]
    // Compare early flushes (chunks 10..<30) vs late flushes (chunks 180..<200)
    // to verify splitChunks + key comparison does not degrade as O(n^2).
    let lateMedianUs = Array(flushMicros[180..<200]).sorted()[10]
    #expect(medianUs < 2_000, "Median per-flush work exceeded 2 ms: \(medianUs) us")
    #expect(p95Us < 5_000, "p95 per-flush work exceeded 5 ms: \(p95Us) us")
    #expect(lateMedianUs < 3_000, "Late-stream (20 kB) per-flush median exceeded 3 ms: \(lateMedianUs) us")
  }

  @Test func incrementalCodeMeasurementTracksASCIIUnicodeAndCRLFGrowth() {
    let reveal = TranscriptTextReveal()
    let b0 = blocks("```swift\nlet a = 1\n")
    #expect(reveal.arrivals(item: "code", blocks: b0, now: 0).isEmpty)
    #expect(reveal.length(item: "code", blockID: 0) == 9)

    let b1 = blocks("```swift\nlet a = 1\nlet b = \"café ☕️\"\n")
    let a1 = reveal.arrivals(item: "code", blocks: b1, now: 0.05)
    #expect(a1 == [0: [.init(offset: 9, time: 0.05)]])
    #expect(reveal.length(item: "code", blockID: 0) == 26)

    let b2 = [OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: "let a = 1\nlet b = \"café ☕️\"\r\nlet c = 3\r\n", language: "swift")))]
    _ = reveal.arrivals(item: "code", blocks: b2, now: 0.10)
    #expect(reveal.length(item: "code", blockID: 0) == "let a = 1\nlet b = \"café ☕️\"\r\nlet c = 3\r\n".count)
  }
}

struct TranscriptTextRevealWaitTests {
  /// Wall-clock time that advances only as far as each sleep reaches.
  private final class Clock: @unchecked Sendable {
    var now: TimeInterval = 0
    var sleeps = 0
  }

  @Test func anEarlyWakeKeepsWaitingUntilTheFadeEnds() async {
    let clock = Clock()
    let settled = await TranscriptTextReveal.wait(until: 0.2, now: { clock.now }) { duration in
      clock.sleeps += 1
      let asked = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
      // The first sleep wakes with half its time still to go.
      clock.now += clock.sleeps == 1 ? asked / 2 : asked
    }
    #expect(settled)
    #expect(clock.sleeps == 2)
    #expect(clock.now >= 0.2 - 1e-9)
  }

  @Test func cancellationDoesNotSettle() async {
    let settled = await TranscriptTextReveal.wait(until: 1, now: { 0 }) { _ in throw CancellationError() }
    #expect(!settled)
  }
}

/// D-53 / D-54 live tuning: presets and knobs that apply to the next chunk.
/// The line hold (`ArrivingText.lineHold`) keeps a streaming paragraph's
/// lines, but selection, Copy and VoiceOver read only the text, and a reply
/// that stops growing lets go of it and renders as settled text always has.
@MainActor
struct LineHoldTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }
  private static let hold: Set<Unicode.Scalar> = ["\u{200B}", "\u{2060}"]
  private func holds(_ text: AttributedString) -> Bool { String(text.characters).unicodeScalars.contains { Self.hold.contains($0) } }

  @Test func whatIsSelectedCopiedAndReadNeverHoldsTheRun() {
    let text = AttributedString("Both release checks passed, and the build is signed.")
    #expect(holds(text + ArrivingText<Text>.lineHold), "The drawn copy keeps its lines")
    for holding in [true, false] {
      let selectable = ArrivingText<Text>.selectableText(text, holding: holding)
      #expect(!holds(selectable))
      #expect(String(selectable.characters) == String(text.characters))
    }
    // Not holding, the selectable text is the text itself: main's plain path.
    #expect(ArrivingText<Text>.selectableText(text, holding: false) == text)
  }

  @Test func onlyTheGrowingTailHoldsAndSettlingLetsGo() {
    let reveal = TranscriptTextReveal()
    reveal.chunkDuration = { 0.2 }
    reveal.chunkStagger = { 0 }
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0)
    #expect(!reveal.streamed(item: "reply", blockID: 0), "History doesn't hold")
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
    #expect(reveal.streamed(item: "reply", blockID: 0))
    // A second paragraph starts: the first is no longer the tail.
    let two = blocks("Hello there\n\nA second")
    _ = reveal.arrivals(item: "reply", blocks: two, now: 0.1)
    #expect(!reveal.streamed(item: "reply", blockID: two[0].id))
    #expect(reveal.streamed(item: "reply", blockID: two[1].id))
    // Text streaming into another item leaves this one behind.
    _ = reveal.arrivals(item: "next", blocks: blocks("Then"), now: 0.2)
    _ = reveal.arrivals(item: "next", blocks: blocks("Then more"), now: 0.3)
    #expect(!reveal.streamed(item: "reply", blockID: two[1].id))
    #expect(reveal.streamed(item: "next", blockID: 0))
    // The run ends: settled, the block renders through the plain path
    // (`ArrivingText` without a hold draws `Text(text)` as main does).
    reveal.settle(item: "next")
    #expect(!reveal.streamed(item: "next", blockID: 0))
    _ = reveal.arrivals(item: "next", blocks: blocks("Then more"), now: 1)
    #expect(!reveal.streamed(item: "next", blockID: 0), "Rendering again doesn't hold again")
  }

  @Test @MainActor func streamedBlockCollapsesToPlainTextAfterFadesSettle() async throws {
    let reveal = TranscriptTextReveal()
    let start = AnimationTimeScale.shared.referenceNow()
    let sample = AttributedString("Streaming chunk that settles back to plain Text.")
    let arrival = TranscriptTextReveal.Arrival(offset: 10, time: start, duration: 0.04)
    let targetSize = CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)

    var styleCallCount = 0
    let makeView = { (holdsLines: Bool, holdsLinesWhileFading: Bool) in
      ArrivingText(
        text: sample,
        arrivals: [arrival],
        knownLength: sample.characters.count,
        holdsLines: holdsLines,
        holdsLinesWhileFading: holdsLinesWhileFading
      ) { text in
        let _ = { styleCallCount += 1 }()
        text
      }
      .environment(\.transcriptTextReveal, reveal)
    }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
    let host = UIHostingController(rootView: makeView(false, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    _ = host.sizeThatFits(in: targetSize)
    let activeProseCalls = styleCallCount
    // While the fade is active, `ArrivingText` renders the layered ZStack
    // (selectable + heldLayer + ArrivalFade + ReadsAs => multiple style calls).
    #expect(activeProseCalls >= 3, "Expected layered ZStack while fade is active, got \(activeProseCalls) style calls")

    // Let `.task(id: ends)` wait out the 40 ms fade and increment `settled`.
    try await Task.sleep(for: .milliseconds(120))
    reveal.settleAll()
    styleCallCount = 0
    host.rootView = makeView(false, false)
    _ = host.sizeThatFits(in: targetSize)
    // Once streaming ends and the fade settles (`settled >= 1`, `active.isEmpty`,
    // `!holding`), `ArrivingText` must collapse back to the plain single-Text path.
    #expect(styleCallCount == 1, "Expected plain single-Text path after fade settled, got \(styleCallCount) style calls")

    // Code blocks (`holdsLines == false`, `holdsLinesWhileFading == false`)
    // never add a second `heldLayer(chunks.base)` while streaming.
    let codeNow = AnimationTimeScale.shared.referenceNow()
    let codeArrival = TranscriptTextReveal.Arrival(offset: 10, time: codeNow, duration: 0.50)
    var codeStyleCalls = 0
    let codeHost = UIHostingController(
      rootView: ArrivingText(
        text: sample,
        arrivals: [codeArrival],
        knownLength: sample.characters.count,
        holdsLines: false,
        holdsLinesWhileFading: false
      ) { text in
        let _ = { codeStyleCalls += 1 }()
        text
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    _ = codeHost.sizeThatFits(in: targetSize)
    #expect(codeStyleCalls == activeProseCalls - 1, "Code block should omit heldLayer(chunks.base): got \(codeStyleCalls) vs \(activeProseCalls)")
  }
}

@MainActor
struct TextRevealTuningTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }

  @Test func aNewDurationAppliesToTheNextChunkOnly() {
    let reveal = TranscriptTextReveal()
    var duration = 0.2
    reveal.chunkDuration = { duration }
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
    duration = 0.5
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.1)
      == [0: [.init(offset: 5, time: 0.05, duration: 0.2), .init(offset: 11, time: 0.1, duration: 0.5)]])
    // The first chunk ends on its own clock; the second runs on.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.4)
      == [0: [.init(offset: 11, time: 0.1, duration: 0.5)]])
  }

  @Test func staggerSpacesChunkStartsAndZeroLeavesThemAlone() {
    let reveal = TranscriptTextReveal()
    var stagger = 0.0
    reveal.chunkStagger = { stagger }
    _ = reveal.arrivals(item: "reply", blocks: blocks("A"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("A b"), now: 0.01)
    stagger = 0.08
    let arrivals = reveal.arrivals(item: "reply", blocks: blocks("A b c"), now: 0.02)
    #expect(arrivals[0]?.map(\.time) == [0.01, 0.09])
  }

  @Test func revealPresetsSetStyleAndDurationAndTodayIsTheDefault() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TextRevealTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    for key in [
      "transcript.textReveal.style", "transcript.textReveal.duration", "transcript.textReveal.feather",
      "transcript.textReveal.blurRadius", "transcript.textReveal.phosphorLift", "transcript.textReveal.stagger",
    ] {
      #expect(keys.contains(key))
    }
    #expect(store.value(of: TextRevealTunables.style) == .chunk)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.2)
    store.applyPreset("transcript.textReveal", at: 2)
    #expect(store.value(of: TextRevealTunables.style) == .focus)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.24)
    store.applyPreset("transcript.textReveal", at: 1)
    #expect(store.value(of: TextRevealTunables.style) == .frontier)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.22)
    store.applyPreset("transcript.textReveal", at: 0)
    #expect(store.value(of: TextRevealTunables.style) == .chunk)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.2)
  }

  @Test func titleLoadingPresetsPickEachVariantAndDefaultsMatchToday() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TitleLoadingTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    for key in ["session.title.loadingStyle", "session.titleLoading.minOpacity", "session.titleLoading.sweepPeriod"] {
      #expect(keys.contains(key))
    }
    #expect(store.value(of: TitleLoadingTunables.style) == .breathing)
    for (index, style) in [TitleLoadingStyle.breathing, .shimmer, .phosphor, .wave].enumerated() {
      store.applyPreset("session.titleLoading", at: index)
      #expect(store.value(of: TitleLoadingTunables.style) == style)
    }
    // With tuning off (as in tests) the breath is today's: the ambient clock's 1.7 s, down to 45%.
    #expect(abs(TitleBreath.period - 1.7) < 1e-9)
    #expect(abs(TitleBreath.depth - 0.55) < 1e-9)
  }
}

/// D-53 flashing: every glyph belongs to exactly one chunk, and a sweep only ever brightens it.
struct StreamRevealNoFlashTests {
  @Test func chunksPartitionTheArrivingTextExactly() {
    let sample = AttributedString("Streaming token deltas through EventBatcher into SessionFeature, then more.")
    let count = sample.characters.count
    let active = [
      TranscriptTextReveal.Arrival(offset: 10, time: 0.0),
      TranscriptTextReveal.Arrival(offset: 23, time: 0.05),
      TranscriptTextReveal.Arrival(offset: 40, time: 0.1),
    ]
    let chunks = ArrivingText<Text>.splitChunks(sample, active: active, knownLength: count)
    #expect(chunks.overlays.map(\.offset) == [10, 23, 40])
    #expect(String(chunks.overlays[0].prefix.characters) == String(sample.characters.prefix(10)))
    let joined = chunks.overlays.map { String($0.characters.characters) }.joined()
    #expect(String(chunks.overlays[0].prefix.characters) + joined == String(sample.characters))
    #expect(String(chunks.overlays[1].characters.characters) == "through EventBatc")
    // One chunk takes the same path, with the same boundaries.
    let one = ArrivingText<Text>.splitChunks(sample, active: [active[0]], knownLength: count)
    #expect(one.overlays.count == 1)
    #expect(one.overlays[0].text == ArrivingText<Text>.legacyShowing(sample, arrival: active[0], of: [active[0]]))
  }

  @Test func aSweepNeverDimsAGlyphItAlreadyShowed() {
    for feather in [0.25, 1.0, 3.0] {
      for position in stride(from: 0.0, through: 1.0, by: 0.05) {
        var last = 0.0
        for step in 0...200 {
          let alpha = StreamSweepRenderer.alpha(progress: Double(step) / 200, position: position, feather: feather)
          #expect(alpha >= last - 1e-9)
          last = alpha
        }
        #expect(abs(last - 1) < 1e-9)
        #expect(StreamSweepRenderer.alpha(progress: 0, position: position, feather: feather) < 0.12)
      }
    }
  }

  @Test func aSweepRunsInReadingOrder() {
    for u in stride(from: 0.0, through: 1.0, by: 0.1) {
      var last = 1.0
      for position in stride(from: 0.0, through: 1.0, by: 0.05) {
        let alpha = StreamSweepRenderer.alpha(progress: u, position: position, feather: 1)
        #expect(alpha <= last + 1e-9)
        last = alpha
      }
    }
  }
}
/// Streaming text keeps its lines: with `ArrivingText.lineHold` after it, no
/// word ever moves to another line as more words arrive, and a settled
/// paragraph wraps exactly as it does without it.
@MainActor
struct StreamLineHoldTests {
  final class Box { var lines: [Int] = [] }
  struct Recorder: TextRenderer {
    let box: Box
    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
      box.lines = layout.map { line in line.reduce(0) { $0 + $1.count } }
    }
  }

  func lineLengths(_ text: AttributedString, width: CGFloat) -> [Int] {
    let box = Box()
    let view = Text(text).font(.body).lineSpacing(4).textRenderer(Recorder(box: box)).frame(width: width, alignment: .leading)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 3
    _ = renderer.uiImage
    return box.lines
  }

  static let paragraphs = [
    "The transcript and the composer used to measure the keyboard separately, so for one frame after the keyboard opened the last row sat behind the composer. Now both read the same safe-area inset, and the transcript only follows new content when the reader is already at the bottom of the list.",
    "I found the layout issue in the session view. The transcript and composer share the available height, so the keyboard is a useful stress test for every row we draw on a small phone or a large one.",
    "Streaming token deltas through the event batcher into the session feature keeps each frame cheap, and the reveal fades every arriving chunk over a fifth of a second without moving any glyph that is already on screen.",
  ]

  /// How many prefixes break a line somewhere the finished text doesn't.
  func movedLines(hold: Bool) -> (moved: Int, extraLines: Int) {
    var moved = 0, extra = 0
    let held: (AttributedString) -> AttributedString = { hold ? $0 + ArrivingText<Text>.lineHold : $0 }
    for paragraph in Self.paragraphs {
      let words = paragraph.split(separator: " ").map(String.init)
      for width: CGFloat in [300, 358, 398] {
        var ends: [Int] = []
        for l in lineLengths(held(AttributedString(paragraph)), width: width) { ends.append((ends.last ?? 0) + l) }
        for n in 1...words.count {
          let shown = AttributedString(words.prefix(n).joined(separator: " "))
          let lines = lineLengths(held(shown), width: width)
          if lines.count > lineLengths(shown, width: width).count { extra += 1 }
          var end = 0
          for i in 0..<max(0, lines.count - 1) {
            end += lines[i]
            if i < ends.count, end != ends[i] { moved += 1; break }
          }
        }
      }
    }
    return (moved, extra)
  }

  @Test func heldTextNeverMovesAWordToAnotherLine() {
    #expect(movedLines(hold: false).moved > 0, "SwiftUI pulls words down without the hold; if not, the hold may be unnecessary")
    let held = movedLines(hold: true)
    #expect(held.moved == 0)
    #expect(held.extraLines == 0)
  }

  @Test func theHoldLeavesSettledParagraphsAsTheyWere() {
    for paragraph in Self.paragraphs {
      for width: CGFloat in [300, 358, 398] {
        let plain = lineLengths(AttributedString(paragraph), width: width)
        let held = lineLengths(AttributedString(paragraph) + ArrivingText<Text>.lineHold, width: width)
        #expect(held.dropLast() == plain.dropLast())
        #expect(held.count == plain.count)
      }
    }
  }
}
