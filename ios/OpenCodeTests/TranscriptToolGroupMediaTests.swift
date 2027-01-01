import Foundation
import Testing
@testable import OpenCode

struct TranscriptToolGroupMediaTests {
  private func image(_ id: String) -> OpenCodeImageAttachment {
    OpenCodeImageAttachment(id: id, data: Data([0x89, 0x50, 0x4E, 0x47]), mime: "image/png")
  }

  private func movie(_ id: String, name: String = "clip.mp4", hash: String? = nil) -> OpenCodeTranscriptFile {
    OpenCodeTranscriptFile(id: id, name: name, mime: "video/mp4", mediaHash: hash)
  }

  private func tool(
    _ id: String,
    images: [OpenCodeImageAttachment] = [],
    movies: [OpenCodeTranscriptFile]? = nil
  ) -> OpenCodeTranscriptItem {
    var call = OpenCodeToolCall.test(callID: id, name: "generate_image", status: .completed)
    call.images = images
    call.movies = movies
    return .tool(id: id, call: call)
  }

  @Test func emitsSiblingMediaRowImmediatelyAfterToolGroup() {
    let t1 = tool("t1", images: [image("img-1")], movies: [movie("m1", name: "a.mp4", hash: "h1")])
    let t2 = tool("t2", images: [image("img-2")], movies: [movie("m2", name: "dup.mp4", hash: "h1"), movie("m3", name: "b.mp4", hash: "h2")])
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "r1", blocks: OpenCodeMarkdownBlock.blocks(from: "Done."))

    let entries = TranscriptEntry.build(from: [t1, t2, reply], isRunning: false)
    #expect(entries.map(\.id) == ["group-t1", "tool-media-t1", "r1", "reply-end-r1"])

    // The tool group owns the raw item IDs; the sibling row owns the rendered media.
    #expect(entries[0].itemIDs == ["t1", "t2"])
    #expect(entries[0].toolImageAttachments.isEmpty)
    #expect(entries[0].toolMovies.isEmpty)
    #expect(entries[1].itemIDs.isEmpty)
    #expect(entries[1].firstItemID == nil)
    #expect(!entries[1].contains(itemID: "t1"))
    #expect(entries[1].toolImageAttachments.map(\.id) == ["img-1", "img-2"])
    #expect(entries[1].toolMovies.map(\.name) == ["a.mp4", "b.mp4"])
    #expect(entries[1].layoutKind == "tool-media")
    #expect(TranscriptEntry.entryID(containing: "t2", in: entries) == "group-t1")

