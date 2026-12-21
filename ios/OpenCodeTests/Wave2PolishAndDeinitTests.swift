import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

private nonisolated enum Wave2TaskLocalProbe {
  @TaskLocal static var active = false
}

@MainActor
struct Wave2PolishAndDeinitTests {
  // MARK: - nonisolated deinit coverage (swiftlang/swift#88036)

  @Test func targetMainActorClassesDeclareNonisolatedDeinit() throws {
    let root = try resolveRepoRoot()
    let expectations: [(path: String, declaration: String, requiredBody: String)] = [
      ("OpenCode/Drawer/DrawerLiftedRow.swift", "final class DrawerLiftedRow", "nonisolated deinit {}"),
      ("OpenCode/Drawer/DrawerDragDiagnostics.swift", "final class DrawerDragDiagnostics", "nonisolated deinit {}"),
      ("OpenCode/Transcript/TranscriptMarkHandoff.swift", "final class TranscriptMarkHandoff", "nonisolated deinit { deadline?.cancel() }"),
      ("OpenCode/Transcript/AgentMessageReveal.swift", "final class TranscriptAgentMessageReveal", "nonisolated deinit {}"),
      ("OpenCode/Drawer/SessionKeyboardShortcuts.swift", "private final class LiveBridge", "nonisolated deinit {}"),
    ]
    for item in expectations {
      let source = try String(contentsOf: root.appending(path: item.path), encoding: .utf8)
      let body = try #require(
        Self.typeBody(after: item.declaration, in: source),
        "Could not locate \(item.declaration) in \(item.path)"
      )
      #expect(
        body.contains(item.requiredBody),
        "Expected \(item.requiredBody) inside \(item.declaration) in \(item.path)"
      )
    }
  }

  @Test func nonSingletonClassesDeinitCleanlyInsideTaskLocal() async {
    var diagnostics: DrawerDragDiagnostics? = DrawerDragDiagnostics(isEnabled: false)
    weak var weakDiagnostics = diagnostics
    Wave2TaskLocalProbe.$active.withValue(true) { diagnostics = nil }
    #expect(weakDiagnostics == nil)

    var reveal: TranscriptAgentMessageReveal? = TranscriptAgentMessageReveal()
    weak var weakReveal = reveal
    _ = reveal?.arrive("msg_1", at: 1)
    Wave2TaskLocalProbe.$active.withValue(true) { reveal = nil }
    #expect(weakReveal == nil)

    let clock = TestClock()
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let list = UICollectionView(frame: host.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    host.addSubview(list)
    let picture = UIView(frame: host.bounds)
    var finished = false
    var handoff: TranscriptMarkHandoff? = TranscriptMarkHandoff(
      picture: picture,
      owner: picture,
      frame: list.bounds,
      collectionView: list,
      hold: 0.2,
      clock: clock
    )
    handoff?.onFinish = { finished = true }
    await Task.yield()
    weak var weakHandoff = handoff
    Wave2TaskLocalProbe.$active.withValue(true) { handoff = nil }
    #expect(weakHandoff == nil)
    await clock.advance(by: .seconds(5))
    #expect(!finished)
  }

  // MARK: - Theme diff fill routing after pruning dead ThemeVariant fields

  @Test func themeDiffFillsResolveThroughGlassVariantFields() {
    for theme in AppTheme.allCases where theme != .system {
      let definition = ThemePalette.definition(for: theme)
      for style in [UIUserInterfaceStyle.light, .dark] {
        let traits = UITraitCollection(mutations: { mutable in
          mutable.userInterfaceStyle = style
          mutable.accessibilityContrast = .normal
          mutable.appTheme = theme
        })
        let variant = definition.variant(isDark: style == .dark)
        #expect(ThemePalette.uiDiffAddedFill.resolvedColor(with: traits) == variant.glassDiffAddedFill.uiColor)
        #expect(ThemePalette.uiDiffRemovedFill.resolvedColor(with: traits) == variant.glassDiffRemovedFill.uiColor)
      }
    }
  }

  // MARK: - ResonanceTouchHaptics

  @Test func resonanceTouchHapticsInitializesWithoutTextureSpeedAndReportsRawSpeed() {
    var haptics = ResonanceTouchHaptics(crossGap: 0.05)
    let start = haptics.began(at: .zero, time: 1.0, probe: .init(strength: 0.5, crest: 0))
    #expect(start == [.touchDown(strength: 0.5)])

    // Binary-exact intervals avoid floating-point rounding drift in raw speed.
    let drag = haptics.moved(to: CGPoint(x: 100, y: 0), time: 1.25, probe: .init(strength: 0.75, crest: 1))
    #expect(drag == [.drag(speed: 400, strength: 0.75), .crossed(strength: 0.75)])

    let throttled = haptics.moved(to: CGPoint(x: 110, y: 0), time: 1.28125, probe: .init(strength: 0.75, crest: 2))
    #expect(throttled == [.drag(speed: 320, strength: 0.75)])
  }

  // MARK: - DrawerSearchPill ratchet removal

  @Test func drawerSearchPillUsesHapticModifierInsteadOfViewDependency() throws {
    let root = try resolveRepoRoot()
    let pillSource = try String(contentsOf: root.appending(path: "OpenCode/Drawer/DrawerSearchPill.swift"), encoding: .utf8)
    #expect(!pillSource.contains("@Dependency(\\.haptics)"))
    #expect(pillSource.contains(".haptic(.cancel, trigger: cancelHapticCount)"))

    let ratchetSource = try String(contentsOf: root.appending(path: "scripts/ratchets.d/OpenCode-Drawer.txt"), encoding: .utf8)
    #expect(!ratchetSource.contains("DrawerSearchPill.swift"))
  }

  // MARK: - ResonanceCommandButton structured hold task

  @Test func resonanceCommandButtonUsesGenerationTaskInsteadOfUnstructuredTask() throws {
    let root = try resolveRepoRoot()
    let source = try String(contentsOf: root.appending(path: "OpenCode/Settings/Onboarding/ResonanceParts.swift"), encoding: .utf8)
    let body = try #require(Self.typeBody(after: "struct ResonanceCommandButton: View", in: source))
    #expect(!body.contains("Task {"))
    #expect(body.contains(".task(id: copyGeneration)"))
  }

  #if !APP_STORE
  // MARK: - PlaygroundFixtureEngine image cache key

  @Test func playgroundFixtureImageCacheKeyDistinguishesSameIndexAtDifferentSizes() throws {
    let index = 91_007
    let smallKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 320, height: 240)
    let largeKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 420, height: 280)
    let tallKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 320, height: 280)
    let otherIndexKey = PlaygroundFixtureEngine.CacheKey(index: index + 1, width: 320, height: 240)
    let fractionalWidthKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 320.4, height: 240)
    let otherFractionalWidthKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 320.2, height: 240)
    let fractionalHeightKey = PlaygroundFixtureEngine.CacheKey(index: index, width: 320, height: 240.4)

    #expect(smallKey != largeKey)
    #expect(smallKey != tallKey)
    #expect(smallKey != otherIndexKey)
    #expect(smallKey != fractionalWidthKey)
    #expect(smallKey != fractionalHeightKey)
    #expect(fractionalWidthKey != otherFractionalWidthKey)
    #expect(smallKey == PlaygroundFixtureEngine.CacheKey(index: index, width: 320, height: 240))
    #expect(fractionalWidthKey == PlaygroundFixtureEngine.CacheKey(index: index, width: 320.4, height: 240))

    defer {
      PlaygroundFixtureEngine.imageCache.withLock { cache in
        cache.removeValue(forKey: smallKey)
        cache.removeValue(forKey: largeKey)
        cache.removeValue(forKey: tallKey)
        cache.removeValue(forKey: otherIndexKey)
        cache.removeValue(forKey: fractionalWidthKey)
        cache.removeValue(forKey: otherFractionalWidthKey)
        cache.removeValue(forKey: fractionalHeightKey)
      }
    }

    let smallData = PlaygroundFixtureEngine.fixturePNG(index: index, width: 320, height: 240)
    let largeData = PlaygroundFixtureEngine.fixturePNG(index: index, width: 420, height: 280)
    let fractionalData = PlaygroundFixtureEngine.fixturePNG(index: index, width: 320.4, height: 240)
    #expect(smallData != largeData)
    #expect(fractionalData != smallData)

    let smallImage = try #require(UIImage(data: smallData))
    let largeImage = try #require(UIImage(data: largeData))
    #expect(smallImage.size == CGSize(width: 320, height: 240))
    #expect(largeImage.size == CGSize(width: 420, height: 280))

    let cachedSmall = PlaygroundFixtureEngine.fixturePNG(index: index, width: 320, height: 240)
    #expect(cachedSmall == smallData)
    #expect(PlaygroundFixtureEngine.imageCache.withLock { $0[fractionalWidthKey] } == fractionalData)
  }

  // MARK: - OnboardingPlaygroundView wiped page visibility

  @Test func onboardingPlaygroundShowsWipedPageOnlyWhileActiveWipeCarriesIt() {
    #expect(OnboardingPlaygroundView.showsPage(.connected, phase: .session, wipes: true, wipedPage: .connected))
    #expect(!OnboardingPlaygroundView.showsPage(.connected, phase: .session, wipes: true, wipedPage: nil))
    #expect(!OnboardingPlaygroundView.showsPage(.connected, phase: .session, wipes: false, wipedPage: .connected))
    #expect(!OnboardingPlaygroundView.showsPage(.welcome, phase: .session, wipes: true, wipedPage: .connected))
    #expect(OnboardingPlaygroundView.showsPage(.connected, phase: .connected, wipes: true, wipedPage: nil))
  }
  #endif

  private static func typeBody(after declaration: String, in source: String) -> String? {
    guard let startRange = source.range(of: declaration),
          let openBrace = source[startRange.upperBound...].firstIndex(of: "{")
    else { return nil }
    var depth = 0
    var cursor = openBrace
    while cursor < source.endIndex {
      let ch = source[cursor]
      if ch == "{" { depth += 1 }
      else if ch == "}" {
        depth -= 1
        if depth == 0 {
          return String(source[openBrace...cursor])
        }
      }
      cursor = source.index(after: cursor)
    }
    return nil
  }
}
