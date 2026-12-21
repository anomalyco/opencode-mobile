import ComposableArchitecture
import CoreGraphics
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite("Settings audit fixes (P3-settings-2)")
struct P3settings2Tests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret")

  @Test func blankAuthorizationCodeDoesNotCompleteOrDismissOAuth() async throws {
    let completions = LockIsolated(0)
    let url = try #require(URL(string: "https://example.com/device"))
    let attempt = OpenCodeOAuthAttempt(attemptID: "att_blank", url: url, instructions: "Paste the code", mode: .code)
    var initial = ServerDetailsFeature.State(server: server)
    initial.changingMCP = ["linear"]
    initial.signingIn = "linear"
    initial.signIn = ServerDetailsFeature.SignIn(mcp: "linear", integrationID: "linear", attempt: attempt)
    initial.awaitingCode = true

    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.completeIntegrationOAuth = { _, _, _, _ in
        completions.withValue { $0 += 1 }
      }
    }

    await store.send(.codeSubmitted("  \n "))
    await store.send(.codeSubmitted(""))
    await store.finish()

    #expect(store.state.awaitingCode)
    #expect(completions.value == 0)
  }

  @Test func resonanceManualSheetClampsTopAndComputesDockedKeyboardOverlap() {
    let portrait = ResonanceGeometry(size: CGSize(width: 390, height: 844), safeTop: 59)
    #expect(ResonanceManualSheet.sheetTop(for: portrait, isAccessibilitySize: false) == 372)
    #expect(
      ResonanceManualSheet.sheetTop(for: portrait, isAccessibilitySize: true)
        == portrait.top + ResonanceGeometry.accessibleBand
    )

    let shortLandscape = ResonanceGeometry(size: CGSize(width: 844, height: 390), safeTop: 0)
    #expect(ResonanceManualSheet.sheetTop(for: shortLandscape, isAccessibilitySize: false) == shortLandscape.top)

    let screenMaxY: CGFloat = 1024
    let stageWindow = CGRect(x: 100, y: 200, width: 500, height: 700)
    let docked = CGRect(x: 0, y: 700, width: 1366, height: 324)
    let floating = CGRect(x: 200, y: 500, width: 320, height: 240)
    let aboveWindow = CGRect(x: 100, y: 40, width: 500, height: 600)

    #expect(ResonanceManualSheet.dockedKeyboardOverlap(keyboardFrame: docked, windowFrame: stageWindow, screenMaxY: screenMaxY) == 200)
    #expect(ResonanceManualSheet.dockedKeyboardOverlap(keyboardFrame: floating, windowFrame: stageWindow, screenMaxY: screenMaxY) == 0)
    #expect(ResonanceManualSheet.dockedKeyboardOverlap(keyboardFrame: docked, windowFrame: aboveWindow, screenMaxY: screenMaxY) == 0)
    #expect(ResonanceManualSheet.dockedKeyboardOverlap(keyboardFrame: nil, windowFrame: stageWindow, screenMaxY: screenMaxY) == 0)

    let portraitLayout = ResonanceManualSheet.keyboardLayout(overlap: 291, sheetTop: 372, geometryTop: 63, isAccessibilitySize: false)
    #expect(portraitLayout.rise == 291)
    #expect(portraitLayout.connectBottomPadding == 44)

    let seLayout = ResonanceManualSheet.keyboardLayout(overlap: 260, sheetTop: 195, geometryTop: 58, isAccessibilitySize: false)
    #expect(seLayout.rise == 137)
    #expect(seLayout.connectBottomPadding == 135)

    let landscapeLayout = ResonanceManualSheet.keyboardLayout(overlap: 210, sheetTop: 58, geometryTop: 58, isAccessibilitySize: false)
    #expect(landscapeLayout.rise == 0)
    #expect(landscapeLayout.connectBottomPadding == 222)

    let a11yOpen = ResonanceManualSheet.keyboardLayout(overlap: 300, sheetTop: 195, geometryTop: 63, isAccessibilitySize: true)
    #expect(a11yOpen.rise == 0)
    #expect(a11yOpen.connectBottomPadding == 312)

    let a11yClosed = ResonanceManualSheet.keyboardLayout(overlap: 0, sheetTop: 195, geometryTop: 63, isAccessibilitySize: true)
    #expect(a11yClosed.rise == 0)
    #expect(a11yClosed.connectBottomPadding == 44)
  }
}
