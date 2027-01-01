import CoreGraphics
import Testing
@testable import OpenCode

/// Holding the mic: progress toward lock (up) and cancel (left) follows the
/// finger wherever it goes; the leading target arms at its line, with
/// hysteresis on the way back and no axis latch.
struct DictationHoldTrackerTests {
  private func held() -> DictationHoldTracker {
    var tracker = DictationHoldTracker()
    tracker.begin()
    _ = tracker.commitHold()
    return tracker
  }

  private func track(_ points: [(CGFloat, CGFloat)]) -> DictationHoldTracker {
    var tracker = held()
    for (x, y) in points { tracker.update(CGSize(width: x, height: y)) }
    return tracker
  }

  /// Every armed state along a path, in order, without repeats.
  private func arms(_ points: [(CGFloat, CGFloat)]) -> [DictationHoldTracker.Arm?] {
    var tracker = held()
    var seen: [DictationHoldTracker.Arm?] = [nil]
    for (x, y) in points {
      tracker.update(CGSize(width: x, height: y))
      if seen.last! != tracker.armed { seen.append(tracker.armed) }
    }
    return seen
  }

  @Test func slidingUpArmsLockAt56Points() {
    #expect(track([(0, -20), (0, -55)]).armed == nil)
    #expect(track([(0, -20), (0, -56)]).armed == .lock)
  }

  @Test func slidingLeftArmsCancelAt96Points() {
    #expect(track([(-20, 0), (-95, 0)]).armed == nil)
    #expect(track([(-20, 0), (-96, 0)]).armed == .cancel)
  }

  @Test func eachDisarmsNinePointsShortOfItsLine() {
    #expect(track([(0, -60), (0, -48)]).armed == .lock)
    #expect(track([(0, -60), (0, -46)]).armed == nil)
    #expect(track([(-100, 0), (-88, 0)]).armed == .cancel)
    #expect(track([(-100, 0), (-86, 0)]).armed == nil)
  }

  /// One drag: past cancel, then up past lock, without returning to the start.
  @Test func oneDragSwingsFromCancelToLock() {
    let path = [(-40, 0), (-100, 0), (-100, -20), (-90, -50), (-70, -80), (-40, -100)].map { (CGFloat($0.0), CGFloat($0.1)) }
    #expect(arms(path) == [nil, .cancel, .lock], "Cancel hands straight over to lock")
    #expect(track(path).armed == .lock)
  }

  @Test func andBackFromLockToCancel() {
    let path = [(0, -70), (-40, -70), (-90, -40), (-110, -10)].map { (CGFloat($0.0), CGFloat($0.1)) }
    #expect(arms(path).last! == .cancel)
    #expect(arms(path).contains(.lock))
  }

  /// Reversing toward the start disarms; coming back out re-arms.
  @Test func reversingDisarmsAndReArms() {
    #expect(arms([(0, -60), (0, -20), (0, -60)]) == [nil, .lock, nil, .lock])
    #expect(arms([(-100, 0), (-40, 0), (-100, 0)]) == [nil, .cancel, nil, .cancel])
  }

  /// The leading target wins a diagonal; none arms until one reaches its line.
  @Test func theLeadingTargetWinsADiagonal() {
    #expect(track([(-60, -60)]).armed == .lock)
    #expect(track([(-120, -40)]).armed == .cancel)
    #expect(track([(-40, -40)]).armed == nil)
  }

  /// A finger trembling on a line or on the boundary between the two arms
  /// once and stays put.
  @Test func jitterAtABoundaryNeverFlickers() {
    let onTheLockLine = (0..<20).map { (CGFloat(0), CGFloat($0 % 2 == 0 ? -56 : -52)) }
    #expect(arms(onTheLockLine) == [nil, .lock])
    // Both past their lines, near equal progress (lock 1.43, cancel 1.40–1.50).
    let betweenThem = (0..<20).map { (CGFloat($0 % 2 == 0 ? -134 : -144), CGFloat(-80)) }
    #expect(arms(betweenThem).count == 2)
  }

  /// Feedback blends between the targets near 45° instead of switching.
  @Test func feedbackBlendsAroundTheDiagonal() {
    #expect(DictationHoldTracker.weights(CGSize(width: 0, height: -50)).lock == 1)
    #expect(DictationHoldTracker.weights(CGSize(width: -50, height: 0)).cancel == 1)
    let diagonal = DictationHoldTracker.weights(CGSize(width: -50, height: -50))
    #expect(abs(diagonal.lock - 0.5) < 0.01)
    let nearUp = DictationHoldTracker.weights(CGSize(width: -30, height: -50)).lock
    #expect(nearUp > 0.5 && nearUp < 1)
  }

