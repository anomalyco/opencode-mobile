import Foundation

/// ASCII markers read straight from UTF-8, without copying the line.
nonisolated extension OpenCodeMarkdownBlock {
  /// The task box `text` opens with, followed by a space; `[X]` reads as `[x]`.
  static func taskMarker(prefixing text: String) -> String? {
    var bytes = text.utf8.makeIterator()
    guard bytes.next() == UInt8(ascii: "["), let mark = bytes.next(),
          bytes.next() == UInt8(ascii: "]"), bytes.next() == UInt8(ascii: " ")
    else { return nil }
    let box: String
    switch mark {
    case UInt8(ascii: " "): box = openTask
    case UInt8(ascii: "~"): box = activeTask
    case UInt8(ascii: "x"), UInt8(ascii: "X"): box = doneTask
    default: return nil
    }
    // A combining mark after the space makes it another Character.
    if let next = bytes.next(), next >= 0x80, text.dropFirst(3).first != " " { return nil }
    return box
  }

  /// Three or more of the same `-`, `*` or `_`, optionally spaced.
  static func isThematicBreak(_ line: String) -> Bool {
    guard let mark = line.utf8.first,
          mark == UInt8(ascii: "-") || mark == UInt8(ascii: "*") || mark == UInt8(ascii: "_")
    else { return false }
    var count = 0
    for byte in line.utf8 where byte != UInt8(ascii: " ") && byte != UInt8(ascii: "\t") {
      guard byte == mark else { return false }
      count += 1
    }
    return count >= 3
  }
}
