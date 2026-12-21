import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct SyntaxHighlighterTests {
  @Test(arguments: [
    nil, "", "   ", "text", "TEXT", "txt", "plaintext", "plain",
    "none", "nohighlight", "no-highlight", "raw", "ascii", "output",
    "log", "md", "markdown", "mdx", "csv", "tsv", "rtf",
    "text title=\"draft.txt\"",
  ] as [String?])
  func leavesUnlabelledAndPlainTextBlocksUncolored(language: String?) {
    let source = """
    Here's what is going on:
    1. There are dozens and dozens of agents.
    2. If Claude Code says "hi", it's still plain text. # not a comment
    """
    let highlighted = SyntaxHighlighter.highlight(source, language: language)
    #expect(String(highlighted.characters) == source)
    #expect(highlighted.runs.allSatisfy { $0.foregroundColor == nil }, "language=\(String(describing: language))")

    let incremental = SyntaxHighlighter.highlightIncremental(source, language: language, reusing: nil)
    #expect(incremental.text.runs.allSatisfy { $0.foregroundColor == nil })

    let mutable = NSMutableAttributedString(string: source)
    SyntaxHighlighter.applyHighlighting(to: mutable, source: source, language: language)
    var foundColor = false
    mutable.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: mutable.length)) { value, _, stop in
      if value != nil {
        foundColor = true
        stop.pointee = true
      }
    }
    #expect(!foundColor)
  }

  @Test func resolvesLanguageBeforeInfoStringAttributesAndKeepsExplicitCodeColored() {
    let swiftWithTitle = SyntaxHighlighter.highlight("let x = 1", language: "swift title=\"App.swift\"")
    let swiftTokens = swiftWithTitle.runs.compactMap {
      $0.foregroundColor == nil ? nil : String(swiftWithTitle.characters[$0.range])
    }
    #expect(swiftTokens == ["let", "1"])

    let markdown = OpenCodeMarkdownBlock.blocks(from: """
    ```
    Here's a draft with and, of, is, and 1.
    ```
    """)
    guard case let .code(code) = markdown.first?.kind else {
      Issue.record("expected code block")
      return
    }
    #expect(code.text.runs.allSatisfy { $0.foregroundColor == nil })
  }

  @Test func agentTextDocumentLeavesExtensionlessAndTextFilesUncolored() {
    for name in ["README", "LICENSE", "draft.txt", "notes.text"] {
      let document = AgentTextDocument(source: "Here's a note with and, of, and 1.", fileName: name, focusLine: nil)
      #expect(document.lines.allSatisfy { line in line.runs.allSatisfy { $0.foregroundColor == nil } }, "\(name)")
    }
  }
}
