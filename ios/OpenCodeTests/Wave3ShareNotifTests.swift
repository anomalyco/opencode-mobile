import ComposableArchitecture
import Foundation
import Testing
import UserNotifications
@testable import OpenCode

struct ShareURLParityTests {
  @Test func canonicalWebURLMatchesLinkPreviewPolicyNormalized() throws {
    // Fragment-free URLs with sorted query items and non-empty paths match
    // `LinkPreviewPolicy.normalized` verbatim across tracking params, X host
    // folding, X `s`/`t` params, uppercase schemes/hosts, trailing dots, and
    // trailing slashes.
    let cases: [(raw: String, expected: String)] = [
      (
        "https://example.com/posts/hello/?utm_source=x&utm_medium=share&fbclid=1",
        "https://example.com/posts/hello"
      ),
      (
        "https://example.com/path?gclid=1&dclid=2&igshid=3&mc_cid=4&mc_eid=5&ref_src=6&ref_url=7&si=8&keep=yes",
        "https://example.com/path?keep=yes"
      ),
      ("HTTPS://BLOG.EXAMPLE.COM/posts/scroll-physics/", "https://blog.example.com/posts/scroll-physics"),
      ("HTTPS://EXAMPLE.COM./posts/hello/", "https://example.com/posts/hello"),
      ("https://example.com/", "https://example.com/"),
      ("https://twitter.com/alice/status/123?s=20&t=abc", "https://x.com/alice/status/123"),
      ("https://www.twitter.com/alice/status/123/?S=46&T=xyz&utm_campaign=share", "https://x.com/alice/status/123"),
      ("https://mobile.twitter.com./alice/status/123", "https://x.com/alice/status/123"),
      ("https://www.x.com/alice/status/123?s=21", "https://x.com/alice/status/123"),
      ("https://MOBILE.X.COM/alice/status/123/?t=tok", "https://x.com/alice/status/123"),
      ("https://x.com/alice/status/123?lang=en&s=20", "https://x.com/alice/status/123?lang=en"),
      // `s` and `t` are only share trackers on X hosts.
      ("https://www.youtube.com/watch?s=1&t=42&v=abc", "https://www.youtube.com/watch?s=1&t=42&v=abc"),
    ]

    for entry in cases {
      let url = try #require(URL(string: entry.raw), "\(entry.raw)")
      let preview = LinkPreviewPolicy.normalized(url)?.absoluteString
      let canonical = ShareComposition.canonicalWebURL(entry.raw)?.key
      #expect(preview == entry.expected, "LinkPreviewPolicy: \(entry.raw)")
      #expect(canonical == entry.expected, "ShareComposition: \(entry.raw)")
      #expect(canonical == preview, "Parity mismatch: \(entry.raw)")
    }
  }

  @Test func canonicalWebURLCountsXShareParamsAndDeduplicatesFoldedHosts() {
    let tracked = "https://mobile.twitter.com/alice/status/123?s=20&t=abc"
    let clean = "https://x.com/alice/status/123"
    #expect(ShareComposition.canonicalWebURL(tracked)?.trackingCount == 2)
    #expect(ShareComposition.canonicalWebURL(clean)?.trackingCount == 0)
    #expect(ShareComposition.canonicalWebURL("https://www.youtube.com/watch?t=42&v=abc")?.trackingCount == 0)

    var items: [String] = []
    ShareComposition.appendSharedText(tracked, to: &items)
    ShareComposition.appendSharedText(clean, to: &items)
    #expect(items == [clean])
  }

  @Test func canonicalWebURLKeepsFragmentsWhileMatchingNormalizedBase() throws {
    // ShareComposerTests pins distinct fragments as distinct shared entries.
    let rawA = "https://mobile.twitter.com/alice/status/123?s=20#reply"
    let rawB = "https://x.com/alice/status/123#quote"
    let keyA = try #require(ShareComposition.canonicalWebURL(rawA)?.key)
    let keyB = try #require(ShareComposition.canonicalWebURL(rawB)?.key)
    #expect(keyA == "https://x.com/alice/status/123#reply")
    #expect(keyB == "https://x.com/alice/status/123#quote")
    #expect(keyA != keyB)

    let normalizedA = LinkPreviewPolicy.normalized(try #require(URL(string: rawA)))?.absoluteString
    #expect(normalizedA == "https://x.com/alice/status/123")
    #expect(keyA.split(separator: "#", maxSplits: 1).first.map(String.init) == normalizedA)
  }

  @Test func canonicalWebURLRejectsInvalidAndNonWebStrings() {
    for raw in ["", "plain note", "https://.", "ftp://example.com/a", "file:///tmp/a", "https://example.com/a b"] {
      #expect(ShareComposition.canonicalWebURL(raw) == nil, "\(raw)")
    }
  }
}

struct NotificationContentBadgeTests {
  private func withIsolatedDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
    let name = "wave3-notif-badge-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    defer { defaults.removePersistentDomain(forName: name) }
    try body(defaults)
  }

