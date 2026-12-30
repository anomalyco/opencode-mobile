import Foundation

/// Text quoted from the transcript, matching desktop's `metadata.comments`
/// `{"type": "quote"}` entry.
nonisolated struct OpenCodeQuote: Equatable, Hashable, Codable, Sendable {
  var text: String
  var comment: String? = nil
}

/// A quote staged in the composer before sending.
nonisolated struct ComposerQuote: Equatable, Hashable, Codable, Identifiable, Sendable {
  var id: String
  var text: String
  var comment: String? = nil

  var quote: OpenCodeQuote {
    OpenCodeQuote(text: text, comment: comment)
  }

  static func cleaned(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// Task-local quotes folded into `OpenCodeClient.promptBody` alongside `PromptPageContext`.
nonisolated enum PromptQuotes {
  @TaskLocal static var current: [OpenCodeQuote] = []
}

nonisolated extension OpenCodePromptPresentation {
  static func quoteBlock(_ quote: OpenCodeQuote) -> String {
    let lines = quote.text.components(separatedBy: "\n").map { "> \($0)" }.joined(separator: "\n")
    let block = "The user quoted the following from earlier in the conversation:\n\(lines)"
    guard let comment = quote.comment?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else {
      return block
    }
    return "\(block)\n\nThe user made the following comment regarding this quote: \(comment)"
  }

  /// Reads `{"type": "quote"}` entries from `metadata.comments`, skipping malformed ones.
  static func quotes(in metadata: [String: OpenCodeJSONValue]?) -> [OpenCodeQuote] {
    guard case let .array(items)? = metadata?["comments"] else { return [] }
    var result: [OpenCodeQuote] = []
    for item in items {
      guard let object = item.object,
            object["type"]?.string == "quote",
            let text = object["text"]?.string else { continue }
      let comment = object["comment"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
      result.append(OpenCodeQuote(text: text, comment: comment))
    }
    return result
  }
}
