import Foundation
import Testing
import UIKit
@testable import OpenCode

@Suite struct ServerAndCoreSafetyTests {
  // MARK: - OpenCodeToolBounds UTF-8 vs Character bounds

  @Test func boundedUTF8RespectsByteBudgetWithoutSplittingScalarsOrGraphemes() {
    let marker = "\n… output truncated"
    #expect("".boundedUTF8(to: 0) == "")
    #expect("".boundedUTF8(to: -5) == "")
    #expect("abc".boundedUTF8(to: 0) == marker)
    #expect("abc".boundedUTF8(to: -1) == marker)
    #expect("abc".boundedUTF8(to: 3) == "abc")
    #expect("abcd".boundedUTF8(to: 3) == "abc" + marker)

    // 3-byte CJK: 10 bytes fits 3 characters (9 bytes), not a split 4th.
    #expect("漢字漢字".boundedUTF8(to: 10) == "漢字漢" + marker)
    #expect("漢字".boundedUTF8(to: 2) == marker)

    // 4-byte emoji and multi-scalar ZWJ grapheme cluster stay intact.
    #expect("a😀b".boundedUTF8(to: 4) == "a" + marker)
    #expect("a😀b".boundedUTF8(to: 5) == "a😀" + marker)
    #expect("x👨‍👩‍👧‍👦y".boundedUTF8(to: 12) == "x" + marker)
    #expect("x👨‍👩‍👧‍👦y".boundedUTF8(to: 26) == "x👨‍👩‍👧‍👦" + marker)

    // Character-counted `bounded(to:)` keeps its contract and guards negative limits.
    #expect("ééé".bounded(to: 3) == "ééé")
    #expect("".bounded(to: -1) == "")
    #expect("a".bounded(to: -1) == marker)
    #expect(OpenCodeJSONValue.string("a").needsBounding(stringLimit: -1, collectionLimit: 10))
    #expect(!OpenCodeJSONValue.string("").needsBounding(stringLimit: -1, collectionLimit: 10))
  }

  @Test func toolBoundsOutputEnforcesUTF8BudgetForEmojiAndCJK() {
    let marker = "\n… output truncated"

    // Single chunk of 4-byte emoji exceeding 20,000 UTF-8 bytes despite count < 20,000.
    let singleEmoji = OpenCodeToolBounds.output([String(repeating: "😀", count: 6_000)])
    #expect(singleEmoji.count == 1)
    #expect(singleEmoji[0] == String(repeating: "😀", count: 5_000) + marker)
    #expect(singleEmoji[0].utf8.count == OpenCodeToolBounds.totalOutputLimit + marker.utf8.count)

    // Multi-chunk ASCII + 3-byte CJK must honor the remaining byte budget (not char count).
    let ascii = String(repeating: "a", count: 10_000)
    let cjk = String(repeating: "漢", count: 5_000)
    let multi = OpenCodeToolBounds.output([ascii, cjk, "dropped"])
    #expect(multi.count == 2)
    #expect(multi[0] == ascii)
    #expect(multi[1] == String(repeating: "漢", count: 3_333) + marker)
    let payloadBytes = multi[0].utf8.count + (multi[1].utf8.count - marker.utf8.count)
    #expect(payloadBytes == 19_999)
    #expect(payloadBytes <= OpenCodeToolBounds.totalOutputLimit)

    // Exact `limit + marker.utf8.count` ASCII input is still marked truncated.
    let exactCollision = String(repeating: "a", count: OpenCodeToolBounds.totalOutputLimit + marker.utf8.count)
    #expect(OpenCodeToolBounds.output([exactCollision]) == [String(repeating: "a", count: OpenCodeToolBounds.totalOutputLimit) + marker])
  }

  @Test func toolBoundsMetadataEnforcesUTF8BudgetForEmoji() {
    let marker = "\n… output truncated"
    let metadata: [String: OpenCodeJSONValue] = [
      "a": .string(String(repeating: "😀", count: 10_000)),
      "b": .string(String(repeating: "😀", count: 10_000)),
      "title": .string("kept"),
    ]
    let bounded = OpenCodeToolBounds.metadata(metadata)
    #expect(bounded["title"] == .string("kept"))
    #expect(bounded["a"] == .string(String(repeating: "😀", count: 5_000) + marker))
    // Remaining after "a" key (1) + clamped 20_000 bytes - "b" key (1) = 12_766 bytes -> 3_191 emoji (12_764 bytes).
    #expect(bounded["b"] == .string(String(repeating: "😀", count: 3_191) + marker))
  }