    // Clustered gap sits between the tool group and its media row.
    #expect(entries[0].rowInsets.bottom + entries[1].rowInsets.top == TranscriptMetrics.clustered)
    #expect(entries[1].rowInsets.bottom == TranscriptMetrics.flowHalf)
  }

  @Test func omitsMediaRowWhenToolGroupHasNoMedia() {
    let entries = TranscriptEntry.build(from: [tool("t1"), tool("t2")], isRunning: true)
    #expect(entries.map(\.id) == ["group-t1"])
    #expect(entries[0].rowInsets.bottom == TranscriptMetrics.flowHalf)
  }

  @Test func mediaRowIDDoesNotCollideWithToolGroupStartingWithMediaPrefix() {
    let entries = TranscriptEntry.build(
      from: [
        tool("foo", images: [image("img-1")]),
        .assistantMarkdown(id: "r1", blocks: OpenCodeMarkdownBlock.blocks(from: "Next")),
        tool("media-foo"),
      ],
      isRunning: true
    )
    #expect(entries.map(\.id) == ["group-foo", "tool-media-foo", "r1", "group-media-foo"])
    #expect(Set(entries.map(\.id)).count == entries.count)
  }

  @Test func tailAndAppendedTailItemIncludeToolGroupBehindMediaAndReplyEnd() {
    let t1 = tool("t1", images: [image("img-1")])
    let t2 = tool("t2")
    let before = TranscriptEntry.build(from: [t1], isRunning: true)
    let after = TranscriptEntry.build(from: [t1, t2], isRunning: true)

    #expect(TranscriptEntry.tail(of: after).map(\.id) == ["tool-media-t1", "group-t1"])
    #expect(TranscriptEntry.hasAppendedTailItem(from: before, to: after))
    #expect(!TranscriptEntry.hasAppendedTailItem(from: after, to: after))

    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "r1", blocks: OpenCodeMarkdownBlock.blocks(from: "Here"))
    let finished = TranscriptEntry.build(from: [reply, t1], isRunning: false)
    #expect(finished.map(\.id) == ["r1", "group-t1", "tool-media-t1", "reply-end-r1"])
    #expect(TranscriptEntry.tail(of: finished).map(\.id) == ["reply-end-r1", "tool-media-t1", "group-t1"])
  }

  @Test func mediaRowDoesNotSplitReplySelectionOrCaptureNewMessagesDivider() {
    let r1 = OpenCodeTranscriptItem.assistantMarkdown(id: "r1", blocks: OpenCodeMarkdownBlock.blocks(from: "Before"))
    let t1 = tool("t1", images: [image("img-1")])
    let t2 = tool("t2")
    let r2 = OpenCodeTranscriptItem.assistantMarkdown(id: "r2", blocks: OpenCodeMarkdownBlock.blocks(from: "After"))
    let items = [r1, t1, t2, r2]
    let entries = TranscriptEntry.build(from: items, isRunning: false)

    let selected = TranscriptSelectionDocument.replyRows(containing: "r1", in: entries)
    #expect(selected.map(\.itemID) == ["r1", "r2"])

    // A new item added inside an existing tool group places the divider on r2,
    // never between the tool group and its sibling media row.
    let placement = NewMessagesPlacement.resolve(NewMessagesMark(itemID: "t2", generation: 1), items: items, entries: entries)
    #expect(placement?.entryID == "r2")
  }

  @Test func mediaRowKeepsStableIdentityAcrossPrependAndMerge() {
    let t1 = tool("t1")
    let t2 = tool("t2", images: [image("img-2")])

    // Prepending a member ahead of t2 changes group-t2 -> group-t1 and keeps both stable IDs.
    let previous = TranscriptEntry.build(from: [t2], isRunning: true)
    let grown = TranscriptEntry.build(from: [t1, t2], isRunning: true)
    let prepended = TranscriptRowIdentityPlan.make(
      previousEntries: previous,
      previousQueued: [],
      previousEntryStableIDs: ["group-t2": "stable-group", "tool-media-t2": "stable-media"],
      previousQueuedStableIDs: [:],
      entries: grown,
      queued: []
    )
    #expect(prepended.entryStableIDs["group-t1"] == "stable-group")
    #expect(prepended.entryStableIDs["tool-media-t1"] == "stable-media")

    // An imageless earlier group absorbing a group with media reuses the existing media row.
    let sep = OpenCodeTranscriptItem.info(id: "sep", text: "note")
    let split = TranscriptEntry.build(from: [t1, sep, t2], isRunning: true)
    let merged = TranscriptRowIdentityPlan.make(
      previousEntries: split,
      previousQueued: [],
      previousEntryStableIDs: [
        "group-t1": "s-g1",
        "sep": "s-sep",
        "group-t2": "s-g2",
        "tool-media-t2": "s-m2",
      ],
      previousQueuedStableIDs: [:],
      entries: grown,
      queued: []
    )
    #expect(merged.entryStableIDs["group-t1"] == "s-g1")
    #expect(merged.entryStableIDs["tool-media-t1"] == "s-m2")
  }

  @Test func unrelatedDuplicateMovieHashDoesNotStealSurvivingMediaIdentityOnSplit() {
    let a = tool("a")
    let b = tool("b", images: [image("img-b")], movies: [movie("m-b", name: "demo.mp4", hash: "shared-hash")])
    let x = tool("x", movies: [movie("m-x", name: "demo.mp4", hash: "shared-hash")])
    let sep1 = OpenCodeTranscriptItem.info(id: "sep-1", text: "one")
    let sep2 = OpenCodeTranscriptItem.info(id: "sep-2", text: "two")

    let previous = TranscriptEntry.build(from: [a, b], isRunning: true)
    let reconciled = TranscriptEntry.build(from: [x, sep1, a, sep2, b], isRunning: true)
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: previous,
      previousQueued: [],
      previousEntryStableIDs: ["group-a": "s-group-ab", "tool-media-a": "s-media-b"],
      previousQueuedStableIDs: [:],
      entries: reconciled,
      queued: []
    )
    #expect(plan.entryStableIDs["group-a"] == "s-group-ab")
    #expect(plan.entryStableIDs["tool-media-b"] == "s-media-b")
    #expect(plan.entryStableIDs["tool-media-x"] == "tool-media-x")

    // Also when A gains brand-new media during the split, B keeps the old media row.
    let aWithNewImage = tool("a", images: [image("img-a-new")])
    let splitBoth = TranscriptEntry.build(from: [aWithNewImage, sep2, b], isRunning: true)
    let bothPlan = TranscriptRowIdentityPlan.make(
      previousEntries: previous,
      previousQueued: [],
      previousEntryStableIDs: ["group-a": "s-group-ab", "tool-media-a": "s-media-b"],
      previousQueuedStableIDs: [:],
      entries: splitBoth,
      queued: []
    )
    #expect(bothPlan.entryStableIDs["tool-media-b"] == "s-media-b")
    #expect(bothPlan.entryStableIDs["tool-media-a"] == "tool-media-a")
  }

  @Test func omitsReadToolImagesIncludingExecuteNestedReads() throws {
    let readHash = String(repeating: "a", count: 64)
    let nestedReadHash = String(repeating: "b", count: 64)
    let mcpHash = String(repeating: "c", count: 64)
    let items = try OpenCodeClient.decodeTranscript(Data("""
      {"data":[{"type":"assistant","id":"reply","content":[
        {"type":"tool","id":"r1","name":"read","state":{
          "status":"completed","input":{"path":"shots/a.png"},
          "content":[{"type":"file","mime":"image/png","name":"shots/a.png","uri":"media:\(readHash)"}]}},
        {"type":"tool","id":"e1","name":"execute","state":{
          "status":"completed",
          "metadata":{"toolCalls":[
            {"tool":"read","status":"completed","input":{"path":"shots/b.png"}},
            {"tool":"browse.screenshot","status":"completed","input":{}}
          ]},
          "content":[
            {"type":"file","mime":"image/png","name":"shots/b.png","uri":"media:\(nestedReadHash)"},
            {"type":"file","mime":"image/png","uri":"media:\(mcpHash)"}
          ]}}
      ]}]}
      """.utf8))
    let entries = TranscriptEntry.build(from: items, isRunning: false)
    let media = try #require(entries.first { !$0.toolImageAttachments.isEmpty })
    #expect(media.toolImageAttachments.map(\.mediaHash) == [mcpHash])

    // A group with only read images emits no sibling media row.
    let readOnly = TranscriptEntry.build(from: Array(items.prefix(1)), isRunning: false)
    #expect(readOnly.allSatisfy { $0.toolImageAttachments.isEmpty })
    #expect(readOnly.count == 1)
  }
}
