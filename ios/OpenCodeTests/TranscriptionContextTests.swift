import Testing
@testable import OpenCode

struct TranscriptionContextTests {
  @Test func ordersAndCoalescesContextLines() {
    #expect(buildTranscriptionPrompt(directory: nil, turns: [], draft: "  ", customPrompt: nil) == nil)
    #expect(buildTranscriptionPrompt(
      directory: "  ",
      turns: [TranscriptionTurn(isUser: true, text: " ")],
      draft: " ",
      customPrompt: " "
    ) == nil)

    let items: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "a1", blocks: OpenCodeMarkdownBlock.blocks(from: " First reply ")),
      .userText(id: "u1", text: "Second question"),
      .tool(id: "t1", call: OpenCodeToolCall(
        callID: "t1",
        name: "read",
        status: .completed,
        input: .null,
        output: [],
        error: nil,
        metadata: [:]
      )),
      .assistantMarkdown(id: "a2", blocks: OpenCodeMarkdownBlock.blocks(from: "Third part A")),
      .assistantMarkdown(id: "a3", blocks: OpenCodeMarkdownBlock.blocks(from: "Third part B")),
      .assistantMarkdown(id: "a4", blocks: OpenCodeMarkdownBlock.blocks(from: "   ")),
    ]
    #expect(extractTranscriptionTurns(items) == [
      TranscriptionTurn(isUser: false, text: "First reply"),
      TranscriptionTurn(isUser: true, text: "Second question"),
      TranscriptionTurn(isUser: false, text: "Third part A"),
      TranscriptionTurn(isUser: false, text: "Third part B"),
    ])

    let turns = [
      TranscriptionTurn(isUser: false, text: "First reply"),
      TranscriptionTurn(isUser: true, text: "Second question"),
      TranscriptionTurn(isUser: false, text: "Third part A"),
      TranscriptionTurn(isUser: false, text: "Third part B"),
      TranscriptionTurn(isUser: false, text: "  "),
    ]
    let expected = """
      directory: /repo/demo
      Assistant: First reply
      User: Second question
      Assistant: Third part A
      Third part B
      current draft
      Names
      """
    #expect(buildTranscriptionPrompt(
      directory: "/repo/demo",
      turns: turns,
      draft: " current draft ",
      customPrompt: " Names "
    ) == expected)
  }

  @Test func weightsAndBudgetSnapWords() {
    #expect(transcriptionCharWeight(Unicode.Scalar("a")) == 1)
    #expect(transcriptionCharWeight(Unicode.Scalar(" ")) == 1)
    #expect(transcriptionCharWeight(Unicode.Scalar("中")) == 3)
    #expect(transcriptionTextWeight("😀") == 3)
    #expect(transcriptionTextWeight("a 😀") == 5)

    let cjk = "User: " + String(repeating: "字", count: 1197)
    #expect(buildTranscriptionPrompt(
      directory: nil,
      turns: [TranscriptionTurn(isUser: true, text: String(repeating: "字", count: 2000))],
      draft: "",
      customPrompt: nil
    ) == cjk)

    let words = "prefixword " + String(repeating: "b", count: 4000) + " tailword"
    #expect(buildTranscriptionPrompt(
      directory: nil,
      turns: [TranscriptionTurn(isUser: true, text: words)],
      draft: "",
      customPrompt: nil
    ) == "User: tailword")

    let unbroken = buildTranscriptionPrompt(
      directory: nil,
      turns: [TranscriptionTurn(isUser: true, text: String(repeating: "z", count: 5000))],
      draft: "",
      customPrompt: nil
    )
    #expect(unbroken == "User: " + String(repeating: "z", count: 3592))
    #expect(unbroken.map(transcriptionTextWeight) == transcriptionContextBudget)

    let draft = String(repeating: "d", count: 200)
    let custom = String(repeating: "c", count: 100)
    let remainingAfterReserved = transcriptionContextBudget - (200 + 3) - (100 + 3)
    let expectedCount = (remainingAfterReserved - 8) / 3
    let expectedCjk = "User: " + String(repeating: "字", count: expectedCount) + "\n" + draft + "\n" + custom
    #expect(buildTranscriptionPrompt(
      directory: nil,
      turns: [TranscriptionTurn(isUser: true, text: String(repeating: "字", count: 2000))],
      draft: draft,
      customPrompt: custom
    ) == expectedCjk)
  }
}
