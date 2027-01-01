import Foundation
import Testing
@testable import OpenCode

/// Dictation resolves its language from the phone's preferred languages, not
/// the app's English-only `Locale.current` (issue #6).
struct DictationLocaleTests {
  private func locale(_ identifier: String) -> Locale { Locale(identifier: identifier) }

  @Test func chinesePhoneGetsChineseModel() {
    let best = DictationSpeechLocale.best(
      in: [locale("en-US"), locale("zh-CN")],
      candidates: [locale("zh-Hans-CN"), locale("en-US")]
    )
    #expect(best?.identifier(.bcp47) == "zh-CN")
  }

  @Test func simplifiedChinesePrefersTheSimplifiedModel() {
    let best = DictationSpeechLocale.best(
      in: [locale("en-US"), locale("zh-TW"), locale("zh-CN")],
      candidates: [locale("zh-Hans-CN"), locale("en-US")]
    )
    #expect(best?.identifier(.bcp47) == "zh-CN")
  }

  @Test func traditionalChinesePrefersTheTraditionalModel() {
    let best = DictationSpeechLocale.best(
      in: [locale("en-US"), locale("zh-CN"), locale("zh-TW")],
      candidates: [locale("zh-Hant-TW"), locale("en-US")]
    )
    #expect(best?.identifier(.bcp47) == "zh-TW")
  }

  @Test func exactTagWins() {
    let best = DictationSpeechLocale.best(
      in: [locale("en-US"), locale("fr-FR")],
      candidates: [locale("fr-FR"), locale("en-US")]
    )
    #expect(best?.identifier(.bcp47) == "fr-FR")
  }

  @Test func unsupportedPreferredLanguageFallsBackToEnglish() {
    let best = DictationSpeechLocale.best(
      in: [locale("en-US")],
      candidates: [locale("de-DE"), locale("en-US")]
    )
    #expect(best?.identifier(.bcp47) == "en-US")
  }

  @Test func noSupportedMatchOrEnglishReturnsNil() {
    let best = DictationSpeechLocale.best(
      in: [locale("ja-JP")],
      candidates: [locale("de-DE")]
    )
    #expect(best == nil)
  }
}
