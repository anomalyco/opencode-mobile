import Foundation
import Testing
@testable import OpenCode

/// Inline math boundaries and double-tilde strikethrough.
struct InlineMarkdownParityTests {
  private func parse(_ markdown: String) -> AttributedString {
    OpenCodeMarkdownBlock.uncachedInlineEntry(markdown).attributed
  }

  private func math(_ markdown: String) -> [String] {
    MathSyntax.extractInline(markdown).spans.map(\.source)
  }

  private func struck(_ text: AttributedString) -> [String] {
    text.runs.compactMap { run in
      run.inlinePresentationIntent?.contains(.strikethrough) == true ? String(text[run.range].characters) : nil
    }
  }

  private func links(_ text: AttributedString) -> [String] {
    text.runs.compactMap { $0.link?.absoluteString }
  }

  @Test(arguments: ["$HOME/$USER", "$PATH:$HOME/bin", "cd $ROOT/$DIR now", "$A+$B", "$a$_b", "$5/$6"])
  func shellVariablesAreNotMath(text: String) {
    #expect(math(text).isEmpty)
    #expect(String(parse(text).characters) == text)
  }

  @Test func mathStillClosesBeforePunctuationAndOtherScripts() {
    #expect(math("$x$, ($y$) and **$z$**") == ["x", "y", "z"])
    #expect(math("$HOME/$USER then $n^2$.") == ["n^2"])
    #expect(math("値は$x$です") == ["x"])
    #expect(math("$$x$$th") == ["x"])
  }

  @Test(arguments: ["~a~", "3~5 or 30~60%", "about ~20 files and ~30 more", "a~b~c", "~~~a~~~"])
  func singleTildesStayLiteral(text: String) {
    let parsed = parse(text)
    #expect(struck(parsed).isEmpty)
    #expect(String(parsed.characters) == text)
  }

  @Test func doubleTildesStillStrikeThrough() {
    #expect(struck(parse("~~gone~~")) == ["gone"])
    let mixed = parse("~hi~ and ~~bye~~")
    #expect(struck(mixed) == ["bye"])
    #expect(String(mixed.characters) == "~hi~ and bye")
    #expect(struck(parse("~~a ~b~ c~~")) == ["a ~b~ c"])
  }

  @Test func singleTildesLeaveCodeLinksAndMathAlone() {
    let parsed = parse("`~a~` ~b~ $c~d$")
    #expect(struck(parsed).isEmpty)
    #expect(String(parsed.characters) == "~a~ ~b~ c~d")
    let linked = MarkdownStrikethrough.parse("[docs](https://example.com/~demo) https://example.com/x~ ~b~")
    #expect(links(linked) == ["https://example.com/~demo", "https://example.com/x"])
    let code = parsed.runs.first { $0.inlinePresentationIntent?.contains(.code) == true }
    #expect(code.map { String(parsed[$0.range].characters) } == "~a~")
  }

  @Test(arguments: ["_", "*"])
  func singleTildesKeepEmphasisBesideThem(mark: String) {
    let parsed = MarkdownStrikethrough.parse("~\(mark)text\(mark)~")
    #expect(String(parsed.characters) == "~text~")
    #expect(parsed.runs.contains { $0.inlinePresentationIntent == .emphasized })
  }

  @Test(arguments: [
    ("~https://example.com~", "https://example.com"),
    ("~www.example.com~", "http://www.example.com"),
    ("~see https://example.com/~demo~", "https://example.com/~demo"),
    ("~https://example.com/café%20menu~", "https://example.com/caf%C3%A9%20menu"),
    ("~demo@example.com~", "mailto:demo@example.com"),
  ])
  func singleTildesKeepBareLinksBesideThem(text: String, link: String) {
    let parsed = MarkdownStrikethrough.parse(text)
    #expect(struck(parsed).isEmpty)
    #expect(String(parsed.characters) == text)
    #expect(links(parsed) == [link])
  }

  @Test(arguments: [
    (
      "[https://example.com](https://evil.example) ~https://example.com~ https://example.com",
      "https://example.com ~https://example.com~ https://example.com",
      ["https://evil.example", "https://example.com", "https://example.com"]
    ),
    (
      "~[https://example.com](https://other.example) https://example.com~",
      "~https://example.com https://example.com~",
      ["https://other.example", "https://example.com"]
    ),
    (
      "[www.example.com](https://other.example) ~www.example.com~ www.example.com",
      "www.example.com ~www.example.com~ www.example.com",
      ["https://other.example", "http://www.example.com", "http://www.example.com"]
    ),
    (
      "![https://example.com](https://example.com/c.png) ~https://example.com~",
      "https://example.com ~https://example.com~",
      ["https://example.com"]
    ),
    (
      "[https://example.com] ~https://example.com~",
      "[https://example.com] ~https://example.com~",
      ["https://example.com"]
    ),
  ])
  func bareLinksKeepTheirTargetAfterTheSameText(text: String, shown: String, targets: [String]) {
    let parsed = MarkdownStrikethrough.parse(text)
    #expect(struck(parsed).isEmpty)
    #expect(String(parsed.characters) == shown)
    #expect(links(parsed) == targets)
  }

  @Test func separateLinksToOneTargetStaySeparate() {
    let parsed = MarkdownStrikethrough.parse(#"[www\.example.com](http://www.example.com) ~www.example.com/x www.example.com/x~"#)
    #expect(struck(parsed).isEmpty)
    #expect(links(parsed) == ["http://www.example.com", "http://www.example.com/x", "http://www.example.com/x"])
    let styled = MarkdownStrikethrough.parse("~[see **docs** now](https://example.com) [more](https://example.com)~")
    #expect(String(styled.characters) == "~see docs now more~")
    #expect(styled.runs[\.link].compactMap { $0.0?.absoluteString } == ["https://example.com", "https://example.com"])
  }

  @Test(arguments: ["arr[0](x ~a~", "foo ](bar ~a~"])
  func singleTildesStayLiteralAfterAnUnclosedDestination(text: String) {
    let parsed = MarkdownStrikethrough.parse(text)
    #expect(struck(parsed).isEmpty)
    #expect(String(parsed.characters) == text)
  }
  @Test func singleTildesSurviveInLinkTitles() {
    let parsed = MarkdownStrikethrough.parse(#"[docs](https://example.com "a~b") ![chart](https://example.com/c.png "c~d") ~e~"#)
    #expect(parsed.runs.compactMap { $0.alternateDescription } == ["a~b", "c~d"])
    #expect(String(parsed.characters) == "docs chart ~e~")
  }

  @Test(arguments: [
    ("the most recent ~20 files", "the most recent ~20 files"),
    ("~gone", "~gone"),
    ("~~gone", "~~gone~~"),
    ("~~gone~", "~~gone~~"),
    ("~~gone ~5 more", "~~gone ~5 more~~"),
    ("~~hello **bold ~", "~~hello **bold**~~"),
    ("~~hello **bold ~ **", "~~hello **bold ~**~~"),
    ("~5 and **bold", "~5 and **bold**"),
  ])
  func onlyDoubleTildesAreHealed(raw: String, healed: String) {
    #expect(MarkdownTailHeal.heal(raw) == healed)
  }
}
