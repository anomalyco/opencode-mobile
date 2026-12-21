import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct P3transcriptmiscTests {
  private let resetAt = Date(timeIntervalSince1970: 1_800_000_000)

  private func makeError(type: String = "provider.rate-limit", resetAt: Date? = nil) -> OpenCodeRunError {
    OpenCodeRunError(type: type, message: "Rate limit", resetAt: resetAt)
  }

  @Test func nextResetUpdateDateTransitionsAcrossDayBoundary() {
    let error = makeError(resetAt: resetAt)

    let at25h = resetAt.addingTimeInterval(-25 * 3_600)
    let expected24h59m = resetAt.addingTimeInterval(-(24 * 3_600 + 59 * 60))
    #expect(error.remainingResetText(at: at25h) == "1d 1h")
    #expect(error.nextResetUpdateDate(after: at25h) == expected24h59m)
    #expect(error.remainingResetText(at: expected24h59m) == "1d")

    let expected23h59m = resetAt.addingTimeInterval(-(23 * 3_600 + 59 * 60))
    #expect(error.nextResetUpdateDate(after: expected24h59m) == expected23h59m)

    let at24h = resetAt.addingTimeInterval(-24 * 3_600)
    #expect(error.remainingResetText(at: at24h) == "1d")
    #expect(error.nextResetUpdateDate(after: at24h) == expected23h59m)
    #expect(error.remainingResetText(at: expected23h59m) == "23h 59m")
  }

  @Test func nextResetUpdateDateTransitionsThroughMinutesSecondsAndExpiry() {
    let error = makeError(resetAt: resetAt)

    let at2m = resetAt.addingTimeInterval(-120)
    let at1m = resetAt.addingTimeInterval(-60)
    let at59s = resetAt.addingTimeInterval(-59)
    let at58s = resetAt.addingTimeInterval(-58)
    let at1s = resetAt.addingTimeInterval(-1)

    #expect(error.remainingResetText(at: at2m) == "2m")
    #expect(error.nextResetUpdateDate(after: at2m) == at1m)

    #expect(error.remainingResetText(at: at1m) == "1m")
    #expect(error.nextResetUpdateDate(after: at1m) == at59s)

    #expect(error.remainingResetText(at: at59s) == "59s")
    #expect(error.nextResetUpdateDate(after: at59s) == at58s)

    #expect(error.remainingResetText(at: at1s) == "1s")
    #expect(error.nextResetUpdateDate(after: at1s) == resetAt)

    #expect(error.remainingResetText(at: resetAt) == nil)
    #expect(error.displayLine(at: resetAt) == "Rate limit reached")
    #expect(error.nextResetUpdateDate(after: resetAt) == nil)

    // Sub-millisecond remainder strictly advances past now and then terminates.
    let subMs = resetAt.addingTimeInterval(-0.0001)
    let next = error.nextResetUpdateDate(after: subMs)
    #expect(next == subMs.addingTimeInterval(0.001))
    if let next {
      #expect(error.nextResetUpdateDate(after: next) == nil)
    }
  }

  @Test func nextResetUpdateDateReturnsNilForInactiveOrInvalidErrors() {
    let error = makeError(resetAt: resetAt)
    #expect(error.nextResetUpdateDate(after: resetAt) == nil)
    #expect(error.nextResetUpdateDate(after: resetAt.addingTimeInterval(1)) == nil)

    #expect(makeError(resetAt: nil).nextResetUpdateDate(after: resetAt.addingTimeInterval(-10)) == nil)
    #expect(makeError(type: "aborted", resetAt: resetAt).nextResetUpdateDate(after: resetAt.addingTimeInterval(-10)) == nil)
    #expect(
      makeError(type: "permission.rejected", resetAt: resetAt).nextResetUpdateDate(after: resetAt.addingTimeInterval(-10)) == nil
    )

    let maxSeconds = Double(OpenCodeRunError.maxRetryAfterMs) / 1_000
    #expect(error.nextResetUpdateDate(after: resetAt.addingTimeInterval(-maxSeconds)) != nil)
    #expect(error.nextResetUpdateDate(after: resetAt.addingTimeInterval(-(maxSeconds + 1))) == nil)
  }

  @Test func resetCountdownScheduleStopsWhenPausedOrExpired() {
    let error = makeError(resetAt: resetAt)
    let start = resetAt.addingTimeInterval(-3)

    let paused = Array(ResetCountdownSchedule(error: error, paused: true).entries(from: start, mode: .normal))
    #expect(paused == [start])

    let active = Array(ResetCountdownSchedule(error: error, paused: false).entries(from: start, mode: .normal))
    #expect(active == [
      resetAt.addingTimeInterval(-3),
      resetAt.addingTimeInterval(-2),
      resetAt.addingTimeInterval(-1),
      resetAt,
    ])

    let expired = Array(ResetCountdownSchedule(error: error, paused: false).entries(from: resetAt, mode: .normal))
    #expect(expired == [resetAt])
  }
}
