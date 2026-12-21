import Foundation
import Testing
@testable import OpenCode

@MainActor
struct ObviousAuditFollowupTests {
  // MARK: - C018: legacy IPv4 literals rejected by LinkPreviewPolicy

  @Test func legacyIPv4LiteralsAreNotPreviewable() throws {
    let rejected = [
      "http://0x7f.0.0.1/",
      "http://0177.0.0.1/",
      "http://127.1/",
      "http://0x7f000001/",
      "http://2130706433/",
      "http://127.0.0.1./",
      "https://0x7f.0.0.1./path",
    ]
    for raw in rejected {
      let url = try #require(URL(string: raw), "\(raw)")
      #expect(!LinkPreviewPolicy.isPreviewable(url), "\(raw)")
      #expect(LinkPreviewTarget(url) == nil, "\(raw)")
    }

    let allowed = [
      "https://example.com/",
      "https://1.example.com/",
      "https://0xfoo.example.com/",
    ]
    for raw in allowed {
      let url = try #require(URL(string: raw), "\(raw)")
      #expect(LinkPreviewPolicy.isPreviewable(url), "\(raw)")
      #expect(LinkPreviewTarget(url) != nil, "\(raw)")
    }
  }

  // MARK: - C015: transient @Observable floating-call classes declare nonisolated deinit

  @Test func floatingCallObservableClassesDeclareNonisolatedDeinit() throws {
    _ = FloatingCallWindowContent()
    _ = FloatingCallFloatMotion()
    _ = FloatingCallConnectMotion()

    let root = try resolveRepoRoot()
    let targets: [(file: String, declaration: String)] = [
      ("OpenCode/Voice/FloatingCallWindow.swift", "final class FloatingCallWindowContent {"),
      ("OpenCode/Voice/FloatingCallFloat.swift", "final class FloatingCallFloatMotion {"),
      ("OpenCode/Voice/FloatingCallStages.swift", "final class FloatingCallConnectMotion {"),
    ]
    for (file, declaration) in targets {
      let source = try String(contentsOf: root.appending(path: file), encoding: .utf8)
      let start = try #require(source.range(of: declaration), Comment(rawValue: file))
      let head = source[start.upperBound...].prefix(120)
      #expect(head.contains("nonisolated deinit {}"), "\(file): \(declaration)")
    }
  }

  // MARK: - C161: anonymous feedback footer discloses sent and omitted fields

  @Test func anonymousFeedbackFooterMatchesPayloadFields() throws {
    let root = try resolveRepoRoot()
    let source = try String(
      contentsOf: root.appending(path: "OpenCode/Settings/Feedback/FeedbackView.swift"),
      encoding: .utf8
    )
    let start = try #require(source.range(of: "Text(form.draft.isAnonymous"))
    let end = try #require(
      source.range(of: ".accessibilityIdentifier(\"feedback-email-footer\")", range: start.upperBound..<source.endIndex)
    )
    let snippet = String(source[start.upperBound..<end.lowerBound])
    let firstQuote = try #require(snippet.firstIndex(of: "\""))
    let secondQuote = try #require(snippet[snippet.index(after: firstQuote)...].firstIndex(of: "\""))
    let footer = String(snippet[snippet.index(after: firstQuote)..<secondQuote])

    #expect(!footer.contains("'"), "Use curly apostrophes")
    for expected in [
      "category", "subject", "message", "images",
      "app version", "build", "commit", "when available",
      "iOS version", "device model", "locale",
      "screen", "AI model", "agent",
      "email", "install ID", "server’s name", "metadata", "identifying details",
    ] {
      #expect(footer.contains(expected), "Missing \(expected) in anonymous footer")
    }
  }

  // MARK: - C076: ServerConnectionPill omits redundant gesture prefix in hint

  @Test func serverConnectionPillHintOmitsDoubleTapPrefix() throws {
    let root = try resolveRepoRoot()
    let source = try String(
      contentsOf: root.appending(path: "OpenCode/Session/ServerConnectionPill.swift"),
      encoding: .utf8
    )
    #expect(!source.contains("Double-tap to"))
    #expect(source.contains(".accessibilityHint(notice.action ?? \"\")"))
    #expect(ServerConnectionNotice(kind: .reconnecting, serverName: "Mac").action == nil)
    #expect(ServerConnectionNotice(kind: .failed, serverName: "Mac").action == "Try Again")
    #expect(ServerConnectionNotice(kind: .signInFailed, serverName: "Mac").action == "Pair Again")
  }
}
