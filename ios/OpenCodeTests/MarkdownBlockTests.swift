import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct MarkdownBlockTests {
  /// Streamed word by word, a block's marker arrives before its first word.
  /// It waits for that word, so no prefix draws as a paragraph that then
  /// becomes a list item or heading: each block keeps its kind as it grows.
  @Test func streamingTextHoldsABlockMarkerUntilItsFirstWord() {
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n-") == "Done.\n\n")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("##") == "")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Steps:\n\n12.") == "Steps:\n\n")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n- The") == "Done.\n\n- The")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n---") == "Done.\n\n---")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Costs 5 -") == "Costs 5 -")

    let source = "## What changed\n\nThe transcript grows in place.\n\n- One item.\n- Two items.\n\n1. First\n2. Second\n\n> Quoted\n\nThe end."
    func kind(_ block: OpenCodeMarkdownBlock) -> String { String(String(describing: block.kind).prefix(while: { $0 != "(" })) }
    var kinds: [Int: String] = [:]
    for token in source.matches(of: /\s*\S+/).map({ $0.range.upperBound }) {
      let shown = OpenCodeMarkdownBlock.holdingPendingMarker(String(source[..<token]))
      for block in OpenCodeMarkdownBlock.blocks(from: shown, inlineCache: nil) {
        #expect(kinds[block.id, default: kind(block)] == kind(block), "block \(block.id) changed kind at \(shown.debugDescription)")
        kinds[block.id] = kind(block)
      }
    }
  }

  @Test func fenceScanPreservesTheOriginalUTF8Segments() {
    let boundaries = ["", "`", "``", "```", "````", "\r\n", "\0", "é", "e\u{301}", "\u{301}", "\u{200D}", "🧑🏽‍💻", "\u{1FEF}"]
    for prefix in boundaries {
      for middle in boundaries {
        for suffix in boundaries {
          let source = prefix + "```" + middle + "```" + suffix
          #expect(OpenCodeMarkdownBlock.codeFenceSegments(in: source).map { Data($0.utf8) }
            == source.components(separatedBy: "```").map { Data($0.utf8) })
        }
      }
    }
  }

  @Test func codeFencesRespectUnicodeGraphemeBoundaries() {
    let source = "let café = \"🧑🏽‍💻\""
    // A joiner on the last backtick makes it part of that grapheme rather
    // than a plain closing fence. Keep the existing parser's boundary rule.
    for suffix in ["\u{200D}", "\u{301}"] {
      let blocks = OpenCodeMarkdownBlock.blocks(from: "```swift\n\(source)\n```\(suffix)")
      guard case let .code(code)? = blocks.first?.kind else {
        Issue.record("Expected an open code fence")
        continue
      }
      #expect(code.source == source + "\n```" + suffix)
    }
    let blocks = OpenCodeMarkdownBlock.blocks(from: "```swift\n\(source)\n```\n\nTail e\u{301}")
    #expect(blocks.count == 2)
    guard case let .code(code) = blocks[0].kind else {
      Issue.record("Expected a code block")
      return
    }
    #expect(Array(code.source.utf8) == Array(source.utf8))
    #expect(blocks[1].markdown == "Tail e\u{301}")
  }

  @Test func inlineReuseMatchesFreshParsingAtEveryStreamingBoundary() {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    var previous: [OpenCodeMarkdownBlock] = []
    let documents = [
      "## Heading\n\n1. **First**\n   - `Sources/One.swift`\n\n> Quote *two*\n> still quoted\n\nAfter 🧑🏽‍💻 e\u{301}",
      "Before\n\n```swift\nlet value = \"hello\"\n```\n\n| File | State |\n|---|---|\n| [report](reports/one.pdf) | **Ready** |\n\nAfter",
      "[one](reports/one.pdf)\n\n[again](reports/one.pdf)\n\n[scheme](opencode-file://open?path=reports/two.pdf)\n\n![clip](clips/one.mp4)\n\n---\n\nhttps://github.com/example/project/pull/42",
      "Escaped \\*text\\*, &amp; entities, <https://example.com>, ~~removed~~ and `a\\b`.\n\n- _Unfinished",
      "- [ ] Open **task**\n- [~] Active *task*\n  - [x] Done `Sources/One.swift`\n- [X] Uppercase\n\nSame **task**",
    ]
    for document in documents {
      let characters = Array(document)
      // Rewind too: a refresh may replace the whole text, not just append.
      for length in Array(0...characters.count) + Array((0...characters.count).reversed()) {
        let text = String(characters.prefix(length))
        let fresh = OpenCodeMarkdownBlock.blocks(from: text, inlineCache: nil)
        previous = OpenCodeMarkdownBlock.blocks(from: text, inlineCache: cache, reusing: previous)
        #expect(previous == fresh)
        // HighlightedCode equality intentionally compares source/language;
        // also compare rendered attributes to catch a wrong-language reuse.
        #expect(highlightedCode(in: previous) == highlightedCode(in: fresh))
      }
    }
  }

  @Test func codeReuseTracksLanguageSourceAndReplacement() {
    let code = "const value = 'hello' // note"
    let documents = [
      "```swift\n\(code)\n```", "```typescript\n\(code)\n```", "```\n\(code)\n```",
      "```python\n# comment\n```", "```swift\n# comment\n```",
      "```swift\nlet café = 1\n```", "```swift\nlet cafe\u{301} = 1\n```",
      "```swift\nlet value = 1\n```\n\n```swift\nlet value = 1\n```",
      "```swift\nlet value = 2\n```", "No code remains",
    ]
    var previous: [OpenCodeMarkdownBlock] = []
    for document in documents {
      let fresh = OpenCodeMarkdownBlock.blocks(from: document, inlineCache: nil)
      previous = OpenCodeMarkdownBlock.blocks(from: document, reusing: previous)
      #expect(previous == fresh)
      #expect(highlightedCode(in: previous) == highlightedCode(in: fresh))
      #expect(Array(OpenCodeMarkdownBlock.markdown(from: previous).utf8)
        == Array(OpenCodeMarkdownBlock.markdown(from: fresh).utf8))
    }
  }

  private func highlightedCode(in blocks: [OpenCodeMarkdownBlock]) -> [AttributedString] {
    blocks.compactMap { if case let .code(code) = $0.kind { code.text } else { nil } }
  }

  @Test func inlineReuseDistinguishesCanonicallyEquivalentSourceBytes() {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    for source in ["café", "cafe\u{301}", "`café.swift`", "`cafe\u{301}.swift`"] {
      let cached = OpenCodeMarkdownBlock.blocks(from: source, inlineCache: cache)
      let fresh = OpenCodeMarkdownBlock.blocks(from: source, inlineCache: nil)
      #expect(cached == fresh)
      #expect(Array(OpenCodeMarkdownBlock.markdown(from: cached).utf8)
        == Array(OpenCodeMarkdownBlock.markdown(from: fresh).utf8))
    }
  }

  @Test func inlineReuseHasHardEntryAndUTF8SourceBounds() {
    let cache = OpenCodeMarkdownBlock.InlineCache(maximumEntries: 3, maximumSourceBytes: 64)
    for index in 0..<30 {
      let source = "**\(index)** 🧑🏽‍💻"
      #expect(OpenCodeMarkdownBlock.blocks(from: source, inlineCache: cache)
        == OpenCodeMarkdownBlock.blocks(from: source, inlineCache: nil))
      #expect(cache.entryCount <= 3)
      #expect(cache.retainedSourceBytes <= 64)
    }
    let count = cache.entryCount
    let bytes = cache.retainedSourceBytes
    let oversized = String(repeating: "😀", count: 100)
    #expect(OpenCodeMarkdownBlock.blocks(from: oversized, inlineCache: cache)
      == OpenCodeMarkdownBlock.blocks(from: oversized, inlineCache: nil))
    #expect(cache.entryCount == count)
    #expect(cache.retainedSourceBytes == bytes)
    // Evicted entries still parse normally when used again.
    #expect(OpenCodeMarkdownBlock.blocks(from: "**0** 🧑🏽‍💻", inlineCache: cache)
      == OpenCodeMarkdownBlock.blocks(from: "**0** 🧑🏽‍💻", inlineCache: nil))
    let disabled = OpenCodeMarkdownBlock.InlineCache(maximumEntries: 0)
    _ = OpenCodeMarkdownBlock.blocks(from: "No storage", inlineCache: disabled)
    #expect(disabled.entryCount == 0)
    #expect(disabled.retainedSourceBytes == 0)
  }

  @Test func concurrentInlineCacheMissesKeepResultsAndAccountingConsistent() async {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    let texts = (0..<8).map { "Value **\($0)** [file](files/\($0).pdf)" }
    let expected = texts.map { OpenCodeMarkdownBlock.blocks(from: $0, inlineCache: nil) }
    let matches = await withTaskGroup(of: Bool.self) { group in
      for index in 0..<64 {
        group.addTask {
          OpenCodeMarkdownBlock.blocks(from: texts[index % 8], inlineCache: cache) == expected[index % 8]
        }
      }
      var matches = true
      for await result in group { matches = matches && result }
      return matches
    }
    #expect(matches)
    #expect(cache.entryCount == texts.count)
    #expect(cache.retainedSourceBytes == texts.reduce(0) { $0 + $1.utf8.count })
  }

  @Test func thematicBreaksRenderAsDividersNotText() {
    func kinds(_ text: String) -> [String] {
      OpenCodeMarkdownBlock.blocks(from: text).map { block in
        switch block.kind {
        case .divider: "divider"
        case .paragraph: "paragraph"
        case .table: "table"
        default: "other"
        }
      }
    }
    #expect(kinds("First answer.\n\n---\n\nSecond answer.") == ["paragraph", "divider", "paragraph"])
    #expect(kinds("A\n\n***\n\nB\n\n_ _ _\n\nC") == ["paragraph", "divider", "paragraph", "divider", "paragraph"])
    #expect(kinds("A\n\n- - -\n\nB") == ["paragraph", "divider", "paragraph"])
    // Still streaming: two dashes are not yet a break.
    #expect(kinds("A\n\n--") == ["paragraph", "paragraph"])
    #expect(kinds("| a | b |\n|---|---|\n| 1 | 2 |") == ["table"])
    // A bullet is still a bullet.
    #expect(!kinds("- item").contains("divider"))
    #expect(OpenCodeMarkdownBlock.markdown(from: OpenCodeMarkdownBlock.blocks(from: "A\n\n---\n\nB")) == "A\n\n---\n\nB")
  }

  @Test func thematicBreaksNeedThreeOfOneASCIIMark() {
    for line in ["---", "*\t*\t*", "_ _ __"] {
      #expect(OpenCodeMarkdownBlock.isThematicBreak(line), "\(line)")
    }
    for line in ["", "--", "- -", "--*", " ---", "---a", "---\u{301}", "--\u{A0}-", "\u{2013}\u{2013}\u{2013}"] {
      #expect(!OpenCodeMarkdownBlock.isThematicBreak(line), "\(line)")
    }
  }

  @Test func numberedMarkersAreSeparateFromWrappedContent() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "9. A **bold** item\n   with a continuation\n10. Next item\n\nAfter")
    #expect(blocks.count == 3)
    guard case let .numberedItem(marker, content) = blocks[0].kind,
          case let .numberedItem(next, _) = blocks[1].kind,
          case .paragraph = blocks[2].kind else {
      Issue.record("Expected two numbered items followed by ordinary prose")
      return
    }
    #expect(marker == "9.")
    #expect(next == "10.")
    #expect(String(content.characters).contains("with a continuation"))
    #expect(content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
  }
  @Test func blockquoteSeparatesProseAndPreservesInlineFormatting() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Before\n> A **quoted** line\n> continuation\n>\n> Second paragraph\nAfter")
    #expect(blocks.count == 3)
    guard blocks.count == 3, case let .blockquote(quote) = blocks[1].kind else {
      Issue.record("Expected a blockquote between prose blocks")
      return
    }
    #expect(String(quote.characters) == "A quoted line\ncontinuation\n\nSecond paragraph")
    #expect(quote.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
  }

  @Test
  func splitsParagraphsAndFencedCode() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Here is **bold** text.

    ```swift
    let x = 1
    ```

    Trailing paragraph.
    """)

    #expect(blocks.count == 3)
    guard case .paragraph = blocks[0].kind else { Issue.record("expected paragraph"); return }
    guard case let .code(code) = blocks[1].kind else { Issue.record("expected code"); return }
    #expect(code.source == "let x = 1")
    #expect(String(code.text.characters) == "let x = 1")
    guard case .paragraph = blocks[2].kind else { Issue.record("expected paragraph"); return }
  }

  @Test
  func fencedCodeKeepsFirstLineIndentation() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "```text\n  123\n-  45\n```")
    guard case let .code(code) = blocks.first?.kind else { Issue.record("expected code"); return }
    #expect(code.source == "  123\n-  45")
  }

  @Test
  func standaloneMarkdownImagesBecomeViewableBlocks() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Before

    ![Build graph](artifacts/build-graph.png)

    After
    """)

    #expect(blocks.count == 3)
    guard case let .image(alt, source) = blocks[1].kind else {
      Issue.record("expected an image between prose blocks")
      return
    }
    #expect(alt == "Build graph")
    #expect(source == "artifacts/build-graph.png")
    #expect(try JSONDecoder().decode(OpenCodeMarkdownBlock.self, from: JSONEncoder().encode(blocks[1])) == blocks[1])
  }

  @Test
  func markdownImageClientDecodesDataURIAndCachesInIsolatedTestScope() async {
    let client = OpenCodeClient.testValue
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let dataURI = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    let key = "\(server.persistenceID)|/tmp|\(dataURI)"
    #expect(client.cachedMarkdownImage(key) == nil)
    let loaded = await client.markdownImage(server, "/tmp", dataURI, nil)
    #expect(loaded != nil)
    #expect(client.cachedMarkdownImage(key) === loaded)
    #expect(OpenCodeClient.testValue.cachedMarkdownImage(key) == nil, "Each test client has its own cache")
  }

  /// The transcript cache persists code blocks; an encoded `Color` freezes
  /// the appearance it was resolved in, so only source + language may be
  /// stored and the block must be re-highlighted on decode.
  @Test
  func cachedCodeBlocksPersistSourceOnlyAndRehighlight() throws {
    let block = OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: "let x = 1", language: "swift")))
    let data = try JSONEncoder().encode(block)
    let json = String(decoding: data, as: UTF8.self)
    #expect(json.contains("\"source\""))
    #expect(!json.contains("ForegroundColor"), "colours must not be persisted")

    let decoded = try JSONDecoder().decode(OpenCodeMarkdownBlock.self, from: data)
    #expect(decoded == block)
    guard case let .code(code) = decoded.kind else { Issue.record("expected code"); return }
    #expect(code.text == SyntaxHighlighter.highlight("let x = 1", language: "swift"))
  }

  @Test
  func highlightingPreservesTextAndColorsKeywords() {
    let source = """
    // add
    func add(a: Int) -> Int { return a + 1 }
    """
    let highlighted = SyntaxHighlighter.highlight(source, language: "swift")

    #expect(String(highlighted.characters) == source)

    let coloredWords = highlighted.runs.compactMap { run -> String? in
      guard run.foregroundColor != nil else { return nil }
      return String(highlighted.characters[run.range])
    }
    #expect(coloredWords.contains("func"))
    #expect(coloredWords.contains("return"))
    #expect(coloredWords.contains("Int"))
    #expect(coloredWords.contains("// add"))
    #expect(coloredWords.contains("1"))
  }

  @Test
  func highlightingHandlesStringsAndUnknownLanguage() {
    let source = "print(\"hi there\") # note"
    let highlighted = SyntaxHighlighter.highlight(source, language: "ruby")

    #expect(String(highlighted.characters) == source)
    let coloredWords = highlighted.runs.compactMap { run -> String? in
      guard run.foregroundColor != nil else { return nil }
      return String(highlighted.characters[run.range])
    }
    #expect(coloredWords.contains("\"hi there\""))
    #expect(coloredWords.contains("# note"))
  }

  @Test
  func plainTextIsASingleParagraph() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "just text")
    #expect(blocks.count == 1)
  }

  @Test(arguments: [
    ("swift", "🧑🏽‍💻 let café = \"e\u{301} 🐈\" // τέλος\nreturn café", ["let", "\"e\u{301} 🐈\"", "// τέλος", "return"]),
    ("typescript", "const café = 'it\\'s 🐈'; /* 注釈 */ return 42", ["const", "'it\\'s 🐈'", "/* 注釈 */", "return", "42"]),
    ("python", "def résumé():\n  return '👋' # 끝", ["def", "return", "'👋'", "# 끝"]),
    ("swift", "let value = \"unfinished 🐈", ["let", "\"unfinished 🐈"]),
    ("swift", "", []),
  ])
  func highlightingKeepsUnicodeAndPartialTokenBoundaries(language: String, source: String, tokens: [String]) {
    let highlighted = SyntaxHighlighter.highlight(source, language: language)
    #expect(String(highlighted.characters) == source)
    #expect(highlighted.runs.compactMap { run in
      run.foregroundColor == nil ? nil : String(highlighted.characters[run.range])
    } == tokens)
  }

  @Test
  func blankLinesAndListItemsSplitBlocks() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    First paragraph.

    Second paragraph.
    - item one
    - item two
    """)

    #expect(blocks.count == 4)
    guard case let .listItem("•", 0, item) = blocks[2].kind else { Issue.record("expected a bullet"); return }
    #expect(String(item.characters) == "item one")
  }

  @Test
  func nestedListItemsKeepTheirLevel() {
    func shape(_ text: String) -> [String] {
      OpenCodeMarkdownBlock.blocks(from: text).map { block in
        switch block.kind {
        case let .numberedItem(marker, _): "\(marker)0"
        case let .listItem(marker, level, _): "\(marker)\(level)"
        case .paragraph: "p"
        default: "other"
        }
      }
    }
    // Bullets under a numbered item, at three spaces (the item's text column).
    #expect(shape("1. **Architecture:** thin\n2. **Routing:** focus first\n   - The focused session\n   - `HOME` is bound\n3. Last") == ["1.0", "2.0", "•1", "•1", "3.0"])
    // Two- and four-space nesting, a third level, and a return to the top.
    #expect(shape("- a\n  - b\n    - c\n- d") == ["•0", "•1", "•2", "•0"])
    #expect(shape("- a\n    - b\n- c") == ["•0", "•1", "•0"])
    // A nested numbered list keeps its numbers, indented.
    #expect(shape("- a\n  1. b\n  2. c") == ["•0", "1.1", "2.1"])
    // Prose ends the list; the next list starts at the top again.
    #expect(shape("- a\n  - b\n\nAfter\n\n  - c") == ["•0", "•1", "p", "•0"])
  }

  @Test
  func extractsPullRequestCards() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    PR: https://github.com/anomalyco/opencode/pull/41189 — all green.
    """)

    #expect(blocks.count == 2)
    guard case let .pullRequest(title, url) = blocks[1].kind else { Issue.record("expected PR card"); return }
    #expect(title == "anomalyco/opencode #41189")
    #expect(url.absoluteString == "https://github.com/anomalyco/opencode/pull/41189")
  }

  @Test
  func parsesPipeTables() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Intro.

    | Runtime | Notes |
    |---|---|
    | gVisor | default |
    | runc | weaker isolation |

    After.
    """)

    #expect(blocks.count == 3)
    guard case let .table(header, rows) = blocks[1].kind else { Issue.record("expected table"); return }
    #expect(header.map { String($0.characters) } == ["Runtime", "Notes"])
    #expect(rows.count == 2)
    #expect(rows[1].map { String($0.characters) } == ["runc", "weaker isolation"])
  }

  @Test
  func pipeTableAppearsAndAddsRowsBeforeTheStreamEnds() {
    var streamed = ""
    let chunks = [
      "| Fruit | Color |\n",
      "|---|---|\n",
      "| Apple | Red |\n",
      "| Pear | Gre",
      "en |\n",
    ]
    for (index, chunk) in chunks.enumerated() {
      streamed += chunk
      let blocks = OpenCodeMarkdownBlock.blocks(from: streamed)
      if index == 0 {
        #expect(!blocks.contains { if case .table = $0.kind { true } else { false } })
        continue
      }
      guard let table = blocks.first(where: { if case .table = $0.kind { true } else { false } }),
            case let .table(header, rows) = table.kind else {
        Issue.record("The table must appear when the separator arrives, not at text.ended")
        return
      }
      #expect(header.map { String($0.characters) } == ["Fruit", "Color"])
      #expect(rows.count == [0, 0, 1, 2, 2][index])
      if index == 3 { #expect(String(rows[1][1].characters) == "Gre") }
      if index == 4 { #expect(String(rows[1][1].characters) == "Green") }
    }
  }

  @Test
  func extractsHeadings() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    ## Section

    Body text.
    """)

    #expect(blocks.count == 2)
    guard case let .heading(level, heading) = blocks[0].kind else { Issue.record("expected heading"); return }
    #expect(level == 2)
    #expect(String(heading.characters) == "Section")
    guard case .paragraph = blocks[1].kind else { Issue.record("expected paragraph"); return }
  }

  @Test
  func hashesWithoutASpaceStayProse() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    #114 merged, #26 closed — both stories unlocked.

    ##not a heading either
    """)

    #expect(blocks.count == 2)
    for block in blocks {
      guard case .paragraph = block.kind else { Issue.record("expected paragraph, got \(block.kind)"); continue }
    }
  }

  @Test
  func aTabAfterTheHashesStillMakesAHeading() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "###\tSection")
    guard case let .heading(level, heading)? = blocks.first?.kind else { Issue.record("expected heading"); return }
    #expect(level == 3)
    #expect(String(heading.characters) == "Section")
  }

  @Test @MainActor
  func inlineCodeInHeadingsUsesTheHeadingsSizeMonospacedAndSemibold() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "# Upgrade `rc.118` now", inlineCache: nil)
    guard case let .heading(level, heading)? = blocks.first?.kind else {
      Issue.record("Expected a heading block")
      return
    }
    #expect(level == 1)

    let store = TuningStore(defaults: nil)
    let style = MarkdownStyle(store: store)
    let paragraphStyled = style.styled(heading)
    let paragraphCodeFonts = paragraphStyled.runs.compactMap { run -> Font? in
      guard run.inlinePresentationIntent?.contains(.code) == true else { return nil }
      return run.font
    }
    #expect(paragraphCodeFonts == [.system(.subheadline, design: .monospaced)])

    let expected: [(Int, Font)] = [
      (1, .system(.title2, design: .monospaced).weight(.semibold)),
      (2, .system(.title3, design: .monospaced).weight(.semibold)),
      (3, .system(size: 18, weight: .semibold, design: .monospaced)),
      (4, .system(.headline, design: .monospaced).weight(.semibold)),
    ]
    for (hLevel, expectedFont) in expected {
      let styled = style.styled(heading, inHeading: hLevel)
      let codeRuns = styled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
      #expect(codeRuns.count == 1)
      if let run = codeRuns.first {
        #expect(run.font == expectedFont)
        #expect(run.backgroundColor == ThemePalette.inlineCodeFill)
        #expect(run.foregroundColor == ThemePalette.strongText)
      }
    }

    // Inline math inside H3 uses the 18 pt H3 point size (not 17 pt headline).
    #expect(style.headingPointSize(3) == 18)
    #expect(style.headingMathFontSize(3) == InlineMath.fontSize(pointSize: 18))
    #expect(style.headingMathFontSize(3) > InlineMath.fontSize(.headline, .large))
  }

  @Test
  func filePathInlineCodeKeepsItsBackgroundPillAndLink() {
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Check `OpenCode/SessionView.swift` alongside `ConfigPermissionV1`.",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    let style = MarkdownStyle()
    let styled = style.styled(paragraph)
    let codeRuns = styled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
    #expect(codeRuns.count == 2)
    guard codeRuns.count == 2 else { return }

    let fileRun = codeRuns[0]
    let plainRun = codeRuns[1]
    #expect(String(styled[fileRun.range].characters) == "OpenCode/SessionView.swift")
    #expect(fileRun.link != nil, "File-path inline code keeps its viewer link")
    #expect(fileRun.foregroundColor == nil, "Linked inline code keeps the link tint")
    #expect(fileRun.backgroundColor == ThemePalette.inlineCodeFill, "Linked inline code keeps its background pill")

    #expect(String(styled[plainRun.range].characters) == "ConfigPermissionV1")
    #expect(plainRun.link == nil)
    #expect(plainRun.foregroundColor == ThemePalette.strongText)
    #expect(plainRun.backgroundColor == ThemePalette.inlineCodeFill)

    // Inside a heading, file-path inline code also gets the heading's monospaced semibold font and pill fill.
    let headingStyled = style.styled(paragraph, inHeading: 1)
    let headingCodeRuns = headingStyled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
    #expect(headingCodeRuns.allSatisfy { $0.backgroundColor == ThemePalette.inlineCodeFill })
    #expect(headingCodeRuns.allSatisfy { $0.font == .system(.title2, design: .monospaced).weight(.semibold) })
    #expect(headingCodeRuns.first?.link != nil)
    #expect(headingCodeRuns.first?.foregroundColor == nil)
  }

  @Test @MainActor
  func increaseContrastUsesSecondaryOnHeaderProjectLine() {
    #expect(SessionView.headerProjectColor(for: .standard) == .primary.opacity(0.75))
    #expect(SessionView.headerProjectColor(for: .increased) == .secondary)
  }

  @Test @MainActor
  func consecutiveHeadingsUseHeadingBelowGapAndTabularDigitsAreApplied() {
    let h1: OpenCodeMarkdownBlock.Kind = .heading(level: 1, AttributedString("Title"))
    let h2: OpenCodeMarkdownBlock.Kind = .heading(level: 2, AttributedString("Subtitle"))
    let h3: OpenCodeMarkdownBlock.Kind = .heading(level: 3, AttributedString("Section"))
    let body: OpenCodeMarkdownBlock.Kind = .paragraph(AttributedString("Prose"))

    let style = MarkdownStyle()
    #expect(style.gap(after: body, before: h1) == 24)
    #expect(style.gap(after: h1, before: h2) == 8, "Consecutive headings use headingBelow, not headingAbove")
    #expect(style.gap(after: h2, before: h3) == 8)
    #expect(style.gap(after: h2, before: body) == 8)

    #expect(TranscriptTimeStamp.font == .caption.monospacedDigit())
    #expect(MarkdownTable.cellFont(isHeader: false) == .subheadline.monospacedDigit())
    #expect(MarkdownTable.cellFont(isHeader: true) == .subheadline.weight(.semibold).monospacedDigit())
  }

  @Test @MainActor
  func refinedStandardTypographyDefaultsAndIncreaseContrast() {
    let wasEnabled = TuningStore.shared.isEnabled
    TuningStore.shared.setEnabled(false)
    defer {
      if wasEnabled { TuningStore.shared.setEnabled(true) }
    }
    let store = TuningStore(defaults: nil)
    #expect(TranscriptTunables.bodySize.defaultValue == 17)
    #expect(TranscriptTunables.bodyLeading.defaultValue == 4.5)
    #expect(TranscriptTunables.bodyTone.defaultValue == 0.92)
    #expect(TranscriptTunables.h1Size.defaultValue == 22)
    #expect(TranscriptTunables.h2Size.defaultValue == 20)
    #expect(TranscriptTunables.h3Size.defaultValue == 18)
    #expect(TranscriptTunables.h3Weight.defaultValue == .bold)
    // Per Kit's note on D-52 option 2, Used N and Working stay at 17 pt body size.
    #expect(TranscriptTunables.metaSize.defaultValue == 17)
    #expect(TranscriptTunables.listNumSize.defaultValue == 13)
    #expect(TranscriptTunables.codeLeading.defaultValue == 3)
    #expect(TranscriptTunables.paragraphGap.defaultValue == MarkdownStyle.inheritedParagraphGap)
    #expect(TranscriptTunables.paragraphGap.label == "Paragraph gap (pt, 0 = 2 × flowHalf)")
    #expect(TranscriptMetrics.metaFont() == .body)
    #expect(TranscriptMetrics.metaFont(weight: .medium) == .body.weight(.medium))
    #expect(TranscriptMetrics.metaRollingFont == .textStyle(.body, monospacedDigits: true))

    let standard = MarkdownStyle(contrast: .standard, dynamicTypeSize: .large, store: store)
    #expect(standard.bodyFont == .body)
    #expect(standard.lineSpacing == 4.5)
    #expect(standard.codeLineSpacing == 3)
    #expect(standard.bodyColor == ThemePalette.bodyText(tone: 0.92))
    #expect(standard.headingFont(1) == .title2.weight(.bold))
    #expect(standard.headingFont(2) == .title3.weight(.semibold))
    #expect(standard.headingFont(3) == .system(size: 18, weight: .bold, design: .default))
    #expect(standard.headingFont(4) == .headline)
    #expect(standard.listNumberFont == .footnote.monospacedDigit())
    #expect(MarkdownStyle.paragraphGap == 16)
    #expect(standard.paragraphGap == 16)

    // Under Increase Contrast, body prose returns to full primary.
    let highContrast = MarkdownStyle(contrast: .increased, dynamicTypeSize: .large, store: store)
    #expect(highContrast.bodyColor == ThemePalette.strongText)

    // Bold spans pop at 100% primary against 92% body prose, while done-task
    // secondary items and links keep their own styles.
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Moving fixed **three subtle bugs** in [the stream](https://example.com).",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    let styledStandard = standard.styled(paragraph)
    let boldRuns = styledStandard.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(boldRuns.count == 1)
    #expect(boldRuns.first?.foregroundColor == ThemePalette.strongText)

    let styledSecondary = standard.styled(paragraph, secondary: true)
    let secondaryBold = styledSecondary.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(secondaryBold.first?.foregroundColor == nil)

    let styledHighContrast = highContrast.styled(paragraph)
    let contrastBold = styledHighContrast.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(contrastBold.first?.foregroundColor == nil)
  }

  @Test @MainActor
  func accessibilityDynamicTypeScalesH3MarkersAndLeading() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TranscriptTunables.register(in: store)

    let ax3Traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(.accessibility3))
    let ax3 = MarkdownStyle(contrast: .standard, dynamicTypeSize: .accessibility3, store: store)

    let expectedH3Size = UIFontMetrics(forTextStyle: .headline).scaledValue(for: 18, compatibleWith: ax3Traits)
    #expect(ax3.headingPointSize(3) == expectedH3Size)
    #expect(ax3.headingFont(3) == .system(size: expectedH3Size, weight: .bold, design: .default))
    #expect(ax3.headingCodeFont(3) == .system(size: expectedH3Size, weight: .semibold, design: .monospaced))
    #expect(ax3.headingMathFontSize(3) == InlineMath.fontSize(pointSize: expectedH3Size))

    let expectedBodyLeading = UIFontMetrics(forTextStyle: .body).scaledValue(for: 4.5, compatibleWith: ax3Traits)
    let expectedCodeLeading = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 3, compatibleWith: ax3Traits)
    #expect(ax3.lineSpacing == expectedBodyLeading)
    #expect(ax3.lineSpacing > 4.5)
    #expect(ax3.codeLineSpacing == expectedCodeLeading)
    #expect(ax3.codeLineSpacing > 3)

    // Default 13 pt list numbers use `.footnote.monospacedDigit()`, and tuned
    // marker sizes scale along `.footnote` with Dynamic Type.
    #expect(ax3.listNumberFont == .footnote.monospacedDigit())
    store.set("transcript.typography.listNumSize", to: .number(14))
    let expectedMarkerSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 14, compatibleWith: ax3Traits)
    #expect(ax3.listNumberFont == Font.system(size: expectedMarkerSize, weight: .regular, design: .default).monospacedDigit())

    // Zero code leading (Before D-52) stays zero across Dynamic Type sizes.
    store.set("transcript.typography.codeLeading", to: .number(0))
    #expect(ax3.codeLineSpacing == 0)
  }

  @Test @MainActor
  func quotesAndTablesKeepMainColourPolicyAcrossContrastModes() {
    let store = TuningStore(defaults: nil)
    let standard = MarkdownStyle(contrast: .standard, dynamicTypeSize: .large, store: store)
    let increased = MarkdownStyle(contrast: .increased, dynamicTypeSize: .large, store: store)

    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "> Quoted **bold** and `inlineCode` stay on the quote's hierarchy.",
      inlineCache: nil
    )
    guard case let .blockquote(quote)? = blocks.first?.kind else {
      Issue.record("Expected a blockquote")
      return
    }

    for style in [standard, increased] {
      let styledQuote = style.styled(quote, tonesBody: false)
      let boldRuns = styledQuote.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
      let codeRuns = styledQuote.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
      let plainRuns = styledQuote.runs.filter { $0.inlinePresentationIntent == nil }
      #expect(boldRuns.count == 1)
      #expect(boldRuns.first?.foregroundColor == nil, "Quoted bold inherits the quote's .secondary style without jumping to .primary")
      #expect(plainRuns.allSatisfy { $0.foregroundColor == nil })
      #expect(codeRuns.count == 1)
      #expect(codeRuns.first?.foregroundColor == ThemePalette.strongText)
      #expect(codeRuns.first?.backgroundColor == ThemePalette.inlineCodeFill)
    }

    // Under Increase Contrast, UIKit's secondary label colour (used by quoted
    // text and quoted bold) is never dimmer than in standard contrast.
    for userInterfaceStyle in [UIUserInterfaceStyle.light, .dark] {
      let normalTraits = UITraitCollection { traits in
        traits.userInterfaceStyle = userInterfaceStyle
        traits.accessibilityContrast = .normal
      }
      let highTraits = UITraitCollection { traits in
        traits.userInterfaceStyle = userInterfaceStyle
        traits.accessibilityContrast = .high
      }
      var normalAlpha: CGFloat = 0
      var highAlpha: CGFloat = 0
      UIColor.secondaryLabel.resolvedColor(with: normalTraits).getRed(nil, green: nil, blue: nil, alpha: &normalAlpha)
      UIColor.secondaryLabel.resolvedColor(with: highTraits).getRed(nil, green: nil, blue: nil, alpha: &highAlpha)
      #expect(highAlpha >= normalAlpha)
    }

    // Table headers and body cells keep main's inline code colour (.primary on
    // tertiarySystemFill) and never apply body-tone bold overrides.
    let cellBlocks = OpenCodeMarkdownBlock.blocks(from: "Header **bold** and `cellCode`", inlineCache: nil)
    guard case let .paragraph(cellText)? = cellBlocks.first?.kind else {
      Issue.record("Expected cell text")
      return
    }
    for style in [standard, increased] {
      let styledCell = style.styled(cellText, tonesBody: false)
      let codeRun = styledCell.runs.first { $0.inlinePresentationIntent?.contains(.code) == true }
      let boldRun = styledCell.runs.first { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
      #expect(codeRun?.foregroundColor == ThemePalette.strongText, "Table header and body inline code stays .primary as on main")
      #expect(codeRun?.backgroundColor == ThemePalette.inlineCodeFill)
      #expect(boldRun?.foregroundColor == nil)
    }
  }

  @Test @MainActor
  func multilineCodeMeasuredHeightEqualsSettledHeight() {
    let store = TuningStore(defaults: nil)
    let style = MarkdownStyle(store: store)
    let codeLeading = style.codeLineSpacing
    #expect(codeLeading == 3)

    let source = "let a = 1\nlet b = 2\nlet c = 3\nreturn a + b + c"
    let block = OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: source, language: "swift")))
    guard case let .code(code) = block.kind else {
      Issue.record("Expected code block")
      return
    }
    let reveal = TranscriptTextReveal()
    let now = 100.0
    reveal.now = { now }
    let active = [TranscriptTextReveal.Arrival(offset: 10, time: now - 0.05, duration: 0.2)]

    let streamingHost = UIHostingController(
      rootView: ArrivingText(
        text: code.text,
        arrivals: active,
        knownLength: source.count,
        lineSpacing: codeLeading
      ) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(codeLeading).foregroundStyle(.primary)
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    let settledHost = UIHostingController(
      rootView: ArrivingText(
        text: code.text,
        arrivals: [],
        knownLength: source.count,
        lineSpacing: codeLeading
      ) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(codeLeading).foregroundStyle(.primary)
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    let targetSize = CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude)
    let streamingHeight = streamingHost.sizeThatFits(in: targetSize).height
    let settledHeight = settledHost.sizeThatFits(in: targetSize).height
    #expect(streamingHeight == settledHeight)

    let unspacedHost = UIHostingController(
      rootView: ArrivingText(text: code.text, arrivals: [], lineSpacing: 0) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(0).foregroundStyle(.primary)
      }
    )
    let unspacedHeight = unspacedHost.sizeThatFits(in: targetSize).height
    #expect(settledHeight > unspacedHeight)
  }

  @Test @MainActor
  func paragraphGapSurvivesBakeAndExplicitInheritFollowsFlowHalf() {
    let offStore = TuningStore(defaults: nil)
    // Simulate `bun scripts/tune.ts bake` having rewritten `default:` to 18,
    // with tuning off so `value == defaultValue == 18`.
    let baked18 = Tunable<CGFloat>("transcript.typography.paragraphGap", "Paragraph gap (pt)", default: 18, in: 0...24, step: 1)
    #expect(offStore.value(of: baked18) == baked18.defaultValue)
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: offStore.value(of: baked18), flowHalf: 8) == 18)

    // Explicit inherit sentinel (`0`, live or baked) and `nil` follow `flowHalf * 2`.
    let bakedInherit = Tunable<CGFloat>(
      "transcript.typography.paragraphGap",
      "Paragraph gap (pt)",
      default: MarkdownStyle.inheritedParagraphGap,
      in: 0...24,
      step: 1
    )
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: offStore.value(of: bakedInherit), flowHalf: 10) == 20)
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: nil, flowHalf: 12) == 24)

    let liveStore = TuningStore(defaults: nil)
    liveStore.setEnabled(true)
    TranscriptTunables.register(in: liveStore)
    let style = MarkdownStyle(store: liveStore)

    // Because `paragraphGap` defaults to `0` (`inheritedParagraphGap`), tuning
    // `transcript.row.flowHalf` without touching `paragraphGap` produces
    // `flowHalf * 2` gaps.
    for (flowHalf, expectedGap) in [(CGFloat(8), CGFloat(16)), (6, 12), (10, 20), (12, 24)] {
      liveStore.set("transcript.row.flowHalf", to: .number(Double(flowHalf)))
      #expect(liveStore.value(of: TranscriptTunables.paragraphGap) == MarkdownStyle.inheritedParagraphGap)
      #expect(style.paragraphGap == expectedGap)
      #expect(TranscriptTunables.layoutSnapshot(in: liveStore).paragraphGap == expectedGap)
    }

    // A positive tuned value overrides the inherited gap until reset to `0`.
    liveStore.set("transcript.typography.paragraphGap", to: .number(18))
    #expect(style.paragraphGap == 18)
    #expect(TranscriptTunables.layoutSnapshot(in: liveStore).paragraphGap == 18)
  }

  @Test
  func markdownQuoteFormatsABlockquoteAndAppendsItToTheDraft() {
    #expect(MarkdownQuote.blockquote(from: "   \n ") == nil)
    #expect(MarkdownQuote.blockquote(from: "One\nTwo") == "> One\n> Two")
    #expect(MarkdownQuote.blockquote(from: "One\u{2028}Two\u{2029}Three") == "> One\n> Two\n> Three")
    #expect(MarkdownQuote.append("> One", to: "") == "> One\n\n")
    #expect(MarkdownQuote.append("> Two", to: "Existing draft\n") == "Existing draft\n\n> Two\n\n")
    #expect(MarkdownQuote.fencedCode("let x = 1\n", language: "swift") == "```swift\nlet x = 1\n```")
    #expect(MarkdownQuote.fencedCode("a ``` b", language: nil) == "````\na ``` b\n````")
  }
}
