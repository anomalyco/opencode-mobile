import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct MediaCarouselTests {
  // MARK: - Experimental flag

  @Test func mediaCarouselFlagIsOffByDefaultAndTogglesCleanly() {
    let suiteName = "media-carousel-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    withDependencies {
      $0.defaultAppStorage = defaults
    } operation: {
      #expect(ExperimentalFeature.mediaCarousel.rawValue == "media-carousel")
      #expect(ExperimentalFeature.mediaCarousel.group == .transcript)
      #expect(ExperimentalFeature.mediaCarousel.joinsAll)
      #expect(ExperimentalFeatures.liveValue(.mediaCarousel) == false)
      #expect(ExperimentalFeature.mediaCarousel.isActive(false) == false)

      @Shared(.experimental(.mediaCarousel)) var enabled
      #expect(enabled == false)
      $enabled.withLock { $0 = true }
      #if APP_STORE
      #expect(ExperimentalFeatures.liveValue(.mediaCarousel) == false)
      #expect(ExperimentalFeature.mediaCarousel.isActive(enabled) == false)
      #else
      #expect(ExperimentalFeatures.liveValue(.mediaCarousel) == true)
      #expect(ExperimentalFeature.mediaCarousel.isActive(enabled) == true)
      #endif
      #expect(defaults.bool(forKey: "experimental-media-carousel") == true)
    }
    #expect(ExperimentalFeatures.testValue(.mediaCarousel) == false)
    #expect(ExperimentalFeatures.enabling([.mediaCarousel])(.mediaCarousel) == true)
  }

  @Test func mediaCarouselTunablesRegisterExpectedKeysAndDefaults() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    MediaCarouselTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    #expect(keys.contains("transcript.carousel.cardHeight"))
    #expect(keys.contains("transcript.carousel.cardCornerRadius"))
    #expect(keys.contains("transcript.carousel.cardSpacing"))
    #expect(keys.contains("transcript.carousel.minCardWidth"))
    #expect(keys.contains("transcript.carousel.maxCardWidth"))
    #expect(MediaCarouselTunables.cardHeight.read(store) == 260)
    #expect(MediaCarouselTunables.cardCornerRadius.read(store) == 12)
    #expect(MediaCarouselTunables.cardSpacing.read(store) == 8)
    #expect(MediaCarouselTunables.minCardWidth.read(store) == 140)
    #expect(MediaCarouselTunables.maxCardWidth.read(store) == 300)
    #expect(MediaCarouselLayout.defaultCardHeight == MediaCarouselTunables.cardHeight.defaultValue)
    #expect(MediaCarouselLayout.cardThumbnailLongEdge == 960)
  }

  // MARK: - Card width & aspect clamping math

  @Test func carouselCardWidthClampsPortraitSquareLandscapeAndInvalidAspects() {
    let viewport: CGFloat = 430 // iPhone 17 Pro Max width; 0.78 * 430 = 335.4 -> cap 300

    // Portrait 9:16 (0.5625 * 260 = 146.25, inside [140, 300])
    let portrait = MediaCarouselLayout.cardWidth(aspect: 9.0 / 16.0, viewportWidth: viewport)
    #expect(abs(portrait - 146.25) < 0.01)

    // Ultra-tall portrait (0.1 * 260 = 26 -> clamped up to 140)
    let ultraTall = MediaCarouselLayout.cardWidth(aspect: 0.1, viewportWidth: viewport)
    #expect(ultraTall == 140)

    // Square 1:1 (1.0 * 260 = 260, inside [140, 300])
    let square = MediaCarouselLayout.cardWidth(aspect: 1.0, viewportWidth: viewport)
    #expect(square == 260)

    // Landscape 16:9 (1.778 * 260 = 462.2 -> clamped down to 300)
    let landscape = MediaCarouselLayout.cardWidth(aspect: 16.0 / 9.0, viewportWidth: viewport)
    #expect(landscape == 300)

    // Panorama 5:1 -> clamped down to 300
    let panorama = MediaCarouselLayout.cardWidth(aspect: 5.0, viewportWidth: viewport)
    #expect(panorama == 300)

    // Missing / zero / negative / non-finite aspects fall back to square (260)
    #expect(MediaCarouselLayout.cardWidth(aspect: nil, viewportWidth: viewport) == 260)
    #expect(MediaCarouselLayout.cardWidth(aspect: 0, viewportWidth: viewport) == 260)
    #expect(MediaCarouselLayout.cardWidth(aspect: -1.5, viewportWidth: viewport) == 260)
    #expect(MediaCarouselLayout.cardWidth(aspect: .nan, viewportWidth: viewport) == 260)
    #expect(MediaCarouselLayout.cardWidth(aspect: .infinity, viewportWidth: viewport) == 260)
  }

  @Test func carouselCardWidthRespectsNarrowViewportPeekingCap() {
    // 320 pt viewport -> 320 * 0.78 = 249.6 pt (< 300 maxWidth) so next card still peeks
    let landscape = MediaCarouselLayout.cardWidth(aspect: 16.0 / 9.0, viewportWidth: 320)
    #expect(abs(landscape - 249.6) < 0.01)

    // Square on 320 pt viewport (260 > 249.6 -> clamped to 249.6)
    let square = MediaCarouselLayout.cardWidth(aspect: 1.0, viewportWidth: 320)
    #expect(abs(square - 249.6) < 0.01)

    // Degenerate narrow viewport (< minWidth) never inverts lower > upper
    let tiny = MediaCarouselLayout.cardWidth(aspect: 1.0, viewportWidth: 100)
    #expect(abs(tiny - 78) < 0.01)
  }

  // MARK: - Filmstrip geometry & scrubbing math

  @Test func filmstripCenterOffsetsCenterActiveAndSeparateNeighbors() {
    #expect(MediaFilmstripMath.centerOffset(for: 2, selectedIndex: 2) == 0)

    let expectedFirst = MediaFilmstripMath.activeWidth / 2
      + MediaFilmstripMath.activeSideGap
      + MediaFilmstripMath.inactiveWidth / 2
    #expect(MediaFilmstripMath.centerOffset(for: 3, selectedIndex: 2) == expectedFirst)
    #expect(MediaFilmstripMath.centerOffset(for: 1, selectedIndex: 2) == -expectedFirst)

    let expectedSecond = expectedFirst + MediaFilmstripMath.scrubStep
    #expect(MediaFilmstripMath.centerOffset(for: 4, selectedIndex: 2) == expectedSecond)
    #expect(MediaFilmstripMath.centerOffset(for: 0, selectedIndex: 2) == -expectedSecond)
  }

  @Test func filmstripInteractiveBoundsCoverRenderedExtentOnly() {
    // 2-page strip on a 430 pt screen with page 0 selected leaves empty margin on both sides
    let bounds = MediaFilmstripMath.interactiveHorizontalBounds(selectedIndex: 0, count: 2, viewportWidth: 430)
    #expect(bounds != nil)
    if let bounds {
      let centerX: CGFloat = 215
      #expect(bounds.contains(centerX))
      #expect(bounds.contains(centerX + MediaFilmstripMath.centerOffset(for: 1, selectedIndex: 0)))
      // Far left and far right empty space pass taps/gestures through
      #expect(!bounds.contains(10))
      #expect(!bounds.contains(420))
    }

    // Wide strip clamps cleanly to [0, viewportWidth]
    let wide = MediaFilmstripMath.interactiveHorizontalBounds(selectedIndex: 10, count: 25, viewportWidth: 430)
    #expect(wide == 0...430)

    // Empty or invalid viewport returns nil
    #expect(MediaFilmstripMath.interactiveHorizontalBounds(selectedIndex: 0, count: 0, viewportWidth: 430) == nil)
    #expect(MediaFilmstripMath.interactiveHorizontalBounds(selectedIndex: 0, count: 2, viewportWidth: 0) == nil)
  }

  @Test func filmstripScrubMapsDragTranslationToClampedPageIndices() {
    let step = MediaFilmstripMath.scrubStep

    // Small drag stays on startIndex with direct residual shift
    let smallLeft = MediaFilmstripMath.scrubPosition(startIndex: 2, translationX: -step * 0.3, count: 6)
    #expect(smallLeft.index == 2)
    #expect(abs(smallLeft.residualOffset - (-step * 0.3)) < 0.01)

    // Crossing midpoint advances to next page
    let nextPage = MediaFilmstripMath.scrubPosition(startIndex: 2, translationX: -step * 1.0, count: 6)
    #expect(nextPage.index == 3)
    #expect(abs(nextPage.residualOffset) < 0.01)

    // Dragging right moves backward
    let prevPage = MediaFilmstripMath.scrubPosition(startIndex: 2, translationX: step * 2.0, count: 6)
    #expect(prevPage.index == 0)
    #expect(abs(prevPage.residualOffset) < 0.01)

    // Overscrolling past start clamps to 0 with positive rubber-band offset
    let beforeStart = MediaFilmstripMath.scrubPosition(startIndex: 0, translationX: step * 3, count: 6)
    #expect(beforeStart.index == 0)
    #expect(beforeStart.residualOffset > 0 && beforeStart.residualOffset < 28)

    // Overscrolling past end clamps to count - 1 with negative rubber-band offset
    let pastEnd = MediaFilmstripMath.scrubPosition(startIndex: 5, translationX: -step * 3, count: 6)
    #expect(pastEnd.index == 5)
    #expect(pastEnd.residualOffset < 0 && pastEnd.residualOffset > -28)
  }

  @Test func filmstripTapHitTestsActiveNeighborsAndEmptyMargin() {
    #expect(MediaFilmstripMath.indexAt(offsetFromCenter: 0, selectedIndex: 2, count: 5) == 2)
    let rightNeighborCenter = MediaFilmstripMath.centerOffset(for: 3, selectedIndex: 2)
    #expect(MediaFilmstripMath.indexAt(offsetFromCenter: rightNeighborCenter, selectedIndex: 2, count: 5) == 3)
    let leftNeighborCenter = MediaFilmstripMath.centerOffset(for: 0, selectedIndex: 2)
    #expect(MediaFilmstripMath.indexAt(offsetFromCenter: leftNeighborCenter, selectedIndex: 2, count: 5) == 0)
    // Beyond last item returns nil
    #expect(MediaFilmstripMath.indexAt(offsetFromCenter: 500, selectedIndex: 2, count: 5) == nil)
    #expect(MediaFilmstripMath.indexAt(offsetFromCenter: -500, selectedIndex: 2, count: 5) == nil)
  }

  @Test func filmstripScrubTrackerDeduplicatesBoundaryCrossings() {
    let step = MediaFilmstripMath.scrubStep
    var tracker = MediaFilmstripScrubTracker()
    tracker.begin(at: 1, count: 5)

    // Sub-threshold movement emits no crossing
    let move1 = tracker.update(translationX: -step * 0.25, count: 5)
    #expect(move1.index == 1)
    #expect(move1.didCrossBoundary == false)

    // Crossing into index 2 emits once
    let move2 = tracker.update(translationX: -step * 0.75, count: 5)
    #expect(move2.index == 2)
    #expect(move2.didCrossBoundary == true)

    // Continuing inside index 2 does NOT emit again
    let move3 = tracker.update(translationX: -step * 1.2, count: 5)
    #expect(move3.index == 2)
    #expect(move3.didCrossBoundary == false)

    // Crossing into index 3 emits once
    let move4 = tracker.update(translationX: -step * 1.8, count: 5)
    #expect(move4.index == 3)
    #expect(move4.didCrossBoundary == true)

    // Overscrolling past the final index clamps and emits only once when landing on 4
    let move5 = tracker.update(translationX: -step * 5.0, count: 5)
    #expect(move5.index == 4)
    #expect(move5.didCrossBoundary == true)

    let move6 = tracker.update(translationX: -step * 8.0, count: 5)
    #expect(move6.index == 4)
    #expect(move6.didCrossBoundary == false)

    tracker.end()
    #expect(tracker.isActive == false)
  }

  @Test func filmstripIsForEveryoneWithMoreThanOnePage() {
    #expect(ExperimentalFeatures.testValue(.mediaCarousel) == false)
    #expect(FullscreenViewer.showsFilmstrip(pages: 2, isCompactHeight: false))
    #expect(!FullscreenViewer.showsFilmstrip(pages: 1, isCompactHeight: false))
    #expect(!FullscreenViewer.showsFilmstrip(pages: 12, isCompactHeight: true), "A phone on its side has no room for it")
  }

  @Test func aThrownFilmstripLandsWhereItsSpeedTakesIt() throws {
    let step = MediaFilmstripMath.scrubStep
    func landing(_ start: Int, _ translation: CGFloat = 0, _ velocity: CGFloat, count: Int = 1_000) -> Int? {
      MediaFilmstripMath.flingIndex(startIndex: start, translationX: translation, velocityX: velocity, count: count)
    }
    // Thrown left, it goes on to later pages; right, to earlier ones.
    #expect(landing(10, 0, -1_000) == 26)
    #expect(landing(500, step * 2, 1_000) == 482)
    #expect(landing(990, 0, -6_000) == 999)
    #expect(landing(10, 0, -80) == nil, "Let go, not thrown")
    #expect(landing(0, 0, 2_000) == nil, "Already at that end")
    #expect(landing(0, 0, -2_000, count: 1) == nil)
    #expect(landing(3, 0, .nan) == nil)

    let target = MediaFilmstripMath.translation(to: 26, from: 10)
    #expect(target == -16 * step)
    let fling = MediaFilmstripFling(start: 0, target: target, velocity: -1_000)
    #expect(fling.translation(at: 0) == 0)
    // It leaves at the finger's speed and only slows from there.
    let first = fling.translation(at: 0.01) - fling.translation(at: 0)
    let second = fling.translation(at: 0.02) - fling.translation(at: 0.01)
    #expect(abs(first / 0.01 + 1_000) < 20)
    #expect(abs(second) < abs(first))
    #expect(!fling.hasArrived(at: 0.1))
    #expect(fling.hasArrived(at: 3))
    #expect(MediaFilmstripMath.scrubPosition(startIndex: 10, translationX: fling.translation(at: 3), count: 1_000).index == 26)
  }

  @Test func onlyAStepToThePageBesideItSlides() {
    func turn(_ old: Int?, _ new: Int, scrubbing: Bool = false, reduced: Bool = false) -> MediaPagerTurn {
      .from(old, to: new, isScrubbing: scrubbing, reducesMotion: reduced)
    }
    #expect(turn(4, 5) == .forward)
    #expect(turn(4, 3) == .backward)
    #expect(turn(4, 4) == .none)
    #expect(turn(4, 300) == .jump)
    #expect(turn(nil, 4) == .jump, "Its page was removed")
    #expect(turn(4, 5, scrubbing: true) == .jump)
    #expect(turn(4, 5, reduced: true) == .jump)
  }

  @Test func filmstripVisibleIndicesStayBoundedForLargeGalleries() {
    let range = MediaFilmstripMath.visibleIndices(selectedIndex: 50, count: 200, viewportWidth: 430)
    #expect(range.contains(50))
    #expect(range.count < 40)
    #expect(range.lowerBound >= 0)
    #expect(range.upperBound <= 200)
  }

  @Test func filmstripAccessibilityValueReflectsKindAndTitle() {
    let imagePage = TranscriptImagePreview.Page(id: "img", image: nil, label: "Image 1 of 3")
    var videoPage = TranscriptImagePreview.Page(id: "vid", image: nil, label: "Image 2 of 3")
    videoPage.isVideo = true
    let namedPage = TranscriptImagePreview.Page(id: "named", image: nil, label: "render.png", name: "render.png")
    let pages = [imagePage, videoPage, namedPage]

    #expect(MediaFilmstripScrubber.accessibilityValue(pages: pages, selectedIndex: 0) == "Image 1 of 3")
    #expect(MediaFilmstripScrubber.accessibilityValue(pages: pages, selectedIndex: 1) == "Video 2 of 3")
    #expect(MediaFilmstripScrubber.accessibilityValue(pages: pages, selectedIndex: 2) == "render.png, 3 of 3")
  }

  // MARK: - FullscreenViewerFeature filmstrip scrubbing & tap haptics

  @Test func fullscreenViewerFilmstripScrubAndTapUpdateSelectedPageAndPlaySelectionHaptic() async {
    let image1 = Self.solidImage(color: .systemIndigo)
    let image2 = Self.solidImage(color: .systemTeal)
    let image3 = Self.solidImage(color: .systemOrange)
    let preview = TranscriptImagePreview(
      id: "p1",
      pages: [
        .init(id: "p1", image: image1, label: "One"),
        .init(id: "p2", image: image2, label: "Two"),
        .init(id: "p3", image: image3, label: "Three"),
      ]
    )
    let played = LockIsolated<[String]>([])
    let prepared = LockIsolated<[String]>([])

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview, isShowingControls: true)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = HapticsClient(
        play: { haptic in played.withValue { $0.append(haptic.rawValue) } },
        prepare: { haptic in prepared.withValue { $0.append(haptic.rawValue) } }
      )
    }

    await store.send(.filmstripScrubBegan) { $0.isScrubbingFilmstrip = true }
    #expect(prepared.value == ["selection"])

    await store.send(.filmstripScrubbed("p2")) {
      $0.selectedID = "p2"
    }
    #expect(played.value == ["selection"])

    // Duplicate scrub to the already-selected page is a no-op and plays no haptic
    await store.send(.filmstripScrubbed("p2"))
    #expect(played.value == ["selection"])
    await store.send(.filmstripScrubEnded) { $0.isScrubbingFilmstrip = false }

    // Tapping a different thumbnail jumps to it and plays selection once
    await store.send(.filmstripTapped("p3")) {
      $0.selectedID = "p3"
    }
    #expect(played.value == ["selection", "selection"])

    // Tapping the already-selected page or unknown ID plays nothing
    await store.send(.filmstripTapped("p3"))
    await store.send(.filmstripTapped("unknown"))
    #expect(played.value == ["selection", "selection"])

    // Turning the page itself stays quiet
    await store.send(.pageSelected("p1")) {
      $0.selectedID = "p1"
    }
    #expect(played.value == ["selection", "selection"])
  }

  @Test func pagesTheFilmstripPassesLoadNothing() async {
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let hashes = ["a", "b", "c", "d"].map { String(repeating: $0, count: 64) }
    let pages = hashes.map { TranscriptImagePreview.Page(id: $0, image: nil, label: "Image", mediaHash: $0) }
    let first = TranscriptImagePreview.Page(id: "open", image: Self.solidImage(color: .systemBlue), label: "Open")
    let reads = LockIsolated<[String]>([])
    let clock = TestClock()
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: .init(id: "open", pages: [first] + pages, server: server))) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.mediaReferenceClient.load = { _, hash in
        reads.withValue { $0.append(hash) }
        return .unavailable
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.filmstripScrubBegan)
    for hash in hashes.prefix(3) {
      await store.send(.filmstripScrubbed(hash))
      await clock.advance(by: .milliseconds(60))
    }
    #expect(reads.value.isEmpty)
    // It rests on the third: that one loads, still under the finger.
    await clock.advance(by: .milliseconds(60))
    await store.receive(\.mediaLoaded)
    #expect(reads.value == [hashes[2]])
    // Let go on the fourth, it loads at once, and only once.
    await store.send(.filmstripScrubbed(hashes[3]))
    await store.send(.filmstripScrubEnded)
    await store.receive(\.mediaLoaded)
    await clock.advance(by: .seconds(1))
    #expect(reads.value == [hashes[2], hashes[3]])
    await store.finish()
  }

  private static func solidImage(color: UIColor, size: CGSize = CGSize(width: 40, height: 40)) -> UIImage {
    UIGraphicsImageRenderer(size: size).image { ctx in
      color.setFill()
      ctx.fill(CGRect(origin: .zero, size: size))
    }
  }
}