  private func seedLedger(
    ref: String? = "12345678-1234-1234-1234-123456789abc",
    in defaults: UserDefaults
  ) -> AppBadgeLedger {
    let ledger = AppBadgeLedger(
      serverKey: "0123456789ab",
      ref: ref,
      sessionIDs: ["ses_existing"],
      mutedSessionIDs: ["ses_muted"],
      viewingSessionIDs: ["ses_viewing"]
    )
    ledger.save(to: defaults)
    return ledger
  }

  private func verified(
    sessionID: String,
    ref: String = "12345678-1234-1234-1234-123456789abc"
  ) -> NotificationContent.Verified {
    .init(
      ref: ref,
      box: "opaque-box",
      message: .init(version: 1, type: "turn", id: sessionID, sessionID: sessionID, title: "Done", body: "Ready", turn: .init(outcome: "succeeded"))
    )
  }

  @Test func verifiedPushIncrementsBadgeAndPersistsLedgerOnce() {
    withIsolatedDefaults { defaults in
      _ = seedLedger(in: defaults)
      let original = UNMutableNotificationContent()
      original.title = "Done"

      let first = NotificationContent.badged(original, verified: verified(sessionID: "ses_new"), defaults: defaults)
      #expect(first.badge == 2)
      #expect(original.badge == nil, "Original content is left untouched")
      #expect(AppBadgeLedger.load(from: defaults)?.sessionIDs == ["ses_existing", "ses_new"])

      let duplicate = NotificationContent.badged(original, verified: verified(sessionID: "ses_new"), defaults: defaults)
      #expect(duplicate.badge == 2)
      #expect(AppBadgeLedger.load(from: defaults)?.sessionIDs == ["ses_existing", "ses_new"])
    }
  }

  @Test func unverifiedPushPassesThroughWithoutMutatingLedger() {
    withIsolatedDefaults { defaults in
      let initial = seedLedger(in: defaults)
      let original = UNMutableNotificationContent()
      original.badge = 7

      let result = NotificationContent.badged(original, verified: nil, defaults: defaults)
      #expect(result.badge == 7)
      #expect(AppBadgeLedger.load(from: defaults) == initial)
    }
  }

  @Test func mutedAndViewingSessionsAreSuppressed() {
    withIsolatedDefaults { defaults in
      let initial = seedLedger(in: defaults)
      let original = UNMutableNotificationContent()

      let muted = NotificationContent.badged(original, verified: verified(sessionID: "ses_muted"), defaults: defaults)
      let viewing = NotificationContent.badged(original, verified: verified(sessionID: "ses_viewing"), defaults: defaults)
      #expect(muted.badge == nil)
      #expect(viewing.badge == nil)
      #expect(AppBadgeLedger.load(from: defaults) == initial)
    }
  }

