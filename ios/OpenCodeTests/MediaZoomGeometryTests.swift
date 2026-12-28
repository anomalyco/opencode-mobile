import AVFoundation
import ComposableArchitecture
import CoreGraphics
import Testing
import UIKit
@testable import OpenCode

struct MediaZoomGeometryTests {
  let page = CGSize(width: 440, height: 956)

  private func close(_ a: CGSize, _ b: CGSize) -> Bool {
    abs(a.width - b.width) < 0.001 && abs(a.height - b.height) < 0.001
  }

  @Test
  func fitsTheWholeImageInsideThePage() {
    // Landscape: as wide as the page.
    #expect(close(MediaZoomGeometry.fittedSize(CGSize(width: 120, height: 90), in: page), CGSize(width: 440, height: 330)))
    // A tall screenshot: as tall as the page.
    #expect(close(MediaZoomGeometry.fittedSize(CGSize(width: 1000, height: 4000), in: page), CGSize(width: 239, height: 956)))
    #expect(MediaZoomGeometry.fittedSize(.zero, in: page) == .zero)
    #expect(MediaZoomGeometry.fittedSize(CGSize(width: 10, height: 10), in: .zero) == .zero)
  }

  @Test
  func centresContentSmallerThanThePage() {
    let insets = MediaZoomGeometry.centeringInsets(content: CGSize(width: 440, height: 330), bounds: page)
    #expect(insets == UIEdgeInsets(top: 313, left: 0, bottom: 313, right: 0))
    // Zoomed past the page along both axes: no insets, the edges are the image's.
    #expect(MediaZoomGeometry.centeringInsets(content: CGSize(width: 1300, height: 1000), bounds: page) == .zero)
    // Pinched below fit, it stays centred.
    let pinched = MediaZoomGeometry.centeringInsets(content: CGSize(width: 220, height: 165), bounds: page)
    #expect(pinched == UIEdgeInsets(top: 395.5, left: 110, bottom: 395.5, right: 110))
  }

  @Test
  func zoomsFarEnoughToSeeThePixels() {
    // A 12 MP photo on a 3× screen: one image pixel per screen pixel at
    // about 3×, so it zooms to twice that.
    let fitted = CGSize(width: 440, height: 330)
    #expect(abs(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 4032, height: 3024), fitted: fitted, displayScale: 3) - 6.109) < 0.01)
    // A small image still zooms a useful way.
    #expect(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 120, height: 90), fitted: fitted, displayScale: 3) == MediaZoomGeometry.smallestMaximumScale)
    #expect(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 120, height: 90), fitted: .zero, displayScale: 3) == MediaZoomGeometry.smallestMaximumScale)
  }