  @Test func toolBoundsMetadataDropsOversizedKeysAtTopAndNestedLevels() {
    let limit = OpenCodeToolBounds.metadataByteLimit

    // Keys exceeding the full budget (ASCII and multi-byte UTF-8) are skipped
    // without draining the budget for later keys.
    let hugeASCIIKey = String(repeating: "a", count: limit + 1)
    let hugeUTF8Key = "m" + String(repeating: "😀", count: 8_192) // 1 + 32_768 = 32_769 UTF-8 bytes
    let fullBudgetBounded = OpenCodeToolBounds.metadata([
      hugeASCIIKey: .string("drop"),
      hugeUTF8Key: .string("drop"),
      "title": .string("kept"),
      "z": .string(String(repeating: "x", count: 20_000)),
      "zz": .string(String(repeating: "y", count: 12_765)),
    ])
    #expect(fullBudgetBounded[hugeASCIIKey] == nil)
    #expect(fullBudgetBounded[hugeUTF8Key] == nil)
    #expect(fullBudgetBounded["title"] == .string("kept"))
    #expect(fullBudgetBounded["z"] == .string(String(repeating: "x", count: 20_000)))
    #expect(fullBudgetBounded["zz"] == .string(String(repeating: "y", count: 12_765)))

    // Top-level keys exceeding remaining budget are skipped; exact-fit and smaller keys remain.
    // "a" (1 + 20_000) + "b" (1 + 12_760) = 32_762 -> 6 bytes remaining.
    let topLevelBounded = OpenCodeToolBounds.metadata([
      "a": .string(String(repeating: "x", count: 20_000)),
      "b": .string(String(repeating: "y", count: 12_760)),
      "c_too_big": .string("drop"), // 9 > 6
      "d123456": .string("drop"), // 7 > 6
      "e": .string("ok"), // 1 + 2 = 3 -> 3 remaining
      "fgh": .string(""), // 3 + 0 = 3 -> exact fit, 0 remaining
      "i": .string("drop"), // 0 remaining
    ])
    #expect(topLevelBounded["c_too_big"] == nil)
    #expect(topLevelBounded["d123456"] == nil)
    #expect(topLevelBounded["e"] == .string("ok"))
    #expect(topLevelBounded["fgh"] == .string(""))
    #expect(topLevelBounded["i"] == nil)

    // Nested keys exceeding remaining budget are skipped while preserving budget
    // for smaller nested entries and subsequent top-level siblings.
    // "a" (20_001) + "b" (12_751) + "c" key (1) = 32_753 -> 15 bytes remaining.
    let hugeNestedKey = "b_huge_" + String(repeating: "😀", count: 10_000)
    let nestedBounded = OpenCodeToolBounds.metadata([
      "a": .string(String(repeating: "x", count: 20_000)),
      "b": .string(String(repeating: "y", count: 12_750)),
      "c": .object([
        "aa_oversized_key": .string("drop"), // 16 > 15
        hugeNestedKey: .string("drop"), // 40_007 > 15
        "k": .string("val"), // 1 + 3 = 4 -> 11 remaining
        "mmmmmm": .string("12"), // 6 + 2 = 8 -> 3 remaining
        "zzzz": .string("drop"), // 4 > 3
      ]),
      "d": .string("99"), // 1 + 2 = 3 -> 0 remaining
      "e": .string("drop"), // 0 remaining
    ])
    #expect(nestedBounded["c"] == .object([
      "k": .string("val"),
      "mmmmmm": .string("12"),
    ]))
    #expect(nestedBounded["d"] == .string("99"))
    #expect(nestedBounded["e"] == nil)

    // Nested key alone at metadataByteLimit leaves an empty object once its parent key consumes 1 byte,
    // and an essential key's nested object respects its dedicated textLimit budget.
    let exactLimitKey = String(repeating: "k", count: limit)
    let essentialHugeKey = String(repeating: "k", count: OpenCodeToolBounds.textLimit + 1)
    let edgeNested = OpenCodeToolBounds.metadata([
      "n": .object([exactLimitKey: .string("drop")]),
      "title": .object([essentialHugeKey: .string("drop"), "ok": .string("yes")]),
    ])
    #expect(edgeNested["n"] == .object([:]))
    #expect(edgeNested["title"] == .object(["ok": .string("yes")]))
  }

  // MARK: - SceneWindow.isFront fallback when ActiveScene.current is nil

  @MainActor @Test func unattachedOrSingleSceneWindowRemainsFront() {
    #expect(SceneWindow().isFront)
    let connected = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    if ActiveScene.current == nil, connected.count == 1 {
      let window = SceneWindow()
      window.scene = connected[0]
      #expect(window.isFront)
    }
  }

  @Test func fallbackIsFrontPicksSingleDeterministicActiveScene() {
    typealias Candidate = SceneWindow.SceneCandidate

    let activeA = Candidate(id: "scene-a", isForegroundActive: true, hasKeyWindow: false)
    let activeB = Candidate(id: "scene-b", isForegroundActive: true, hasKeyWindow: false)
    let keyA = Candidate(id: "scene-a", isForegroundActive: true, hasKeyWindow: true)
    let keyB = Candidate(id: "scene-b", isForegroundActive: true, hasKeyWindow: true)
    let inactiveKeyA = Candidate(id: "scene-a", isForegroundActive: false, hasKeyWindow: true)

    // Single-window devices or <= 1 connected scene preserve `true`.
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-b", supportsMultipleScenes: false, candidates: [activeA, activeB]))
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: []))
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [inactiveKeyA]))

    // Multiple active scenes with no key window: lowest persistentIdentifier wins regardless of order.
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [activeB, activeA]))
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-b", supportsMultipleScenes: true, candidates: [activeB, activeA]))

    // Prefers the active scene holding a key window.
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [activeA, keyB]))
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-b", supportsMultipleScenes: true, candidates: [activeA, keyB]))

    // Both active scenes hold a key window (iPad Split View): still picks only the lowest id.
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [keyB, keyA]))
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-b", supportsMultipleScenes: true, candidates: [keyB, keyA]))

    // Ignores inactive scenes even when they report a key window.
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [inactiveKeyA, activeB]))
    #expect(SceneWindow.fallbackIsFront(sceneID: "scene-b", supportsMultipleScenes: true, candidates: [inactiveKeyA, activeB]))

    // No foreground-active scenes or a disconnected scene id return false.
    let inactiveB = Candidate(id: "scene-b", isForegroundActive: false, hasKeyWindow: false)
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-a", supportsMultipleScenes: true, candidates: [inactiveKeyA, inactiveB]))
    #expect(!SceneWindow.fallbackIsFront(sceneID: "scene-0", supportsMultipleScenes: true, candidates: [activeA, activeB]))
  }
}
