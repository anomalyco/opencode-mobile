import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
struct P3settings1Tests {
  @Test func failedVoiceKeyVerificationReportsErrorInAccessibilityValue() {
    withDependencies {
      $0.defaultAppStorage = .inMemory
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.keychainStorage = .inMemory()
    } operation: {
      var state = VoiceSettingsFeature.State(server: nil)
      state.$voiceServer.withLock { $0 = .phone }
      state.$voiceEngine.withLock { $0 = .gptLive }
      state.$openAIAPIKey.withLock { $0 = "sk-test-123" }

      #expect(state.keyStatus == .saved)
      #expect(state.keyBadgeTitle == "Saved")
      #expect(state.keyAccessibilityValue == "Saved")

      state.keyVerificationError = "No connection."
      #expect(state.keyStatus == .invalid)
      #expect(state.keyBadgeTitle == "Saved")
      #expect(state.keyAccessibilityValue == "Saved, couldn’t verify. No connection.")

      state.isCheckingKey = true
      #expect(state.keyStatus == .checking)
      #expect(state.keyAccessibilityValue == "Checking…")
    }
  }
}