  @Test
  func doubleTapFillsThePageOrZoomsFurther() {
    // Bars above and below: zoom until it fills the page's height.
    let landscape = MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 330), bounds: page, maximum: 6)
    #expect(abs(landscape - 956.0 / 330) < 0.001)
    // Already fills it: zoom in a set amount.
    #expect(MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 900), bounds: page, maximum: 6) == MediaZoomGeometry.doubleTapScale)
    // Never past the maximum.
    #expect(MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 40), bounds: page, maximum: 6) == 6)
  }

  @Test
  func doubleTapZoomsAboutTheTapKeptInsideTheImage() {
    let content = CGSize(width: 440, height: 900)
    // In the middle: centred on the tap.
    let middle = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 220, y: 450), scale: 2, bounds: page, content: content)
    #expect(middle == CGRect(x: 110, y: 211, width: 220, height: 478))
    // Near a corner: slid back inside, so no empty space shows.
    let corner = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 10, y: 890), scale: 2, bounds: page, content: content)
    #expect(corner == CGRect(x: 0, y: 422, width: 220, height: 478))
    // Taller than the image at that scale: centred on the image vertically.
    let short = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 400, y: 10), scale: 2, bounds: page, content: CGSize(width: 440, height: 330))
    #expect(short == CGRect(x: 220, y: -74, width: 220, height: 478))
  }

  @Test
  func keepsAPointCentredWithinTheEdges() {
    let content = CGSize(width: 1320, height: 990)
    let offset = MediaZoomGeometry.contentOffset(centering: CGPoint(x: 660, y: 495), bounds: page, content: content, insets: .zero)
    #expect(offset == CGPoint(x: 440, y: 17))
    // A point near an edge can't pull empty space in.
    let edge = MediaZoomGeometry.contentOffset(centering: CGPoint(x: 1300, y: 0), bounds: page, content: content, insets: .zero)
    #expect(edge == CGPoint(x: 880, y: 0))
    // Narrower than the page: held by its centring inset.
    let narrow = MediaZoomGeometry.contentOffset(
      centering: CGPoint(x: 0, y: 500),
      bounds: page,
      content: CGSize(width: 300, height: 1200),
      insets: UIEdgeInsets(top: 0, left: 70, bottom: 0, right: 70)
    )
    #expect(narrow == CGPoint(x: -70, y: 22))
  }

  @Test
  func handsOffToThePagerOnlyFromTheEdgeItIsAt() {
    let content = CGSize(width: 1320, height: 990)
    func handsOff(_ x: CGFloat, _ translation: CGPoint) -> Bool {
      MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: x, y: 0), content: content, bounds: page, insets: .zero, translation: translation)
    }
    // At the left edge, dragging right turns back a page; dragging left pans.
    #expect(handsOff(0, CGPoint(x: 12, y: 2)))
    #expect(!handsOff(0, CGPoint(x: -12, y: 2)))
    // At the right edge, the other way round.
    #expect(handsOff(880, CGPoint(x: -12, y: 0)))
    #expect(!handsOff(880, CGPoint(x: 12, y: 0)))
    // In between, or mostly vertical, it pans.
    #expect(!handsOff(400, CGPoint(x: 12, y: 0)))
    #expect(!handsOff(0, CGPoint(x: 4, y: 12)))
    // Narrower than the page, it's at both edges.
    let narrow = UIEdgeInsets(top: 0, left: 70, bottom: 0, right: 70)
    #expect(MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: -70, y: 0), content: CGSize(width: 300, height: 1200), bounds: page, insets: narrow, translation: CGPoint(x: -10, y: 0)))
    #expect(MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: -70, y: 0), content: CGSize(width: 300, height: 1200), bounds: page, insets: narrow, translation: CGPoint(x: 10, y: 0)))
  }

  @MainActor
  @Test
  func scrollViewReportsFullScreenFittedFrameWithoutSafeAreaOffset() {
    let scroll = MediaZoomScrollView(frame: CGRect(origin: .zero, size: page))
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 440, height: 330))
    let image = renderer.image { ctx in
      UIColor.systemBlue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 440, height: 330))
    }
    var reported: CGRect?
    scroll.onFrame = { reported = $0 }
    scroll.image = image
    scroll.layoutIfNeeded()
    #expect(reported == CGRect(x: 0, y: 313, width: 440, height: 330))
  }

  @Test
  func aThumbnailAndItsOriginalAreOneShape() {
    #expect(MediaZoomGeometry.isSameShape(CGSize(width: 1280, height: 853), CGSize(width: 6000, height: 4000)))
    #expect(!MediaZoomGeometry.isSameShape(CGSize(width: 1280, height: 853), CGSize(width: 4000, height: 6000)))
    #expect(!MediaZoomGeometry.isSameShape(.zero, CGSize(width: 10, height: 10)))
  }

  @MainActor
  @Test
  func anOriginalSharpensAZoomedPhotoWithoutMovingIt() {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    func picture(_ width: CGFloat, _ height: CGFloat) -> UIImage {
      UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in }
    }
    let scroll = MediaZoomScrollView(frame: CGRect(origin: .zero, size: page))
    var zooms: [Bool] = []
    scroll.onZoomChange = { zooms.append($0) }
    scroll.image = picture(440, 330)
    scroll.layoutIfNeeded()
    scroll.setZoomScale(3, animated: false)
    scroll.contentOffset = CGPoint(x: 300, y: 20)
    #expect(zooms == [true])

    let original = picture(1760, 1320)
    scroll.image = original
    scroll.layoutIfNeeded()
    #expect(scroll.imageView.image === original)
    #expect(scroll.zoomScale == 3)
    #expect(scroll.contentOffset == CGPoint(x: 300, y: 20))
    #expect(zooms == [true])

    // Another shape is another picture: it starts whole.
    scroll.image = picture(400, 400)
    scroll.layoutIfNeeded()
    #expect(scroll.zoomScale == 1)
    #expect(abs(scroll.imageView.frame.width - 440) < 0.001)
    #expect(abs(scroll.imageView.frame.height - 440) < 0.001)
    #expect(zooms == [true, false])
  }

  @MainActor
  @Test
  func aVideoZoomsLikeAPhotoOnceItsShapeIsKnown() {
    let scroll = MediaZoomScrollView(frame: CGRect(origin: .zero, size: page))
    var reported: CGRect?
    scroll.onFrame = { reported = $0 }
    let surface = PlayerLayerView()
    scroll.video = surface
    scroll.layoutIfNeeded()
    #expect(reported?.size == CGSize(width: 440, height: 247.5), "16:9 until the player says")
    #expect(abs((reported?.midY ?? 0) - page.height / 2) < 0.5, "Centred, to the nearest pixel")
    scroll.videoSize = CGSize(width: 1080, height: 1080)
    scroll.layoutIfNeeded()
    #expect(reported == CGRect(x: 0, y: 258, width: 440, height: 440))
    #expect(surface.frame == scroll.imageView.bounds)
    scroll.setZoomScale(2, animated: false)
    #expect(reported?.width == 880)
  }
}