  @Test func onlyShortStillPressesAreTaps() {
    #expect(track([(2, 3)]).isTap(after: 0.2))
    #expect(!track([(2, 3)]).isTap(after: 0.31))
    #expect(!track([(12, 0), (2, 0)]).isTap(after: 0.2))
    #expect(!track([(0, -20), (0, -60)]).isTap(after: 0.2))
  }

  /// The system taking the touch (Control Center, a call banner, another
  /// finger, a scroll view, the app leaving) is not a lift, whenever it comes.
  @Test func aCancelledTouchIsNeverATapOrARelease() {
    func ending(_ points: [(CGFloat, CGFloat)] = [(2, 3)], after duration: TimeInterval, cancelled: Bool) -> DictationHoldTracker.Ending {
      var tracker = track(points)
      return tracker.ending(after: duration, cancelled: cancelled)
    }
    #expect(ending(after: 0.1, cancelled: true) == .interrupted)
    #expect(ending(after: 1.2, cancelled: true) == .interrupted)
    #expect(ending([(0, -20), (0, -60)], after: 1.2, cancelled: true) == .interrupted)
    #expect(ending(after: 0.1, cancelled: false) == .tap)
    #expect(ending(after: 1.2, cancelled: false) == .release)
  }

  /// What one recording's hold showed never carries into the next: the
  /// second starts at the mic's size, with no lock target or chevrons.
  @Test func aSecondDictationStartsWithNoCircleOrGuides() {
    var visuals = DictationHoldVisuals()
    // The first: held long enough to grow, then slid up to lock.
    visuals.begin()
    visuals.showsGuides = true
    for start in [false, true] {
      var next = visuals
      // Ended (the bar left), or a new press began without an end between.
      if start { next.begin() } else { next.end() }
      let pose = DictationBarPose(
        hold: .init(text: ""),
        phase: .preparing,
        drag: DictationDrag(),
        reducedMotion: false,
        visuals: next
      )
      #expect(!pose.guidesShown, "start: \(start)")
      #expect(!pose.showsGrownCircle, "start: \(start)")
    }
  }

  /// Switching sessions or drafts while the dictation bar is fading out (or
  /// when an answer dictation is dropped on switch) immediately hides the
  /// previous session's leaving hold and folded-composer state on the new
  /// `taskIdentity`, whereas a carried dictation keeps its hold.
  @Test func dictationHoldRetentionDropsLeavingHoldAcrossSessionAndDraftSwitches() {
    let firstIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 1, sessionID: "ses_1")
    let secondIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 2, sessionID: "ses_2")
    let hold = SessionFeature.State.DictationHold(text: "Dictated on session 1", isLocked: true)

    var retention = DictationHoldRetention()
    #expect(retention.identity == nil)
    #expect(retention.settledRecording(recording: false, for: firstIdentity) == false)

    // First press on a freshly mounted SessionView (identity == nil) adopts
    // firstIdentity while keeping settledRecording == false so the 0.28s
    // composer-controls fade task runs instead of jumping to true on frame 0.
    retention.holdChanged(to: hold, identity: firstIdentity, recording: true)
    #expect(retention.identity == firstIdentity)
    #expect(retention.settledRecording(recording: true, for: firstIdentity) == false)
    retention.settledRecording = true
    // Dictation ends on session 1: leavingHold stays while its bar fades out.
    retention.holdChanged(to: nil, identity: firstIdentity, recording: false)
    #expect(retention.shownHold(active: nil, for: firstIdentity) == hold)
    #expect(retention.settledRecording(recording: false, for: firstIdentity) == true)

    // Switching to session 2 before the 220ms fade finishes never shows session 1's bar.
    #expect(retention.shownHold(active: nil, for: secondIdentity) == nil)
    #expect(retention.leavingHold(for: secondIdentity) == nil)
    #expect(retention.settledRecording(recording: false, for: secondIdentity) == false)

    retention.syncIdentity(secondIdentity, activeHold: nil, recording: false)
    #expect(retention.leavingHold == nil)
    #expect(retention.settledRecording == false)

    // When a recording is carried onto session 2, its adopted hold is shown and retained.
    let carriedHold = SessionFeature.State.DictationHold(text: "Carried to session 2", isLocked: true)
    let thirdIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 3, sessionID: "ses_3")
    retention.syncIdentity(thirdIdentity, activeHold: carriedHold, recording: true)
    #expect(retention.shownHold(active: carriedHold, for: thirdIdentity) == carriedHold)
    #expect(retention.settledRecording(recording: true, for: thirdIdentity) == true)
  }
}

