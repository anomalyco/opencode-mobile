import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct UserBubbleLargeTextTests {
  private static let firstID = "ses_test0000000000000000000001"
  private static let secondID = "ses_test0000000000000000000002"
  private static let thirdID = "ses_test0000000000000000000003"

  @Test func emptyAndShortMessagesStayOneChunk() {
    #expect(SessionMentionText.chunks("") == [.init(text: "", mentions: [])])

    let short = "Check \(Self.firstID) and @session:\(Self.secondID)."
    let chunks = SessionMentionText.chunks(short)
    #expect(chunks.count == 1)
    #expect(chunks[0].text == short)
    #expect(chunks[0].mentions.map(\.id) == [Self.firstID, Self.secondID])
  }

  @Test func multiLineSplitsOnNewlinesWithinBounds() {
    let lines = (1...70).map { "Line \($0): " + String(repeating: "alpha ", count: 10) }
    let text = lines.joined(separator: "\n")
    let chunks = SessionMentionText.chunks(text)

    #expect(chunks.count > 1)
    #expect(chunks.map(\.text).joined(separator: "\n") == text)
    for chunk in chunks {
      #expect(chunk.text.count <= SessionMentionText.maxChunkCharacters)
      let lineCount = chunk.text.split(separator: "\n", omittingEmptySubsequences: false).count
      #expect(lineCount <= SessionMentionText.maxChunkLines)
    }
  }

  @Test func preservesConsecutiveBlankLinesAndTrailingNewline() {
    let text = "one\n\n\ntwo\n\nthree\n"
    let chunks = SessionMentionText.chunks(text, maxCharacters: 100, maxLines: 2)
    #expect(chunks.map(\.text).joined(separator: "\n") == text)

    let allBlank = String(repeating: "\n", count: 60)
    let blankChunks = SessionMentionText.chunks(allBlank)
    #expect(blankChunks.count > 1)
    #expect(blankChunks.map(\.text).joined(separator: "\n") == allBlank)
  }

  @Test func handlesCRLFLineBreaks() {
    let lines = (1...40).map { "Row \($0)" }
    let text = lines.joined(separator: "\r\n")
    let chunks = SessionMentionText.chunks(text, maxCharacters: 500, maxLines: 10)
    #expect(chunks.count == 4)
    #expect(chunks.map(\.text).joined(separator: "\r\n") == text)
  }

  @Test func splitsHugeSingleLineAndPrefersWhitespace() {
    let words = Array(repeating: "word", count: 4_000).joined(separator: " ")
    let wordChunks = SessionMentionText.chunks(words)
    #expect(wordChunks.count > 1)
    #expect(wordChunks.map(\.text).joined() == words)
    for chunk in wordChunks {
      #expect(chunk.text.count <= SessionMentionText.maxChunkCharacters)
    }
    for chunk in wordChunks.dropLast() {
      #expect(chunk.text.last == " ")
    }

    let unbroken = String(repeating: "x", count: 20_000)
    let unbrokenChunks = SessionMentionText.chunks(unbroken)
    #expect(unbrokenChunks.count > 1)
    #expect(unbrokenChunks.map(\.text).joined() == unbroken)
    for chunk in unbrokenChunks {
      #expect(chunk.text.count <= SessionMentionText.maxChunkCharacters)
    }
  }

  @Test func neverSplitsSessionMentionStraddlingBoundary() {
    for token in [Self.firstID, "@session:\(Self.firstID)"] {
      let prefix = String(repeating: "a", count: 50) + " "
      let suffix = " " + String(repeating: "b", count: 50)
      let text = prefix + token + suffix
      // Place the limit inside the token, both with and without spaces.
      let chunks = SessionMentionText.chunks(text, maxCharacters: prefix.count + 10, maxLines: 25)
      #expect(chunks.map(\.text).joined() == text)
      let matched = chunks.flatMap { chunk in
        chunk.mentions.map { String(chunk.text[$0.range]) }
      }
      #expect(matched == [token])

      let noSpaces = String(repeating: ".", count: 50) + token + String(repeating: ".", count: 50)
      let tight = SessionMentionText.chunks(noSpaces, maxCharacters: 60, maxLines: 25)
      #expect(tight.map(\.text).joined() == noSpaces)
      let tightMatched = tight.flatMap { chunk in
        chunk.mentions.map { String(chunk.text[$0.range]) }
      }
      #expect(tightMatched == [token])
    }
  }

  @Test func hardSplitDoesNotInventFalseMentionFromPathOrIdentifier() {
    let prefix = String(repeating: "p", count: 49) + "/"
    let text = prefix + Self.firstID + String(repeating: "z", count: 20)
    #expect(SessionLink.mentions(in: text).isEmpty)

    let chunks = SessionMentionText.chunks(text, maxCharacters: prefix.count, maxLines: 25)
    #expect(chunks.map(\.text).joined() == text)
    #expect(chunks.flatMap(\.mentions).isEmpty)

    let pathOnly = prefix + Self.firstID
    #expect(SessionLink.mentions(in: pathOnly).isEmpty)
    let pathChunks = SessionMentionText.chunks(pathOnly, maxCharacters: prefix.count, maxLines: 25)
    #expect(pathChunks.flatMap(\.mentions).isEmpty)
  }

  @Test func preservesEmojiGraphemeClustersAcrossHardSplit() {
    let cluster = "👨\u{200D}👩\u{200D}👧\u{200D}👦"
    let flag = "🇺🇸"
    let unit = cluster + flag + "e\u{0301}"
    let text = String(repeating: unit, count: 40)
    let chunks = SessionMentionText.chunks(text, maxCharacters: 17, maxLines: 25)
    #expect(chunks.count > 1)
    #expect(chunks.map(\.text).joined() == text)
    for chunk in chunks {
      #expect(chunk.text.count <= 17)
    }
  }

  @Test func uniqueIDsDeduplicatesAcrossChunksInOrder() {
    let lines = [
      "Start \(Self.firstID)",
      "Second \(Self.secondID)",
      "Repeat \(Self.firstID)",
      "Third @session:\(Self.thirdID)",
    ]
    let chunks = SessionMentionText.chunks(lines.joined(separator: "\n"), maxCharacters: 200, maxLines: 1)
    #expect(chunks.count == 4)
    #expect(SessionMentionText.uniqueIDs(in: chunks) == [Self.firstID, Self.secondID, Self.thirdID])
  }

  @Test func chunkedHeightMatchesSingleTextIncludingBlankLines() {
    let lines = (1...30).map { index -> String in
      if index == 25 || index == 26 { return "" }
      return "Line \(index) sample text"
    }
    let text = lines.joined(separator: "\n")
    let width: CGFloat = 256

    let single = UIHostingController(
      rootView: Text(text)
        .font(.body)
        .lineSpacing(UserBubbleFold.lineSpacing)
        .environment(\.dynamicTypeSize, .large)
    ).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height

    let chunked = UIHostingController(
      rootView: SessionMentionText(text: text)
        .lineSpacing(UserBubbleFold.lineSpacing)
        .environment(\.dynamicTypeSize, .large)
    ).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height

    #expect(abs(chunked - single) <= 2, "chunked=\(chunked) single=\(single)")
  }

  @Test func largeMessageWithMentionsStaysBelowMetalTextureLimitPerChunkAndRendersInk() {
    let paragraph = "Review the parser output, verify every invariant, and keep the diff minimal. "
    let lines = (1...70).map { index -> String in
      let body = String(repeating: paragraph, count: 3)
      switch index {
      case 1, 35: return "- Item \(index) `\(Self.firstID)` \(body)"
      case 18, 52: return "- Item \(index) @session:\(Self.secondID) \(body)"
      case 68: return "- Item \(index) \"\(Self.thirdID)\" \(body)"
      default: return "- Item \(index) \(body)"
      }
    }
    let text = lines.joined(separator: "\n")
    #expect(text.count > 13_000)

    let width: CGFloat = 256
    let maxMetalPointsAt3x: CGFloat = 16_384 / 3
    let chunks = SessionMentionText.chunks(text)
    #expect(chunks.count > 1)

    let totalHeight = UIHostingController(
      rootView: SessionMentionText(text: text)
        .lineSpacing(UserBubbleFold.lineSpacing)
        .environment(\.dynamicTypeSize, .large)
    ).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    #expect(totalHeight > maxMetalPointsAt3x, "Fixture should exceed 16,384 px at 3x (got \(totalHeight * 3) px)")

    for chunk in chunks {
      let view = SessionMentionText(text: chunk.text)
        .lineSpacing(UserBubbleFold.lineSpacing)
        .foregroundStyle(.white)
        .frame(width: width, alignment: .leading)
        .background(.black)
        .environment(\.dynamicTypeSize, .large)
        .environment(\.colorScheme, .dark)
      let size = UIHostingController(rootView: view)
        .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
      #expect(size.height < maxMetalPointsAt3x, "Chunk height \(size.height * 3) px exceeds Metal limit")

      if !chunk.mentions.isEmpty {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let cgImage = renderer.cgImage
        #expect(cgImage != nil)
        if let cgImage {
          #expect(Self.hasNonBlackPixel(cgImage), "Chunk with session chip rendered blank")
        }
      }
    }

    // Also verify the folded and expanded user bubble measure cleanly.
    let folded = UIHostingController(
      rootView: TranscriptUserMessageView(
        message: TranscriptUserMessage(id: "msg_large", text: text, images: [], files: [], pending: nil),
        fold: UserBubbleFold.State(isExpanded: false)
      ).environment(\.dynamicTypeSize, .large)
    ).sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height

    let expanded = UIHostingController(
      rootView: TranscriptUserMessageView(
        message: TranscriptUserMessage(id: "msg_large", text: text, images: [], files: [], pending: nil),
        fold: UserBubbleFold.State(isExpanded: true)
      ).environment(\.dynamicTypeSize, .large)
    ).sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height

    #expect(folded < 350)
    #expect(expanded > maxMetalPointsAt3x)
  }

  @Test func splitsStandaloneCRAndUnicodeLineSeparators() {
    let maxMetalPointsAt3x: CGFloat = 16_384 / 3
    for separator in ["\r", "\u{2028}", "\u{2029}"] {
      let text = Self.firstID + separator + Array(repeating: "a", count: 400).joined(separator: separator)
      let chunks = SessionMentionText.chunks(text)
      #expect(chunks.count > 10)
      #expect(chunks.map(\.text).joined(separator: separator) == text)
      for chunk in chunks {
        let height = UIHostingController(
          rootView: SessionMentionText(text: chunk.text)
            .lineSpacing(UserBubbleFold.lineSpacing)
            .environment(\.dynamicTypeSize, .large)
        ).sizeThatFits(in: CGSize(width: 256, height: CGFloat.greatestFiniteMagnitude)).height
        #expect(height < maxMetalPointsAt3x, "Chunk height \(height * 3) px exceeds Metal limit")
      }
    }
  }

  @Test func accessibility5WideGlyphsStayBelowMetalTextureLimit() {
    let maxMetalPointsAt3x: CGFloat = 16_384 / 3
    let wideTitle = String(repeating: "漢", count: 40)
    let context = SessionLinkContext(targets: [Self.firstID: .session(title: wideTitle, parentID: nil)])
    let text = "\(Self.firstID) " + String(repeating: "漢", count: 1_100)
    let budget = SessionMentionText.maxChunkCharacters(for: .accessibility5)
    let chunks = SessionMentionText.chunks(text, maxCharacters: budget)
    #expect(chunks.count > 1)
    #expect(chunks.map(\.text).joined() == text)

    for chunk in chunks {
      let height = UIHostingController(
        rootView: SessionMentionText(text: chunk.text)
          .lineSpacing(UserBubbleFold.lineSpacing)
          .environment(\.dynamicTypeSize, .accessibility5)
          .environment(\.sessionLinks, context)
      ).sizeThatFits(in: CGSize(width: 200, height: CGFloat.greatestFiniteMagnitude)).height
      #expect(height < maxMetalPointsAt3x, "accessibility5 chunk \(height * 3) px exceeds Metal limit")
    }
  }

  @Test func repeatedMentionsWithMultilineAndWideTitlesStayBelowMetalTextureLimit() throws {
    let maxMetalPointsAt3x: CGFloat = 16_384 / 3
    let text = Array(repeating: Self.firstID, count: 20).joined(separator: " ")

    // 20 single-character lines (39 characters total) using mixed line breaks.
    let separators = ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{0085}"]
    var multilineTitle = "a"
    for index in 1..<20 {
      multilineTitle += separators[(index - 1) % separators.count] + "a"
    }
    let multilineTarget = SessionLinkTarget.session(title: multilineTitle, parentID: nil)
    let normalized = multilineTarget.label(for: Self.firstID)
    let normalizedHasNewline = normalized.contains(where: \.isNewline)
    #expect(!normalizedHasNewline)
    #expect(normalized == Array(repeating: "a", count: 20).joined(separator: " "))
    #expect(SessionLinkTarget.session(title: " \n\r\n\u{2028} ", parentID: nil).label(for: Self.firstID) == "New Session")
    #expect(SessionLinkTarget.session(title: "First\n\nSecond", parentID: nil).label(for: Self.firstID) == "First Second")

    let multilineContext = SessionLinkContext(targets: [Self.firstID: multilineTarget])
    let wideContext = SessionLinkContext(targets: [
      Self.firstID: .session(title: String(repeating: "漢", count: 40), parentID: nil),
    ])

    let presented = try #require(SessionMentionText.chips(Self.firstID, context: multilineContext))
    let presentedHasNewline = String(presented.text.characters).contains(where: \.isNewline)
    #expect(!presentedHasNewline)

    for (label, context, sample) in [
      ("multiline-20", multilineContext, text),
      ("cjk-40", wideContext, Array(repeating: Self.firstID, count: 40).joined(separator: " ")),
    ] {
      for size in [DynamicTypeSize.large, .xxxLarge, .accessibility2, .accessibility5] {
        let budget = SessionMentionText.maxChunkCharacters(for: size)
        let chunks = SessionMentionText.chunks(sample, maxCharacters: budget)
        for chunk in chunks {
          let height = UIHostingController(
            rootView: SessionMentionText(text: chunk.text)
              .lineSpacing(UserBubbleFold.lineSpacing)
              .environment(\.dynamicTypeSize, size)
              .environment(\.sessionLinks, context)
          ).sizeThatFits(in: CGSize(width: 200, height: CGFloat.greatestFiniteMagnitude)).height
          #expect(
            height < maxMetalPointsAt3x,
            "\(label) \(size) chunk \(height * 3) px exceeds Metal limit"
          )
        }
      }
    }
  }

  @Test func largeSingleLineOfRepeatedMentionsKeepsEveryMention() {
    let count = 500
    let text = Array(repeating: Self.firstID, count: count).joined(separator: " ")
    let chunks = SessionMentionText.chunks(text)
    #expect(chunks.count > 1)
    #expect(chunks.map(\.text).joined() == text)
    #expect(chunks.flatMap(\.mentions).count == count)
    #expect(SessionMentionText.uniqueIDs(in: chunks) == [Self.firstID])

    let packed = Array(repeating: "@session:\(Self.secondID)", count: count).joined(separator: ".")
    let packedChunks = SessionMentionText.chunks(packed)
    #expect(packedChunks.map(\.text).joined() == packed)
    #expect(packedChunks.flatMap(\.mentions).count == count)
  }

  private static func hasNonBlackPixel(_ image: CGImage) -> Bool {
    let width = min(image.width, 64)
    let height = min(image.height, 64)
    guard width > 0, height > 0 else { return false }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    guard let ctx = CGContext(
      data: &bytes,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return false }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    for i in stride(from: 0, to: bytes.count, by: 4) {
      if bytes[i] > 16 || bytes[i + 1] > 16 || bytes[i + 2] > 16 {
        return true
      }
    }
    return false
  }
}