  @Test func refMismatchAndMissingLedgerLeaveContentUnchanged() {
    withIsolatedDefaults { defaults in
      let initial = seedLedger(in: defaults)
      let original = UNMutableNotificationContent()

      let wrongRef = NotificationContent.badged(
        original,
        verified: verified(sessionID: "ses_new", ref: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
        defaults: defaults
      )
      #expect(wrongRef.badge == nil)
      #expect(AppBadgeLedger.load(from: defaults) == initial)

      let noRef = seedLedger(ref: nil, in: defaults)
      let withoutRef = NotificationContent.badged(original, verified: verified(sessionID: "ses_new"), defaults: defaults)
      #expect(withoutRef.badge == nil)
      #expect(AppBadgeLedger.load(from: defaults) == noRef)

      AppBadgeLedger.remove(from: defaults)
      let missing = NotificationContent.badged(original, verified: verified(sessionID: "ses_new"), defaults: defaults)
      let noDefaults = NotificationContent.badged(original, verified: verified(sessionID: "ses_new"), defaults: nil)
      #expect(missing.badge == nil)
      #expect(noDefaults.badge == nil)
    }
  }
}

@MainActor
struct ControlsAndShortcutsSampleCancellationTests {
  @Test func disappearDuringStartCancelsShowSampleAndEndsSample() async {
    let cancelled = LockIsolated(false)
    let endCount = LockIsolated(0)
    let (showEntered, markShowEntered) = AsyncStream<Void>.makeStream()
    let (gate, releaseGate) = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: ControlsAndShortcutsFeature.State()) {
      ControlsAndShortcutsFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.haptics.play = { _ in }
      $0.dictationLiveActivity.showSample = { _ in
        markShowEntered.yield()
        markShowEntered.finish()
        await withTaskCancellationHandler {
          for await _ in gate {}
        } onCancel: {
          cancelled.setValue(true)
          releaseGate.finish()
        }
        return false
      }
      $0.dictationLiveActivity.endSample = {
        endCount.withValue { $0 += 1 }
      }
    }

    await store.send(.showSampleTapped) { $0.sample = .starting }
    for await _ in showEntered {}
    await store.send(.disappeared) { $0.sample = .idle }
    await store.finish()

    #expect(cancelled.value)
    #expect(endCount.value == 1)
  }

  @Test func disappearDuringStartEndsSampleWhenShowCompletesTrueAfterCancel() async {
    let events = LockIsolated<[String]>([])
    let endWasCancelled = LockIsolated<[Bool]>([])
    let gate = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let (showEntered, markShowEntered) = AsyncStream<Void>.makeStream()
    let (firstEndDone, markFirstEndDone) = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: ControlsAndShortcutsFeature.State()) {
      ControlsAndShortcutsFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.haptics.play = { _ in }
      $0.dictationLiveActivity.showSample = { _ in
        // `withCheckedContinuation` ignores task cancellation, mirroring
        // `LiveActivityRunner.enqueue`’s unstructured `Task`.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          gate.setValue(continuation)
          markShowEntered.yield()
          markShowEntered.finish()
        }
        events.withValue { $0.append("show") }
        return true
      }
      $0.dictationLiveActivity.endSample = {
        events.withValue { $0.append("end") }
        endWasCancelled.withValue { $0.append(Task.isCancelled) }
        markFirstEndDone.yield()
        markFirstEndDone.finish()
      }
    }

    await store.send(.showSampleTapped) { $0.sample = .starting }
    for await _ in showEntered {}
    await store.send(.disappeared) { $0.sample = .idle }
    // Ensure `disappeared`’s own `endSample()` finishes before `showSample` returns `true`.
    for await _ in firstEndDone {}
    #expect(events.value == ["end"])

    let continuation = gate.withValue { value in
      let pending = value
      value = nil
      return pending
    }
    #expect(continuation != nil)
    continuation?.resume()
    await store.finish()

    #expect(events.value == ["end", "show", "end"])
    #expect(endWasCancelled.value == [false, false])
  }

  @Test func lateSampleStartedWhenNotStartingEndsOnlyWhenShown() async {
    let endCount = LockIsolated(0)
    let idleStore = TestStore(initialState: ControlsAndShortcutsFeature.State(sample: .idle)) {
      ControlsAndShortcutsFeature()
    } withDependencies: {
      $0.dictationLiveActivity.endSample = {
        endCount.withValue { $0 += 1 }
      }
    }

    await idleStore.send(.sampleStarted(true))
    await idleStore.finish()
    #expect(endCount.value == 1)

    await idleStore.send(.sampleStarted(false))
    await idleStore.finish()
    #expect(endCount.value == 1)

    let failedStore = TestStore(initialState: ControlsAndShortcutsFeature.State(sample: .failed)) {
      ControlsAndShortcutsFeature()
    } withDependencies: {
      $0.dictationLiveActivity.endSample = {
        endCount.withValue { $0 += 1 }
      }
    }

    await failedStore.send(.sampleStarted(true))
    await failedStore.finish()
    #expect(endCount.value == 2)
  }
}