/// A mic press commits only on a clean tap release or after a still hold: a
/// brush, a slide past the slop, or a cancellation before then is discarded.
struct DictationPressTests {
  private func pending() -> DictationHoldTracker {
    var press = DictationHoldTracker()
    press.begin()
    return press
  }

  @Test func stillHoldCommitsOnce() {
    var press = pending()
    #expect(press.phase == .pending)
    let committed = press.commitHold()
    #expect(committed)
    #expect(press.phase == .held)
    let again = press.commitHold()
    #expect(!again)
  }

  @Test func cleanTapLocksAndASlowStillTapToo() {
    var tap = pending()
    let tapEnding = tap.ending(after: 0.08, cancelled: false)
    #expect(tapEnding == .tap)
    #expect(tap.phase == .idle)
    var slow = pending()
    let committed = slow.commitHold()
    #expect(committed)
    let slowEnding = slow.ending(after: 0.25, cancelled: false)
    #expect(slowEnding == .tap)
  }

  @Test func movementPastSlopBeforeCommitDiscardsThePress() {
    var press = pending()
    press.update(CGSize(width: 12, height: 0))
    #expect(press.phase == .discarded)
    let committed = press.commitHold()
    #expect(!committed)
    press.update(CGSize(width: 0, height: -60))
    #expect(press.armed == nil)
    let ending = press.ending(after: 0.4, cancelled: false)
    #expect(ending == .ignored)
  }

  @Test func smallDriftWithinSlopStillCommits() {
    var press = pending()
    press.update(CGSize(width: 3, height: 2))
    #expect(press.phase == .pending)
    let committed = press.commitHold()
    #expect(committed)
    let ending = press.ending(after: 0.2, cancelled: false)
    #expect(ending == .tap)
  }

  @Test func cancellationBeforeCommitDoesNothing() {
    var press = pending()
    press.update(CGSize(width: 2, height: 1))
    let ending = press.ending(after: 1, cancelled: true)
    #expect(ending == .ignored)
    #expect(press.phase == .idle)
  }

  @Test func heldPressSlidesArmsAndReleasesOrInterrupts() {
    var press = pending()
    let committed = press.commitHold()
    #expect(committed)
    press.update(CGSize(width: 0, height: -60))
    #expect(press.armed == .lock)
    let release = press.ending(after: 1, cancelled: false)
    #expect(release == .release)

    var cancel = pending()
    let cancelCommitted = cancel.commitHold()
    #expect(cancelCommitted)
    cancel.update(CGSize(width: -100, height: 0))
    #expect(cancel.armed == .cancel)
    let interrupted = cancel.ending(after: 0.4, cancelled: true)
    #expect(interrupted == .interrupted)
    #expect(cancel.phase == .idle)
  }

  @Test func longStillReleaseWithoutTheTimerCommitsAtRelease() {
    var press = pending()
    let ending = press.ending(after: 0.5, cancelled: false)
    #expect(ending == .release)
  }

  @Test func interruptionLocksForSetupContentOrArmedLockAndCancelsEmptyRecording() {
    #expect(DictationHoldTracker.interruption(preparing: true, heardSpeech: false, lockArmed: false) == .lock)
    #expect(DictationHoldTracker.interruption(preparing: false, heardSpeech: true, lockArmed: false) == .lock)
    #expect(DictationHoldTracker.interruption(preparing: false, heardSpeech: false, lockArmed: true) == .lock)
    #expect(DictationHoldTracker.interruption(preparing: false, heardSpeech: false, lockArmed: false, capturedAudio: true) == .lock)
    #expect(DictationHoldTracker.interruption(preparing: false, heardSpeech: false, lockArmed: false) == .cancel)
  }
}

/// The mic's press reports each ending once, including when the mic's view
/// goes away mid-press and UIKit reports nothing more.
@MainActor
struct MicPressTests {
  private final class Events {
    var log: [String] = []
    var touches: [TimeInterval] = []
    var isActive = true
  }

  private func press(_ events: Events) -> MicPress {
    MicPress(callbacks: MicPressCallbacks(
      onBegan: { events.log.append("began") },
      onDrag: { _ in },
      onArmed: { _ in },
      onReleased: { events.log.append("released") },
      onLocked: { events.log.append("locked") },
      onInterrupted: { events.log.append("interrupted") },
      onTouchDown: { events.touches.append($0) },
      isActive: { events.isActive }
    ))
  }

