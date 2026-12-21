import Foundation
import Testing
@testable import OpenCode

struct TranscriptPrefixRevisionTests {
  @Test @MainActor
  func entriesPrefixRevisionPreservedOnTailDeltaAndClearedOnDirectMutation() {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let u1 = OpenCodeTranscriptItem.userText(id: "u1", text: "Hello")
    let a1 = OpenCodeTranscriptItem.assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "One"))
    let a2 = OpenCodeTranscriptItem.assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "One two"))
    let u2 = OpenCodeTranscriptItem.userText(id: "u2", text: "Follow up")
    let cache = SessionTranscriptView.ProjectionCache()
    let rev = TranscriptItemsRevision().value

    let first = cache.resolveEntries(
      visibleItems: [u1, a1], allItems: [u1, a1], revision: rev,
      showsWorking: true, failedFinale: false, models: [], sentNow: nil, mark: nil, now: baseTime
    ).entries
    let rev1 = cache.currentEntriesPrefixRevision

    let second = cache.resolveEntries(
      visibleItems: [u1, a2], allItems: [u1, a2], revision: rev,
      showsWorking: true, failedFinale: false, models: [], sentNow: nil, mark: nil, now: baseTime
    ).entries
    #expect(cache.currentEntriesPrefixRevision == rev1)

    let config1 = TranscriptListViewController.Configuration(
      historyGeneration: 0, entries: first, entriesPrefixRevision: rev1,
      hasEarlierItems: false, isLoadingEarlier: false, isLoading: false,
      isRunning: true, hasPendingRequests: false, isDraft: false,
      queuedInputs: [], sendGeneration: 0
    )
    var config2 = TranscriptListViewController.Configuration(
      historyGeneration: 0, entries: second, entriesPrefixRevision: cache.currentEntriesPrefixRevision,
      hasEarlierItems: false, isLoadingEarlier: false, isLoading: false,
      isRunning: true, hasPendingRequests: false, isDraft: false,
      queuedInputs: [], sendGeneration: 0
    )
    #expect(config1 != config2)
    #expect(config2.differsOnlyInTailAssistantMarkdown(from: config1)?.entryID == "a1-text-0")

    // Direct mutation clears the token so prefix mismatches are never masked.
    let edited = TranscriptEntry.single(.userText(id: "u1", text: "Edited"))
    config2.entries[0] = edited
    #expect(config2.entriesPrefixRevision == nil)
    #expect(config2.differsOnlyInTailAssistantMarkdown(from: config1) == nil)
    var sameTailEditedPrefix = config1
    sameTailEditedPrefix.entries[0] = edited
    #expect(sameTailEditedPrefix != config1)

    // Two equal configs from distinct caches still compare equal.
    let otherCache = SessionTranscriptView.ProjectionCache()
    let otherEntries = otherCache.resolveEntries(
      visibleItems: [u1, a1], allItems: [u1, a1], revision: rev,
      showsWorking: true, failedFinale: false, models: [], sentNow: nil, mark: nil, now: baseTime
    ).entries
    #expect(otherCache.currentEntriesPrefixRevision != rev1)
    let otherConfig = TranscriptListViewController.Configuration(
      historyGeneration: 0, entries: otherEntries, entriesPrefixRevision: otherCache.currentEntriesPrefixRevision,
      hasEarlierItems: false, isLoadingEarlier: false, isLoading: false,
      isRunning: true, hasPendingRequests: false, isDraft: false,
      queuedInputs: [], sendGeneration: 0
    )
    #expect(otherConfig == config1)

    // Appending a new turn mints a fresh prefix revision.
    let revNext = TranscriptItemsRevision().value
    _ = cache.resolveEntries(
      visibleItems: [u1, a2, u2], allItems: [u1, a2, u2], revision: revNext,
      showsWorking: false, failedFinale: false, models: [], sentNow: nil, mark: nil, now: baseTime
    )
    #expect(cache.currentEntriesPrefixRevision != rev1)
  }
}