@MainActor
struct FullscreenViewerFeatureTests {
  private static func sampleImage(color: UIColor = .systemBlue) -> UIImage {
    UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
    }
  }

  @Test
  func controlsStartHiddenAndToggleOnTap() async {
    let image = Self.sampleImage()
    let preview = TranscriptImagePreview(id: "img-1", image: image, label: "Tool image 1 of 1")
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }

    #expect(!store.state.isShowingControls)
    await store.send(.imageTapped) {
      $0.isShowingControls = true
    }
    await store.send(.imageTapped) {
      $0.isShowingControls = false
    }
    await store.send(.closeTapped) {
      $0.isDismissed = true
    }
    #expect(haptics.value.isEmpty)
  }

  private static func pages(_ first: UIImage, _ second: UIImage) -> TranscriptImagePreview {
    TranscriptImagePreview(
      id: "img-1",
      pages: [
        .init(id: "img-1", image: first, label: "Tool image 1 of 2"),
        .init(id: "img-2", image: second, label: "Tool image 2 of 2"),
      ]
    )
  }

  @Test
  func savingShowsHowItWentAndSaysWhyItCouldNot() async {
    let first = Self.sampleImage(color: .systemBlue)
    let second = Self.sampleImage(color: .systemGreen)
    let savedImages = LockIsolated<[UIImage]>([])
    let sharedLabels = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let settings = LockIsolated(0)
    let failure = LockIsolated<MediaSaveError?>(nil)
    let clock = TestClock()

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: Self.pages(first, second))) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.continuousClock = clock
      $0.mediaExport.savePhotoImage = { image in
        if let error = failure.value { throw error }
        savedImages.withValue { $0.append(image) }
      }
      $0.mediaExport.shareImage = { _, label in sharedLabels.withValue { $0.append(label) } }
      $0.mediaExport.openSettings = { settings.withValue { $0 += 1 } }
    }

    #expect(store.state.selectedPage?.displayTitle == nil)
    await store.send(.pageSelected("img-2")) {
      $0.selectedID = "img-2"
    }
    #expect(
      TranscriptImagePreview.Page(id: "file-1", image: first, label: "lab-iso.png").displayTitle == "lab-iso.png"
    )
    #expect(
      TranscriptImagePreview.Page(id: "diag-1", image: first, label: "Diagram, Flowchart").displayTitle == nil
    )

    await store.send(.saveTapped) {
      $0.savePhase = .saving
      $0.savingPageID = "img-2"
    }
    await store.receive(.saveFinished(nil)) { $0.savePhase = .saved }
    #expect(savedImages.value.count == 1)
    #expect(savedImages.value.first === second)
    #expect(store.state.savePhase(for: "img-1") == .idle, "The checkmark is this photo's")
    await clock.advance(by: FullscreenViewerFeature.savedFeedback)
    await store.receive(.saveFeedbackEnded) {
      $0.savePhase = .idle
      $0.savingPageID = nil
    }
    #expect(haptics.value == ["success"])

    failure.setValue(.permissionDenied)
    await store.send(.saveTapped) {
      $0.savePhase = .saving
      $0.savingPageID = "img-2"
    }
    await store.receive(.saveFinished(.permissionDenied)) {
      $0.savePhase = .idle
      $0.savingPageID = nil
      $0.saveFailure = .init(isVideo: false, error: .permissionDenied)
    }
    #expect(store.state.saveFailure?.title == "Couldn’t save photo")
    #expect(haptics.value == ["success", "error"])
    await store.send(.openSettingsTapped) { $0.saveFailure = nil }
    #expect(settings.value == 1)

    await store.send(.shareTapped)
    await store.finish()
    #expect(sharedLabels.value == ["Tool image 2 of 2"])
  }

  @Test
  func photosAreGivenTheOriginalBytesNotThePicture() async {
    let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { _ in }
    let page = TranscriptImagePreview.Page(id: "shot", image: Self.sampleImage(), label: "Image", name: "shot.png", reloadBytes: bytes)
    let saved = LockIsolated<[String]>([])
    let takesBytes = LockIsolated(true)
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: .init(id: page.id, pages: [page]))) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.mediaExport.savePhotoData = { data, name in
        guard takesBytes.value else { throw MediaSaveError.failed }
        saved.withValue { $0.append("\(name ?? "") \(data == bytes)") }
      }
      $0.mediaExport.savePhotoImage = { _ in saved.withValue { $0.append("picture") } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.saveTapped)
    await store.receive(.saveFinished(nil))
    #expect(saved.value == ["shot.png true"])
    // A format Photos won't take still saves, as the picture on screen.
    takesBytes.setValue(false)
    await store.receive(.saveFeedbackEnded)
    await store.send(.saveTapped)
    await store.receive(.saveFinished(nil))
    #expect(saved.value == ["shot.png true", "picture"])
    await store.finish()
  }

  private static func moviePreview(borrowed: Bool = false) -> (preview: TranscriptImagePreview, playback: FilePlayback) {
    let playback = withDependencies {
      $0.audioSessionOwner = AudioSessionOwner()
    } operation: {
      FilePlayback(player: AVPlayer(), audio: .init(activate: { _ in }, deactivate: {}), autoplays: false, pausesInlineMedia: false)
    }
    var movie = TranscriptImagePreview.Page(id: "clip", image: nil, label: "clip.mov", name: "clip.mov")
    movie.isVideo = true
    movie.phase = .ready(.player(playback), localURL: URL(fileURLWithPath: "/draft/clip.mov"))
    movie.isBorrowedPlayback = borrowed
    let still = TranscriptImagePreview.Page(id: "still", image: UIImage(), label: "Still")
    return (.init(id: "clip", pages: [movie, still]), playback)
  }

  @Test
  func controlsLeaveAPlayingVideoAndStayForEverythingElse() async {
    let clock = TestClock()
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: Self.moviePreview().preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.continuousClock = clock
    }
    #expect(store.state.isShowingControls)
    await store.send(.playbackActivity(allowsAutoHide: true)) { $0.allowsAutoHide = true }
    await clock.advance(by: .seconds(2))
    await store.send(.playbackActivity(allowsAutoHide: true))
    await clock.advance(by: .seconds(2))
    #expect(store.state.isShowingControls, "Using one starts the wait again")
    await clock.advance(by: .seconds(1))
    await store.receive(.autoHideElapsed) { $0.isShowingControls = false }

    await store.send(.imageTapped) { $0.isShowingControls = true }
    await store.send(.playbackActivity(allowsAutoHide: false)) { $0.allowsAutoHide = false }
    await clock.advance(by: .seconds(10))
    #expect(store.state.isShowingControls, "Paused, buffering or being scrubbed, they stay")

    await store.send(.playbackActivity(allowsAutoHide: true)) { $0.allowsAutoHide = true }
    await store.send(.filmstripScrubBegan) { $0.isScrubbingFilmstrip = true }
    await clock.advance(by: .seconds(10))
    await store.send(.filmstripScrubEnded) { $0.isScrubbingFilmstrip = false }
    await clock.advance(by: .seconds(3))
    await store.receive(.autoHideElapsed) { $0.isShowingControls = false }
  }

  @Test
  func savingAVideoSharesWhatPhotosWontTake() async {
    let outcome = LockIsolated<Result<SaveVideoOutcome, MediaSaveError>>(.success(.incompatibleFormat))
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: Self.moviePreview().preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.mediaExport.saveVideo = { _ in try outcome.value.get() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.saveTapped)
    #expect(store.state.savePhase(for: "clip") == .saving, "It's on this device already")
    await store.receive(\.saveNeedsSharing)
    #expect(store.state.shareURL?.lastPathComponent == "clip.mov")
    #expect(store.state.savePhase == .idle && store.state.saveFailure == nil)
    outcome.setValue(.failure(.failed))
    await store.send(.shareDismissed)
    await store.send(.saveTapped)
    await store.receive(.saveFinished(.failed))
    #expect(store.state.saveFailure?.title == "Couldn’t save video")
    await store.finish()
  }

  @Test
  func aBorrowedPlayerGoesBackBeforeItsPageLetsGoOfIt() async {
    let returned = LockIsolated<[String]>([])
    func store() -> TestStoreOf<FullscreenViewerFeature> {
      let store = TestStore(initialState: FullscreenViewerFeature.State(preview: Self.moviePreview(borrowed: true).preview)) {
        FullscreenViewerFeature(onReturnBorrowedPlayback: { id, stillSelected in
          returned.withValue { $0.append("\(id) \(stillSelected)") }
        })
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      return store
    }
    let paged = store()
    await paged.send(.task)
    #expect(paged.state.selectedPage?.playback != nil, "It arrives playing: nothing is read again")
    await paged.send(.pageSelected("still"))
    #expect(returned.value == ["clip false"])
    #expect(paged.state.preview.pages[0].phase == .opening && !paged.state.preview.pages[0].isBorrowedPlayback)

    let closed = store()
    await closed.send(.disappeared)
    #expect(returned.value == ["clip false", "clip true"])
    await closed.send(.disappeared)
    #expect(returned.value.count == 2)

    let floating = store()
    await floating.send(.continuedInPictureInPicture)
    await floating.send(.disappeared)
    #expect(returned.value.count == 2, "Whoever keeps it floating returns it")
  }

  @Test
  func aThousandPagesKeepThreePictures() async {
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let picture = Self.sampleImage()
    let pages = (0..<1_000).map { index in
      var page = TranscriptImagePreview.Page(file: AgentFileReference(path: "shots/\(index).png"), directory: "/project")
      page.image = picture
      page.phase = .ready(.image(picture), localURL: nil)
      return page
    }
    let preview = TranscriptImagePreview(id: pages[500].id, pages: pages, server: server)
    #expect(preview.index(of: pages[999].id) == 999)
    #expect(preview.index(of: "elsewhere") == nil)
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) { FullscreenViewerFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    func kept() -> [Int] { store.state.preview.pages.indices.filter { store.state.preview.pages[$0].image != nil } }
    #expect(kept() == [499, 500, 501])
    #expect(store.state.preview.pages[0].phase == .opening, "Its phase holds no second copy")
    #expect(store.state.preview.pages[0].file != nil && store.state.preview.pages[0].name == "0.png")
    await store.send(.pageSelected(pages[501].id))
    #expect(kept() == [500, 501])
    #expect(store.state.selectedIndex == 501)
    await store.send(.memoryWarning)
    #expect(kept() == [501])
  }

  @Test
  func aRowsPictureOutlivesAFileWhoseVersionIsNotKnown() {
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    func page(_ name: String, tag: String?) -> TranscriptImagePreview.Page {
      var page = TranscriptImagePreview.Page(file: AgentFileReference(path: name), directory: "/project")
      page.image = Self.sampleImage()
      page.isRowSnapshot = true
      page.expectedEntityTag = tag
      return page
    }
    let pages = [page("a.png", tag: nil), page("b.png", tag: "\"1\""), page("c.png", tag: nil), page("d.png", tag: nil)]
    let state = FullscreenViewerFeature.State(preview: .init(id: pages[3].id, pages: pages, server: server))
    #expect(state.preview.pages.map { $0.image != nil } == [true, false, true, true])
    #expect(state.preview.pages[1].isFilePage, "Back there, it opens from its file")
  }
}