  @Test func aSlopCrossedOnLiftWithoutAMoveIsIgnoredNotATap() {
    let events = Events()
    let brushed = press(events)
    brushed.began(at: ProcessInfo.processInfo.systemUptime)
    brushed.moved(CGSize(width: 8, height: 0))
    brushed.ended(after: 0.05, cancelled: false, translation: CGSize(width: 14, height: 0))
    #expect(events.log.isEmpty)

    let quick = press(events)
    quick.began(at: ProcessInfo.processInfo.systemUptime)
    quick.ended(after: 0.05, cancelled: false, translation: CGSize(width: 14, height: 0))
    #expect(events.log.isEmpty)
    #expect(events.touches.isEmpty)
  }

  @Test func anInactivePendingLiftNeverStartsThePress() {
    let events = Events()
    let pending = press(events)
    pending.began(at: 100)
    events.isActive = false
    pending.holdElapsed()
    pending.ended(after: 0.05, cancelled: false)
    #expect(events.log.isEmpty)
    #expect(events.touches.isEmpty)

    // A hold that elapsed while inactive is discarded, even if the app is
    // active again by the lift.
    let discarded = press(events)
    discarded.began(at: 100)
    events.isActive = false
    discarded.holdElapsed()
    events.isActive = true
    discarded.ended(after: 0.05, cancelled: false)
    #expect(events.log.isEmpty)
    #expect(events.touches.isEmpty)
  }

  @Test func anInactiveCommittedTapInterruptsInsteadOfLocking() {
    let events = Events()
    let held = press(events)
    held.began(at: 100)
    held.holdElapsed()
    events.isActive = false
    held.ended(after: 0.25, cancelled: false)
    #expect(events.log == ["began", "interrupted"])
  }

  @Test func aPressTornDownMidHoldEndsAsAnInterruption() async {
    let events = Events()
    var held: MicPress? = press(events)
    held?.began(at: ProcessInfo.processInfo.systemUptime)
    held?.holdElapsed()
    held = nil
    await Task.yield()
    #expect(events.log == ["began", "interrupted"])
  }

  @Test func aPressTornDownBeforeCommitReportsNothing() async {
    let events = Events()
    var pending: MicPress? = press(events)
    pending?.began(at: ProcessInfo.processInfo.systemUptime)
    pending = nil
    await Task.yield()
    #expect(events.log.isEmpty)
  }

  @Test func aFinishedPressTornDownReportsNothingMore() async {
    let events = Events()
    var tapped: MicPress? = press(events)
    tapped?.began(at: ProcessInfo.processInfo.systemUptime)
    tapped?.ended(after: 0.05, cancelled: false)
    tapped = nil
    await Task.yield()
    #expect(events.log == ["began", "locked"])
  }

  @Test func aBrushOrCancelBeforeCommitStartsNothing() {
    let events = Events()
    let brushed = press(events)
    brushed.began(at: ProcessInfo.processInfo.systemUptime)
    brushed.moved(CGSize(width: 14, height: 0))
    brushed.holdElapsed()
    brushed.ended(after: 0.2, cancelled: false)

    let cancelled = press(events)
    cancelled.began(at: ProcessInfo.processInfo.systemUptime)
    cancelled.ended(after: 0.1, cancelled: true)
    #expect(events.log.isEmpty)
  }

  @Test func ignoredTouchesNeverStartTheLatencyClock() {
    let events = Events()
    let brush = press(events)
    brush.began(at: 100)
    brush.moved(CGSize(width: 14, height: 0))
    brush.ended(after: 0.2, cancelled: false)
    let cancel = press(events)
    cancel.began(at: 120)
    cancel.ended(after: 0.1, cancelled: true)
    #expect(events.touches.isEmpty)

    let held = press(events)
    held.began(at: 200)
    held.holdElapsed()
    held.ended(after: 1, cancelled: false)
    #expect(events.touches == [200])
    #expect(events.log == ["began", "released"])
  }

  @Test func aLongStillPressWithoutTheTimerCommitsAndReleases() {
    let events = Events()
    let held = press(events)
    held.began(at: ProcessInfo.processInfo.systemUptime)
    held.ended(after: 0.5, cancelled: false)
    #expect(events.log == ["began", "released"])
  }

  @Test func aHeldReleaseAndASystemCancelEndOnce() {
    let events = Events()
    let held = press(events)
    held.began(at: ProcessInfo.processInfo.systemUptime)
    held.holdElapsed()
    held.ended(after: 1, cancelled: false)
    held.ended(after: 1, cancelled: true)
    held.began(at: ProcessInfo.processInfo.systemUptime)
    held.holdElapsed()
    held.ended(after: 1, cancelled: true)
    #expect(events.log == ["began", "released", "began", "interrupted"])
  }
}
