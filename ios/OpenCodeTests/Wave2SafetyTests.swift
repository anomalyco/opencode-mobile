import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct Wave2SafetyTests {
  // MARK: - ShareSender.retryAfter (s11-01)

  private func retryResponse(_ header: String?) throws -> HTTPURLResponse {
    let url = try #require(URL(string: "https://example.com/api/session/ses_1/prompt"))
    let headers = header.map { ["Retry-After": $0] }
    return try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers))
  }

  @Test func shareSenderRetryAfterRejectsNonFiniteAndClampsHugeValues() throws {
    #expect(ShareSender.retryAfter(try retryResponse(nil)) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("inf")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("+inf")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("infinity")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("-inf")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("nan")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("-1")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("not-a-number")) == nil)
    #expect(ShareSender.retryAfter(try retryResponse("0")) == .milliseconds(0))
    #expect(ShareSender.retryAfter(try retryResponse(" 2.5 ")) == .milliseconds(2_500))
    let cap = Duration.milliseconds(Int64(ShareSender.maximumRetryAfter * 1000))
    #expect(ShareSender.retryAfter(try retryResponse("86400")) == cap)
    #expect(ShareSender.retryAfter(try retryResponse("1e19")) == cap)
    #expect(ShareSender.retryAfter(try retryResponse("1e308")) == cap)
  }

  @Test func shareSenderGivesUpOnHugeFiniteRetryAfterWithoutSleeping() async throws {
    let response = try retryResponse("1e308")
    let server = OpenCodeServer(url: "https://example.com", username: "", password: "")
    let slept = LockIsolated(false)
    var sender = ShareSender(server: server) { _, _ in (Data(), response) }
    sender.sleep = { _ in slept.setValue(true) }
    await #expect(throws: ShareSendFailure.unreachable) {
      _ = try await sender.send(.init(target: .session(id: "ses_1", directory: nil), messageID: "msg_1", text: "Hi"))
    }
    #expect(!slept.value)
  }

  // MARK: - ServerPath edge cases (s9-01)

  @Test func serverPathEdgeCasesDoNotTrap() {
    #expect(ServerPath.isWindows("C:"))
    #expect(ServerPath.parent(of: "C:") == nil)
    #expect(ServerPath.name(of: "C:") == "C:")
    #expect(ServerPath.resolve("a", against: "C:") == #"C:\a"#)
    #expect(ServerPath.parent(of: #"C:\"#) == nil)
    #expect(ServerPath.parent(of: "C://") == nil)
    #expect(ServerPath.parent(of: #"\\"#) == nil)
    #expect(ServerPath.parent(of: "") == nil)
  }

  // MARK: - VoiceWorkClient.replyAfterPrompt (s9-02)

  private func assistant(_ id: String, _ text: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: text))
  }

  @Test func replyAfterPromptStopsAtLaterImageOrFilePrompt() {
    let withImage: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_1", text: "First"),
      assistant("a1-text-0", "First answer"),
      .userImages(id: "msg_2-images", images: [.init(id: "img_1", data: Data([1, 2]))]),
      assistant("a2-text-0", "Image answer"),
    ]
    #expect(VoiceWorkClient.replyAfterPrompt(in: withImage, afterPromptID: "msg_1") == "First answer")

    let withFile: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_1", text: "First"),
      assistant("a1-text-0", "First answer"),
      .userFiles(id: "msg_2-files", files: [.init(id: "f1", name: "a.txt", mime: "text/plain", path: "/a.txt")]),
      assistant("a2-text-0", "File answer"),
    ]
    #expect(VoiceWorkClient.replyAfterPrompt(in: withFile, afterPromptID: "msg_1") == "First answer")

    // An image prompt steered in before any assistant text still shares the run's reply.
    let steered: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_1", text: "First"),
      .userImages(id: "msg_2-images", images: [.init(id: "img_1", data: Data([1, 2]))]),
      assistant("a1-text-0", "Combined answer"),
    ]
    #expect(VoiceWorkClient.replyAfterPrompt(in: steered, afterPromptID: "msg_1") == "Combined answer")
  }

  // MARK: - VoiceTranscriptTail.lines (s9-03)

  @Test func transcriptTailPreservesNewestUserLineWhenAssistantLineIsOversized() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "check the failing test", id: "u1")
    tail.record(.assistant, String(repeating: "a", count: VoiceTranscriptTail.maxCharacters + 500) + "END")
    let lines = tail.lines
    #expect(lines.count == 2)
    #expect(lines[0] == "user: check the failing test")
    #expect(lines[1].hasPrefix("assistant: …"))
    #expect(lines[1].hasSuffix("END"))
    #expect(lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)
  }

  @Test func transcriptTailPreservesNewestUserLineWhenBothLinesExceedBudget() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, String(repeating: "u", count: VoiceTranscriptTail.maxCharacters) + "USER", id: "u1")
    tail.record(.assistant, String(repeating: "a", count: VoiceTranscriptTail.maxCharacters) + "ASST")
    let lines = tail.lines
    #expect(lines.count == 2)
    #expect(lines[0].hasPrefix("user: …") && lines[0].hasSuffix("USER"))
    #expect(lines[1].hasPrefix("assistant: …") && lines[1].hasSuffix("ASST"))
    #expect(lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)
  }

  @Test func transcriptTailPreservesNewestUserLineAcrossManyAssistantLines() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "keep me", id: "u1")
    for index in 0..<(VoiceTranscriptTail.maxLines + 3) {
      tail.record(.assistant, "reply \(index)")
    }
    let lines = tail.lines
    #expect(lines.count == VoiceTranscriptTail.maxLines)
    #expect(lines.first == "user: keep me")
    #expect(lines.last == "assistant: reply \(VoiceTranscriptTail.maxLines + 2)")
    #expect(lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)
  }

  @Test func transcriptTailPreservesNewestPairAfterAcceptingOversizedAssistantLine() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "earlier ask", id: "u0")
    tail.record(.user, "check the failing test", id: "u1")
    tail.record(.assistant, String(repeating: "a", count: 2_197) + "END")
    tail.accept(tail.capture())

    let lines = tail.lines
    #expect(lines.count == 2)
    #expect(lines[0] == "user: check the failing test")
    #expect(lines[1].hasPrefix("assistant: …"))
    #expect(lines[1].hasSuffix("END"))
    #expect(lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)
    #expect(tail.capture().lines.isEmpty)
    #expect(tail.record(.user, "late revision", id: "u0") == .outsideTail)

    // Once newer user turns arrive, the oversized assistant reply is evicted instead of crowding them out.
    tail.record(.user, "next", id: "u2")
    tail.accept(tail.capture())
    tail.record(.user, "and also", id: "u3")
    tail.accept(tail.capture())
    #expect(tail.lines == ["user: next", "user: and also"])
  }

  // MARK: - MotionConstants Reduce Motion delay (s9-04)

  @Test func tunableAnimationsDropDelayUnderReduceMotion() {
    let reduced = Motion.reduced.curve().animation
    #expect(Motion.microInSpring.animation(reduceMotion: true, delay: 0.25) == reduced)
    #expect(Motion.microInSpring.animation(reduceMotion: true, delay: Motion.contentDelay) == reduced)
    #expect(Motion.microInSpring.animation(reduceMotion: false, delay: 0.25) == Motion.microInSpring.animation.delay(0.25))
    #expect(Motion.swapInDuration.easeOut(delay: 0.25, reduceMotion: true) == reduced)
    #expect(Motion.swapInDuration.easeOut(delay: Motion.contentDelay, reduceMotion: true) == reduced)
    #expect(Motion.swapInDuration.easeOut(delay: 0.25, reduceMotion: false) == Animation.easeOut(duration: Motion.swapInDuration.value).delay(0.25))
    #expect(Motion.swapInDuration.easeInOut(delay: 0.25, reduceMotion: true) == reduced)
    #expect(Motion.swapInDuration.easeInOut(delay: Motion.contentDelay, reduceMotion: true) == reduced)
    #expect(Motion.swapInDuration.easeInOut(delay: 0.25, reduceMotion: false) == Animation.easeInOut(duration: Motion.swapInDuration.value).delay(0.25))
  }
}
