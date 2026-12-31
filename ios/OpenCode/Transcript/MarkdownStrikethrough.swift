import Foundation

/// Inline Markdown where only `~~text~~` strikes through, as on desktop.
/// Foundation's parser also pairs single tildes, so `3~5 or 30~60%` lost its
/// tildes and came out struck through.
nonisolated enum MarkdownStrikethrough {
  static func parse(_ source: String) -> AttributedString {
    guard var parsed = foundation(source) else { return AttributedString(source) }
    guard strikes(parsed), let tildes = Tildes(source, parsed: parsed) else { return parsed }
    let expected = targets(parsed)
    for mask in tildes.masks(parsed) {
      guard let masked = foundation(mask.source),
            let restored = mask.restore(masked),
            targets(restored) == expected
      else { continue }
      return restored
    }
    // No reading keeps the links intact. Without a `~~` nothing may strike.
    if !tildes.hasPair {
      let ranges = parsed.runs.compactMap { run in
        run.inlinePresentationIntent?.contains(.strikethrough) == true ? run.range : nil
      }
      for range in ranges {
        let rest = (parsed[range].inlinePresentationIntent ?? []).subtracting(.strikethrough)
        parsed[range].inlinePresentationIntent = rest.isEmpty ? nil : rest
      }
    }
    return parsed
  }

  private static func foundation(_ source: String) -> AttributedString? {
    try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
  }

  private static func strikes(_ text: AttributedString) -> Bool {
    text.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true }
  }

  /// Where links and then images point, in order. Styled runs of one link
  /// count once; separate links stay separate even when they share a target.
  private static func targets(_ text: AttributedString) -> [[String]] {
    [
      text.runs[\.link].compactMap { $0.0?.absoluteString },
      text.runs[\.imageURL].compactMap { $0.0?.absoluteString },
    ]
  }
  private static func string(_ scalars: some Sequence<Unicode.Scalar>) -> String {
    String(String.UnicodeScalarView(scalars))
  }

  /// Stands in for a single `~` while Foundation parses.
  private struct StandIn {
    /// Rare punctuation (Unicode category `Po`), which emphasis reads like `~`
    /// and no markup does.
    private static let candidates: [Unicode.Scalar] = ["\u{2056}", "\u{2058}", "\u{2059}", "\u{2E2E}"]

    let scalar: Unicode.Scalar
    /// How a URL spells it.
    let encoded: String

    private init(_ scalar: Unicode.Scalar) {
      self.scalar = scalar
      encoded = String(scalar).utf8.map { "%" + String($0, radix: 16, uppercase: true) }.joined()
    }

    /// The first candidate that neither the source nor what it renders holds.
    static func unused(in source: String, parsed: AttributedString) -> StandIn? {
      var seen = [source, string(parsed.unicodeScalars)]
      for run in parsed.runs {
        seen += [run.link?.absoluteString, run.imageURL?.absoluteString, run.alternateDescription].compactMap { $0 }
      }
      let all = seen.joined(separator: " ").uppercased()
      return candidates.map(StandIn.init).first { !all.unicodeScalars.contains($0.scalar) && !all.contains($0.encoded) }
    }

    func restore(_ text: String) -> String {
      string(text.unicodeScalars.map { $0 == scalar ? "~" : $0 })
    }

    func restore(_ url: URL) -> URL? {
      let text = url.absoluteString
      guard text.contains(encoded) else { return url }
      return URL(string: text.replacingOccurrences(of: encoded, with: "~"))
    }

    /// Every attribute inline Markdown fills from the source: link and image
    /// targets and their titles.
    func restore(_ attributes: AttributeContainer) -> AttributeContainer? {
      var restored = attributes
      if let link = attributes.link {
        guard let url = restore(link) else { return nil }
        restored.link = url
      }
      if let image = attributes.imageURL {
        guard let url = restore(image) else { return nil }
        restored.imageURL = url
      }
      if let title = attributes.alternateDescription { restored.alternateDescription = restore(title) }
      return restored
    }
  }

  /// A bare URL Foundation linked, lifted out while single tildes are masked:
  /// only a real `~` may open a `www.` link or end a bare URL.
  private struct Autolink {
    var range: Range<Int>
    var text: String
    var url: URL
  }

  /// The source with single tildes masked, and what it takes to undo that.
  private struct Mask {
    var source: String
    var standIn: StandIn
    var lifted: [(placeholder: String, link: Autolink)]

    func restore(_ masked: AttributedString) -> AttributedString? {
      var result = AttributedString()
      for run in masked.runs {
        guard let attributes = standIn.restore(run.attributes) else { return nil }
        result.append(AttributedString(standIn.restore(string(masked[run.range].unicodeScalars)), attributes: attributes))
      }
      for (placeholder, link) in lifted {
        guard let range = result.range(of: placeholder) else { return nil }
        var attributes = result[range].runs.first?.attributes ?? AttributeContainer()
        attributes.link = link.url
        result.replaceSubrange(range, with: AttributedString(link.text, attributes: attributes))
      }
      return result
    }
  }

  private struct Tildes {
    let scalars: [Unicode.Scalar]
    let standIn: StandIn
    var singles: Set<Int> = []
    var hasPair = false
    /// Code spans and link destinations, where no bare URL links.
    var opaque: [Range<Int>] = []

    /// Nil when single tildes can't have struck anything.
    init?(_ source: String, parsed: AttributedString) {
      scalars = Array(source.unicodeScalars)
      var index = 0
      while index < scalars.count {
        switch scalars[index] {
        case "\\":
          index += 2
        case "~":
          let end = Self.runEnd(of: "~", in: scalars, from: index)
          if end - index == 1 { singles.insert(index) }
          if end - index == 2 { hasPair = true }
          index = end
        case "`":
          let end = Self.runEnd(of: "`", in: scalars, from: index)
          if let close = Self.closingBackticks(end - index, in: scalars, from: end) {
            opaque.append(index..<close)
            index = close
          } else {
            index = end
          }
        case "]" where index + 1 < scalars.count && scalars[index + 1] == "(":
          if let end = Self.destinationEnd(in: scalars, from: index + 2) {
            opaque.append(index..<end)
            index = end
          } else {
            index += 2
          }        default:
          index += 1
        }
      }
      guard singles.count >= 2, let standIn = StandIn.unused(in: source, parsed: parsed) else { return nil }
      self.standIn = standIn
    }

    /// The readings to try: bare URLs beside a tilde lifted out, then none.
    func masks(_ parsed: AttributedString) -> [Mask] {
      let links = autolinks(in: parsed)
      return links.isEmpty ? [mask(lifting: [])] : [mask(lifting: links), mask(lifting: [])]
    }

    private func mask(lifting links: [Autolink]) -> Mask {
      var prefix = "zqxtilde"
      let text = string(scalars)
      while text.contains(prefix) { prefix += "q" }
      var masked = String.UnicodeScalarView()
      var lifted: [(placeholder: String, link: Autolink)] = []
      var index = 0
      while index < scalars.count {
        if lifted.count < links.count, links[lifted.count].range.lowerBound == index {
          let link = links[lifted.count]
          let placeholder = "\(prefix)\(lifted.count)zqx"
          masked.append(contentsOf: placeholder.unicodeScalars)
          lifted.append((placeholder, link))
          index = link.range.upperBound
        } else {
          masked.append(singles.contains(index) ? standIn.scalar : scalars[index])
          index += 1
        }
      }
      return Mask(source: String(masked), standIn: standIn, lifted: lifted)
    }

    /// The bare `http`, `https`, `ftp` and `www.` links in `parsed` beside a
    /// single tilde, found in the source in order.
    ///
    /// Each link takes one place in the source that spells its text, passing
    /// over as many as `parsed` shows since the link before. So an explicit
    /// link, an image or plain text that repeats a URL can't shift the rest.
    private func autolinks(in parsed: AttributedString) -> [Autolink] {
      guard parsed.runs.contains(where: { $0.link != nil }) else { return [] }
      var shown: [Unicode.Scalar] = []
      for run in parsed.runs {
        let scalars = parsed[run.range].unicodeScalars
        // Code is opaque in the source, so it doesn't count here either.
        if run.inlinePresentationIntent?.contains(.code) == true {
          shown += repeatElement(" ", count: scalars.count)
        } else {
          shown += scalars
        }
      }
      var found: [Autolink] = []
      var cursor = 0
      var passed = 0
      var offset = 0
      for (url, range) in parsed.runs[\.link] {
        let start = offset
        offset += parsed[range].unicodeScalars.count
        guard let url else { continue }
        let needle = Array(shown[start..<offset])
        let text = string(needle)
        let lower = text.lowercased()
        guard text.hasPrefix("www.") || ["http://", "https://", "ftp://"].contains(where: lower.hasPrefix) else { continue }
        var skip = 0
        var at = passed
        while let earlier = Self.find(needle, in: shown, from: at, to: start) {
          skip += 1
          at = earlier.upperBound
        }
        var from = cursor
        while let span = Self.find(needle, in: scalars, from: from, to: scalars.count) {
          if opaque.contains(where: { $0.contains(span.lowerBound) }) {
            from = span.lowerBound + 1
            continue
          }
          from = span.upperBound
          if skip > 0 { skip -= 1; continue }
          cursor = span.upperBound
          passed = offset
          let link = Autolink(range: span, text: text, url: url)
          if isBare(span), touchesTilde(link), Self.pointsToItself(text, url) { found.append(link) }
          break
        }
      }
      return found
    }

    private static func find(
      _ needle: [Unicode.Scalar], in haystack: [Unicode.Scalar], from start: Int, to end: Int
    ) -> Range<Int>? {
      var index = start
      while index + needle.count <= end {
        let span = index..<(index + needle.count)
        if haystack[index] == needle[0], haystack[span].elementsEqual(needle) { return span }
        index += 1
      }
      return nil
    }

    /// Whether `url` is where `text` points as a bare link: itself, or
    /// `http://` before a `www.` address. Foundation encodes what a URL can't
    /// hold, so it is asked when the spellings differ.
    private static func pointsToItself(_ text: String, _ url: URL) -> Bool {
      let target = url.absoluteString
      if target == (text.hasPrefix("www.") ? "http://" + text : text) { return true }
      guard let alone = foundation(text), let (link, range) = alone.runs[\.link].first,
            range == alone.startIndex..<alone.endIndex,
            alone.unicodeScalars.elementsEqual(text.unicodeScalars)
      else { return false }
      return link?.absoluteString == target
    }

    /// Neither an `<angle>` autolink nor the label of a `[label](url)` link.
    private func isBare(_ span: Range<Int>) -> Bool {
      let before = span.lowerBound > 0 ? scalars[span.lowerBound - 1] : nil
      let after = span.upperBound < scalars.count ? scalars[span.upperBound] : nil
      if before == "<", after == ">" { return false }
      return !(before == "[" && after == "]" && opaque.contains { $0.lowerBound == span.upperBound })
    }
    /// Whether a single tilde sits just before the link, inside it, or in the
    /// punctuation trailing it.
    private func touchesTilde(_ link: Autolink) -> Bool {
      var end = link.range.upperBound
      while end < scalars.count, !scalars[end].properties.isWhitespace { end += 1 }
      return ((link.range.lowerBound - 1)..<end).contains(where: singles.contains)
    }

    private static func runEnd(of mark: Unicode.Scalar, in scalars: [Unicode.Scalar], from start: Int) -> Int {
      var end = start
      while end < scalars.count, scalars[end] == mark { end += 1 }
      return end
    }

    /// The end of the backtick run closing a code span opened by `count`.
    private static func closingBackticks(_ count: Int, in scalars: [Unicode.Scalar], from start: Int) -> Int? {
      var index = start
      while index < scalars.count {
        guard scalars[index] == "`" else { index += 1; continue }
        let end = runEnd(of: "`", in: scalars, from: index)
        if end - index == count { return end }
        index = end
      }
      return nil
    }

    /// The end of the link destination opening at `start`, or nil when no `)`
    /// closes it.
    private static func destinationEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int? {
      var depth = 0
      var index = start
      while index < scalars.count {
        switch scalars[index] {
        case "\\": index += 1
        case "(": depth += 1
        case ")":
          if depth == 0 { return index + 1 }
          depth -= 1
        default: break
        }
        index += 1
      }
      return nil
    }
  }
}
