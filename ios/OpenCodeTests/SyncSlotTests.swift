import Foundation
import Testing
@testable import OpenCode

struct SyncSlotTests {
  @Test func startsIdleAndNeverCurrent() {
    let slot = SyncSlot()
    #expect(slot.synced == nil)
    #expect(slot.started == nil)
    #expect(!slot.isInFlight)
    #expect(!slot.isCurrent(epoch: 0))
    #expect(slot.version == 0)
  }

  @Test func currentCopySkipsAndDirtyCopyStartsANewVersion() {
    var slot = SyncSlot()
    let first = SyncStamp(epoch: 0, version: 0)
    #expect(slot.begin(epoch: 0) == .start(first))
    #expect(slot.finish(started: first, succeeded: true, epoch: 0) == .current)
    #expect(slot.isCurrent(epoch: 0))
    #expect(slot.begin(epoch: 0) == .current)

    slot.markDirty()
    #expect(slot.version == 1)
    #expect(!slot.isCurrent(epoch: 0))
    #expect(slot.begin(epoch: 0) == .start(SyncStamp(epoch: 0, version: 1)))
  }

  @Test func beginJoinsAnInFlightRead() {
    var slot = SyncSlot()
    let stamp = SyncStamp(epoch: 3, version: 0)
    #expect(slot.begin(epoch: 3) == .start(stamp))
    #expect(slot.isInFlight)
    #expect(slot.started == stamp)
    #expect(slot.begin(epoch: 3) == .join)
    #expect(slot.started == stamp)
  }

  @Test func aDirtyMarkDuringAReadLeavesItsAnswerStale() {
    var slot = SyncSlot()
    let started = SyncStamp(epoch: 1, version: 0)
    #expect(slot.begin(epoch: 1) == .start(started))
    slot.markDirty()
    #expect(slot.version == 1)
    #expect(slot.begin(epoch: 1) == .join)

    #expect(slot.finish(started: started, succeeded: true, epoch: 1) == .stale)
    #expect(slot.synced == started)
    #expect(!slot.isCurrent(epoch: 1))
    #expect(slot.version == 1)
    #expect(!slot.isInFlight)

    // The stale finish neither erased the dirty mark nor made the next read
    // reuse the old version.
    let next = SyncStamp(epoch: 1, version: 1)
    #expect(slot.begin(epoch: 1) == .start(next))
    #expect(slot.finish(started: next, succeeded: true, epoch: 1) == .current)
    #expect(slot.synced == next)
    #expect(slot.isCurrent(epoch: 1))
  }

  @Test func repeatedDirtyMarksCoalesceIntoOneLatestVersion() {
    var slot = SyncSlot()
    let started = SyncStamp(epoch: 2, version: 0)
    #expect(slot.begin(epoch: 2) == .start(started))
    for _ in 0..<5 { slot.markDirty() }
    #expect(slot.version == 5)
    #expect(slot.finish(started: started, succeeded: true, epoch: 2) == .stale)
    #expect(slot.synced == started)
    #expect(!slot.isCurrent(epoch: 2))
    #expect(slot.begin(epoch: 2) == .start(SyncStamp(epoch: 2, version: 5)))
  }

  @Test func anEpochBumpDuringAReadLeavesItsAnswerStale() {
    var slot = SyncSlot()
    let started = SyncStamp(epoch: 1, version: 0)
    #expect(slot.begin(epoch: 1) == .start(started))
    #expect(slot.finish(started: started, succeeded: true, epoch: 2) == .stale)
    #expect(slot.synced == started)
    #expect(!slot.isCurrent(epoch: 2))
    #expect(slot.begin(epoch: 2) == .start(SyncStamp(epoch: 2, version: 0)))
  }

  @Test func epochBumpMakesAnEarlierCurrentStampNotCurrent() {
    var slot = SyncSlot()
    let stamp = SyncStamp(epoch: 0, version: 0)
    #expect(slot.begin(epoch: 0) == .start(stamp))
    #expect(slot.finish(started: stamp, succeeded: true, epoch: 0) == .current)
    #expect(slot.isCurrent(epoch: 0))
    #expect(!slot.isCurrent(epoch: 1))
    #expect(slot.begin(epoch: 1) == .start(SyncStamp(epoch: 1, version: 0)))
  }

  @Test func aFailedReadKeepsThePriorTrustedCopy() {
    var slot = SyncSlot(synced: SyncStamp(epoch: 1, version: 0), version: 0)
    slot.markDirty()
    let started = SyncStamp(epoch: 1, version: 1)
    #expect(slot.begin(epoch: 1) == .start(started))
    #expect(slot.finish(started: started, succeeded: false, epoch: 1) == .failed)
    #expect(slot.synced == SyncStamp(epoch: 1, version: 0))
    #expect(!slot.isCurrent(epoch: 1))
    #expect(!slot.isInFlight)
  }

  @Test func cancelAbandonsTheReadAndKeepsThePriorCopy() {
    var slot = SyncSlot(synced: SyncStamp(epoch: 0, version: 0), version: 0)
    slot.markDirty()
    let started = SyncStamp(epoch: 0, version: 1)
    #expect(slot.begin(epoch: 0) == .start(started))
    slot.cancel()
    #expect(!slot.isInFlight)
    #expect(slot.synced == SyncStamp(epoch: 0, version: 0))
    #expect(!slot.isCurrent(epoch: 0))
    #expect(slot.finish(started: started, succeeded: true, epoch: 0) == .ignored)
    #expect(slot.begin(epoch: 0) == .start(started))
  }

  @Test func invalidateForgetsTrustAndSupersedesAnInFlightRead() {
    var slot = SyncSlot(synced: SyncStamp(epoch: 1, version: 0), version: 0)
    #expect(slot.isCurrent(epoch: 1))
    slot.invalidate()
    #expect(slot.synced == nil)
    #expect(slot.version == 1)
    #expect(!slot.isCurrent(epoch: 1))
    #expect(!slot.isInFlight)

    let started = SyncStamp(epoch: 1, version: 1)
    #expect(slot.begin(epoch: 1) == .start(started))
    slot.invalidate()
    #expect(!slot.isInFlight)
    #expect(slot.synced == nil)
    #expect(slot.finish(started: started, succeeded: true, epoch: 1) == .ignored)
  }

  @Test func finishIgnoresAReadThatNoLongerMatches() {
    var slot = SyncSlot()
    #expect(slot.finish(started: SyncStamp(epoch: 0, version: 0), succeeded: true, epoch: 0) == .ignored)
    let started = SyncStamp(epoch: 0, version: 0)
    #expect(slot.begin(epoch: 0) == .start(started))
    #expect(slot.finish(started: SyncStamp(epoch: 0, version: 9), succeeded: true, epoch: 0) == .ignored)
    #expect(slot.isInFlight)
    #expect(slot.finish(started: started, succeeded: true, epoch: 0) == .current)
  }
}

extension HomeFeature.State {
  /// Benchmark helper: mirrors a demand read starting on `sessionID` without
  /// touching the network or a real preflight.
  mutating func beginTranscriptForBenchmark(_ sessionID: String) {
    var slot = transcriptSlots[sessionID] ?? SyncSlot()
    _ = slot.begin(epoch: streamEpoch)
    transcriptSlots[sessionID] = slot
    backgroundTranscriptReads[sessionID] = .fetching()
  }
}
