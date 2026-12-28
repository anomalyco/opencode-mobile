import AVFoundation
import ComposableArchitecture
import SwiftUI
import UIKit
import Testing
import XCTest
@testable import OpenCode

@MainActor
struct VideoFrameCaptureTests {
  @Test func scrubbingKeepsTheExactPlayheadEvenWithoutAKnownDuration() {
    let playhead = CMTime(value: 1001, timescale: 30000)
    #expect(VideoFrameCapture.sampleTime(playhead, duration: .indefinite) == playhead)
    #expect(VideoFrameCapture.sampleTime(.indefinite, duration: playhead) == nil)
    #expect(VideoFrameCapture.sampleTime(.zero, duration: .zero) == nil)
  }

  @Test func replayAtEndSamplesInsideTheLastFrame() throws {
    let duration = CMTime(value: 2, timescale: 1)
    let sample = try #require(VideoFrameCapture.sampleTime(duration, duration: duration))
    #expect(sample < duration)
    #expect(sample > duration - CMTime(value: 1, timescale: 120))
  }

  @Test func movieShareUsesTheFileAndDeselectDropsPlaybackAndStaleFrames() async throws {
    let movie = URL(fileURLWithPath: "/draft/clip.mov")
    let playback = withDependencies {
      $0.audioSessionOwner = AudioSessionOwner()
    } operation: {
      FilePlayback(player: AVPlayer(), audio: .init(activate: { _ in }, deactivate: {}))
    }
    var page = TranscriptImagePreview.Page(id: "clip", image: UIImage(), label: "Movie")
    page.isVideo = true
    page.phase = .ready(.player(playback), localURL: movie)
    let photo = TranscriptImagePreview.Page(id: "still", image: UIImage(), label: "Still")
    let preview = TranscriptImagePreview(id: page.id, pages: [page, photo])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview, allowsDrawing: true)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }
    await store.send(.shareTapped) { $0.shareURL = movie }
    await store.send(.shareDismissed) { $0.shareURL = nil }
    // A player without a ready item cannot start capture.
    #expect(!playback.isItemReady)
    await store.send(.drawTapped)
    await store.finish()

    // A playable audio-only asset becomes ready but cannot supply a video frame.
    let url = try #require(Bundle.main.url(forResource: "send", withExtension: "caf"))
    let ready = XCTestExpectation(description: "Draw observes the ready item")
    withObservationTracking { _ = playback.isItemReady } onChange: { ready.fulfill() }
    playback.player.isMuted = true
    playback.player.replaceCurrentItem(with: AVPlayerItem(url: url))
    let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
    try #require(result == .completed && playback.isItemReady)
    await store.send(.drawTapped)
    await store.receive(\.frameCaptured) { $0.frameCaptureFailed = true }
    await store.send(.frameCaptureErrorDismissed) { $0.frameCaptureFailed = false }
    await store.send(.pageSelected(photo.id)) {
      $0.preview.pages[0].phase = .opening
      $0.selectedID = photo.id
    }
    await store.send(.frameCaptured(page.id, nil))
    await store.send(.frameCaptured(page.id, UIImage()))
    #expect(haptics.value == ["error"])
    await store.send(.fileUpdated(page.id, .ready(.player(playback), localURL: movie), export: false))
  }

  @Test func aMissingPlayerItemCannotReturnAnEditorImage() async {
    await #expect(throws: VideoFrameCapture.Failure.unavailable) {
      try await VideoFrameCapture.capture(from: AVPlayer())
    }
  }
}

// MARK: - Inline video

struct InlineVideoLayoutTests {
  @Test func videosKeepTheirShapeWithNoBars() {
    func size(_ aspect: CGFloat, _ column: CGFloat) -> CGSize { InlineVideoLayout.size(aspect: aspect, column: column) }
    let recording: CGFloat = 1179.0 / 2556
    #expect(size(16.0 / 9, 343) == CGSize(width: 343, height: 193))
    #expect(size(16.0 / 9, 370) == CGSize(width: 370, height: 208))
    #expect(size(16.0 / 9, 688) == CGSize(width: 688, height: 387))
    #expect(size(1, 370) == CGSize(width: 370, height: 370))
    #expect(size(1, 688) == CGSize(width: 480, height: 480))
    #expect(size(9.0 / 16, 370) == CGSize(width: 236, height: 420))
    #expect(size(recording, 370) == CGSize(width: 194, height: 420))
    #expect(size(21.0 / 9, 343) == CGSize(width: 343, height: 148), "Room for the bars and the circle")
    #expect(size(16.0 / 9, 0) == .zero)
    for aspect: CGFloat in [16.0 / 9, 1, 9.0 / 16, 21.0 / 9, recording] {
      for column: CGFloat in [343, 370, 408, 688] {
        #expect(InlineVideoLayout.shouldCropToFill(aspect: aspect, fitted: size(aspect, column)), "\(aspect) in \(column)")
      }
    }
    #expect(!InlineVideoLayout.shouldCropToFill(aspect: 32.0 / 9, fitted: size(32.0 / 9, 370)), "Too wide to crop")
  }

  @Test func twoPortraitVideosShareARowWhileTheirControlsFit() throws {
    let pair = try #require(InlineVideoLayout.pairedPortraitSize(leftAspect: 9.0 / 16, rightAspect: 9.0 / 16, column: 370))
    #expect(pair.left == CGSize(width: 181, height: 321))
    #expect(pair.right == pair.left)
    #expect(InlineVideoLayout.pairedPortraitSize(leftAspect: 9.0 / 16, rightAspect: 16.0 / 9, column: 370) == nil)
    #expect(InlineVideoLayout.pairedPortraitSize(leftAspect: 9.0 / 16, rightAspect: 9.0 / 16, column: 300) == nil)
  }

  @Test func aSentVideoStaysBesideItsMessage() {
    func size(_ aspect: CGFloat) -> CGSize { InlineVideoFrame.size(aspect: aspect, column: 370, isUserSent: true) }
    #expect(size(9.0 / 16) == CGSize(width: 180, height: 320))
    #expect(size(16.0 / 9) == CGSize(width: 280, height: 158))
    #expect(size(21.0 / 9) == CGSize(width: 280, height: 148))
    #expect(!InlineVideoFrame.fits(aspect: 21.0 / 9, in: size(21.0 / 9), isExact: true, isUserSent: true), "Cropped, never barred")
  }

  @Test func aLoneImageFillsItsColumnUpToItsTallest() {
    #expect(MediaFrame.fittedImageSize(aspect: 1, columnWidth: 370) == CGSize(width: 370, height: 370))
    #expect(MediaFrame.fittedImageSize(aspect: 1, columnWidth: 408) == CGSize(width: 408, height: 408))
    #expect(MediaFrame.fittedImageSize(aspect: 0.5, columnWidth: 370) == CGSize(width: 210, height: 420))
  }

  @Test func onlyALargeDownloadSaysHowLargeFirst() {
    let large: Int64 = 150_000_000
    #expect(InlineVideoPlayerController.sizeToConfirm(byteCount: large, supportsRanges: false) == large)
    #expect(InlineVideoPlayerController.sizeToConfirm(byteCount: large, supportsRanges: true) == nil, "It streams")
    #expect(InlineVideoPlayerController.sizeToConfirm(byteCount: large, supportsRanges: nil) == nil)
    #expect(InlineVideoPlayerController.sizeToConfirm(byteCount: 48_000_000, supportsRanges: false) == nil)
    #expect(InlineVideoText.progress(received: 12_400_000, expected: 48_000_000) == "12 of 48 MB")
  }

  @Test func onlyTheLatestClipsAreRemembered() {
    var memory = ClipMemory<Int, Int>()
    for clip in 0..<300 { memory[clip] = clip }
    #expect(memory.count == 256)
    #expect(memory[43] == nil)
    #expect(memory[44] == 44)
    memory[44] = nil
    #expect(memory.count == 255)
  }
}

@MainActor @Suite(.serialized)
struct InlineVideoPlayerTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let directory = "/Users/kit/project"
  private let loud = AgentFileReference(path: "loud.mp4")
  private let silent = AgentFileReference(path: "silent.mp4")
  private let clock = TestClock()
  private let owner = AudioSessionOwner()

  private func key(_ file: AgentFileReference) -> String {
    InlineVideoPlayerController.key(for: file, server: server, directory: directory)
  }

  private func toggle(_ file: AgentFileReference, in controller: InlineVideoPlayerController) {
    controller.togglePlayPause(file: file, server: server, directory: directory)
  }

  /// 20 s without a sound in it, on an audio track: `loud.mp4` stands for any
  /// clip that has one. `silent.mp4` is a real movie with no audio track.
  private func clips() async throws -> (folder: URL, url: @Sendable (AgentFileReference) -> URL) {
    let folder = FileManager.default.temporaryDirectory.appending(component: "InlineVideo-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let sound = folder.appending(component: "loud.wav"), movie = folder.appending(component: "silent.mov")
    try Self.quietRecording(seconds: 20).write(to: sound)
    try await Self.writeMovie(to: movie, seconds: 20)
    return (folder, { $0.name == "silent.mp4" ? movie : sound })
  }

  private func makeController(
    _ url: @escaping @Sendable (AgentFileReference) -> URL, export: MediaExportClient = MediaExportClient(),
    haptics: LockIsolated<[String]> = LockIsolated([]), needsConfirmation: Bool = false
  ) -> InlineVideoPlayerController {
    withDependencies {
      $0.mediaExport = export
      $0.haptics = .recording(haptics)
    } operation: {
      InlineVideoPlayerController(
        backend: InlineVideoBackend(
          open: { request, _ in
            if needsConfirmation, !request.isSizeConfirmed { throw AgentFileError.exceededLimit(bytes: 150_000_000) }
            return .file(url(request.file.reference))
          },
          fetch: { request, _ in url(request.file.reference) },
          makePlayer: { source, _ in
            guard case let .file(url) = source else { throw AgentFileError.unreadable }
            return (AVPlayer(url: url), nil)
          }
        ),
        audioOwner: owner,
        audio: MediaPlaybackAudio(activate: { _ in }, deactivate: {}, perform: { $0() }, play: { $0.play() }),
        clock: clock, observesSystem: false, isAssistiveRunning: { false }
      )
    }
  }

  @Test func transportBarRendersWhenDurationArrivesAndClears() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let observer = MediaPlaybackObserver(clock: clock)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
    let host = UIHostingController(
      rootView: VStack {
        MediaTransportBar(playback: observer, style: .fullscreen)
        MediaTransportBar(playback: observer, style: .fullscreen, isAudio: true)
        MediaTransportBar(playback: observer, style: .inline(cardWidth: 320))
        MediaTransportBar(playback: observer, style: .inline(cardWidth: 200))
      }
    )
    window.rootViewController = host
    window.isHidden = false
    defer {
      observer.detach()
      window.isHidden = true
      window.rootViewController = nil
    }
    func flush() {
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    #expect(observer.duration == nil)
    flush()

    let player = AVPlayer(url: url(loud))
    player.isMuted = true
    observer.attach(to: player)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) {
      observer.isItemReady && observer.duration != nil && observer.hasAudioTrack
    })
    flush()

    observer.seek(to: 5)
    flush()

    player.replaceCurrentItem(with: nil)
    try #require(await eventually(timeout: .seconds(5), wallClock: true) { observer.duration == nil })
    flush()
    #expect(host.view.bounds.width == 390)
  }

  @Test func theObserverFollowsSpeedLoopingSeeksAndTheEnd() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let player = AVPlayer(url: url(loud))
    player.isMuted = true
    let observer = MediaPlaybackObserver(clock: clock)
    #expect(observer.phase == .idle)
    observer.attach(to: player)
    #expect(observer.phase == .paused)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { observer.isItemReady })
    #expect(observer.hasAudioTrack)
    let duration = try #require(observer.duration)
    #expect(abs(duration - 20) < 0.1)

    observer.setRate(.double)
    #expect(player.defaultRate == 2)
    observer.toggleLoop()
    #expect(player.actionAtItemEnd == .none)
    observer.toggleLoop()
    #expect(player.actionAtItemEnd == .pause)

    observer.seek(to: 5)
    observer.skip(by: 3)
    #expect(observer.currentTime == 8, "A skip counts from where the last seek is going")
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { abs(player.currentTime().seconds - 8) < 0.05 })

    observer.play()
    #expect(observer.wantsPlayback)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { observer.isPlaying })
    player.pause()
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { observer.phase == .paused })
    #expect(!observer.wantsPlayback, "Paused by someone else")

    observer.seek(toFraction: 1)
    #expect(observer.didReachEnd)
    #expect(observer.currentTime == duration)
    observer.play()
    #expect(observer.currentTime == 0, "Play starts over")
  }

  @Test func startingAClipReleasesTheOtherAndKeepsItsPlace() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = makeController(url)
    toggle(loud, in: controller)
    #expect(controller.phase(for: key(loud)) == .loading)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(owner.activeCount == 1)
    let first = try #require(controller.player(for: key(loud)))
    controller.observer.seek(to: 5)

    toggle(silent, in: controller)
    #expect(controller.activeKey == key(silent))
    #expect(controller.player(for: key(loud)) == nil)
    #expect(controller.phase(for: key(loud)) == .idle)
    #expect(first.timeControlStatus == .paused)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(owner.activeCount == 0, "A clip with no sound leaves the person's music alone")

    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(controller.observer.currentTime >= 5)
    toggle(loud, in: controller)
    #expect(controller.observer.phase == .paused)
    #expect(owner.activeCount == 0, "Given up as soon as it pauses")
  }

  @Test func mutingLastsForTheNextClipAndHoldsNoAudioSession() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let haptics = LockIsolated<[String]>([])
    let controller = makeController(url, haptics: haptics)
    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(controller.player(for: key(loud))?.isMuted == false)
    controller.toggleMute()
    #expect(controller.player(for: key(loud))?.isMuted == true)
    #expect(owner.activeCount == 0)
    #expect(controller.observer.isPlaying)

    controller.pauseAndRelease()
    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(controller.player(for: key(loud))?.isMuted == true)
    #expect(owner.activeCount == 0)
    controller.toggleMute()
    #expect(owner.activeCount == 1)
    #expect(await eventually(wallClock: true) { controller.player(for: key(loud))?.isMuted == false })
    #expect(haptics.value == ["tap", "selection", "tap", "selection"])
  }

  @Test func controlsLeaveWhileItPlaysAndStayWhileItDoesNot() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = makeController(url)
    let key = key(loud)
    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    #expect(controller.showsControls(for: key))
    await clock.advance(by: .seconds(2))
    controller.noteActivity()
    await clock.advance(by: .seconds(2))
    #expect(controller.controlsVisible, "Using one starts the wait over")
    await clock.advance(by: .seconds(1))
    #expect(await eventually { !controller.controlsVisible })
    #expect(!controller.observer.isObservingTime, "Nothing shows the time")

    controller.toggleControls()
    #expect(controller.controlsVisible)
    controller.toggleControls()
    #expect(!controller.controlsVisible)
    toggle(loud, in: controller)
    #expect(controller.controlsVisible, "Back as it pauses")
    await clock.advance(by: .seconds(10))
    #expect(controller.controlsVisible)
  }

  @Test func fullScreenBorrowsThePlayerAndGivesItBack() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = makeController(url)
    let key = key(loud)
    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    let player = try #require(controller.player(for: key))

    let lent = try #require(controller.lendPlayback(for: loud, server: server, directory: directory))
    #expect(lent.wasPlaying)
    #expect(lent.playback.player === player)
    #expect(controller.isLentToViewer)
    #expect(controller.player(for: key) == nil)
    controller.pause()
    controller.pauseAndRelease()
    controller.setCardVisible(false, for: key)
    controller.setCardVisible(true, for: key)
    #expect(player.timeControlStatus != .paused, "The viewer's to pause now")

    player.isMuted = true
    controller.returnPlayback(lent, stillSelected: true)
    #expect(controller.player(for: key) === player)
    #expect(controller.observer.wantsPlayback)
    #expect(controller.isMuted, "Muted full screen is muted here")
    #expect(owner.activeCount == 0)

    let again = try #require(controller.lendPlayback(for: loud, server: server, directory: directory))
    controller.returnPlayback(again, stillSelected: false)
    #expect(player.timeControlStatus == .paused)
    await clock.advance(by: InlineVideoPlayerController.releaseDelay)
    #expect(await eventually { controller.activeKey == nil })
    #expect(controller.lendPlayback(for: loud, server: server, directory: directory) == nil)
  }

  @Test func scrollingAwayPausesThenReleases() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = makeController(url)
    let key = key(loud)
    controller.setCardVisible(true, for: key)
    toggle(loud, in: controller)
    try #require(await eventually(timeout: .seconds(10), wallClock: true) { controller.observer.isPlaying })
    controller.setCardVisible(false, for: key)
    #expect(!controller.observer.wantsPlayback)
    #expect(owner.activeCount == 0)
    await clock.advance(by: .seconds(2))
    controller.setCardVisible(true, for: key)
    await clock.advance(by: .seconds(10))
    #expect(controller.activeKey == key, "Back in time: still there")
    #expect(!controller.observer.wantsPlayback, "And still paused")
    controller.setCardVisible(false, for: key)
    await clock.advance(by: InlineVideoPlayerController.releaseDelay)
    #expect(await eventually { controller.activeKey == nil })
    #expect(controller.playback == nil)
  }

  @Test func aLargeDownloadWaitsForASecondTap() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = makeController(url, needsConfirmation: true)
    let key = key(loud)
    toggle(loud, in: controller)
    try #require(await eventually { controller.phase(for: key) == .confirmLarge(150_000_000) })
    #expect(controller.glyph(for: key) == .download)
    toggle(loud, in: controller)
    try #require(await eventually { controller.phase(for: key) == .ready })
  }

  @Test func savingReportsWhatPhotosSaid() async throws {
    let (folder, url) = try await clips()
    defer { try? FileManager.default.removeItem(at: folder) }
    let haptics = LockIsolated<[String]>([])
    let outcome = LockIsolated<Result<SaveVideoOutcome, MediaSaveError>>(.success(.saved))
    let shared = LockIsolated<[URL]>([]), settings = LockIsolated(0)
    var export = MediaExportClient()
    export.saveVideo = { _ in try outcome.value.get() }
    export.shareFile = { url in shared.withValue { $0.append(url) } }
    export.openSettings = { settings.withValue { $0 += 1 } }
    let controller = makeController(url, export: export, haptics: haptics)
    let key = key(silent)
    func save() { controller.saveToPhotos(file: silent, server: server, directory: directory) }

    save()
    #expect(controller.savePhase(for: key).isBusy)
    #expect(await eventually { controller.savePhase(for: key) == .saved })
    await clock.advance(by: InlineVideoPlayerController.savedDuration)
    #expect(await eventually { controller.savePhase(for: key) == .idle })
    #expect(haptics.value == ["success"])
    #expect(controller.pendingSaveError == nil)

    outcome.setValue(.success(.incompatibleFormat))
    save()
    #expect(await eventually { shared.value == [url(silent)] })
    #expect(controller.savePhase(for: key) == .idle)

    outcome.setValue(.failure(.permissionDenied))
    save()
    #expect(await eventually { controller.pendingSaveError != nil })
    #expect(controller.pendingSaveError?.title == "Couldn’t save video")
    #expect(controller.pendingSaveError?.isPermissionDenied == true)
    #expect(controller.savePhase(for: key) == .idle)
    #expect(haptics.value == ["success", "error"])
    controller.openSettings()
    #expect(controller.pendingSaveError == nil)
    #expect(settings.value == 1)
  }

  // MARK: Posters

  @Test func aPosterIsReadFromTheCopyOnDiskAndThenFromMemory() async throws {
    let hash = String(repeating: "a", count: 32) + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var file = AgentFileReference(path: OpenCodeMediaReference.uri(forHash: hash))
    file.movieBlob = .init(hash: hash, name: "clip.mov", mime: "video/quicktime", byteCount: nil)
    #expect(VideoPosterLoader.cached(file, server: server, directory: nil) == nil)
    let copy = AgentFileLoader.cacheURL(server: server, absolutePath: file.path, name: file.name)
    try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
    try await Self.writeMovie(to: copy, seconds: 2)
    // What's been found out already is not asked again.
    let resolved = ResolvedMedia(reference: file, kind: .video, supportsRanges: false)

    let poster = try #require(await VideoPosterLoader.load(file, server: server, directory: nil, resolved: resolved))
    #expect(poster.image != nil)
    #expect(poster.size == CGSize(width: 64, height: 48))
    let duration = try #require(poster.duration)
    #expect(abs(duration - 2) < 0.1)
    #expect(poster.isPlayable == true)
    #expect(VideoPosterLoader.cached(file, server: server, directory: nil)?.image === poster.image)
  }

  @Test func resolvableVideoPathsAreReadableIncludingOutsideTheSession() {
    #expect(VideoPosterLoader.isReadable(loud, directory: directory))
    #expect(VideoPosterLoader.isReadable(AgentFileReference(path: "/Users/kit/project/out/a.mp4"), directory: directory))
    #expect(VideoPosterLoader.isReadable(AgentFileReference(path: "/tmp/clip.mp4"), directory: directory))
    #expect(VideoPosterLoader.isReadable(AgentFileReference(path: "~/Downloads/clip.mp4"), directory: nil))
    #expect(!VideoPosterLoader.isReadable(AgentFileReference(path: "relative/clip.mp4"), directory: nil))
  }

  // MARK: Fixtures

  /// A WAV of silence: 8 kHz, 8 bits, one channel.
  private static func quietRecording(seconds: Int) -> Data {
    let samples = seconds * 8_000
    var data = Data()
    func append(_ text: String) { data.append(contentsOf: text.utf8) }
    func append<N: FixedWidthInteger>(_ number: N) { withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
    append("RIFF"); append(UInt32(36 + samples)); append("WAVEfmt "); append(UInt32(16))
    append(UInt16(1)); append(UInt16(1)); append(UInt32(8_000)); append(UInt32(8_000)); append(UInt16(1)); append(UInt16(8))
    append("data"); append(UInt32(samples))
    data.append(Data(repeating: 0x80, count: samples))
    return data
  }

  /// A 64 × 48 QuickTime movie with no audio track.
  private static func writeMovie(to url: URL, seconds: Double) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48,
    ])
    writer.add(input)
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for time in stride(from: 0, to: seconds, by: 0.5) {
      var buffer: CVPixelBuffer?
      CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
      let frame = try #require(buffer)
      CVPixelBufferLockBaseAddress(frame, [])
      memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame))
      CVPixelBufferUnlockBaseAddress(frame, [])
      while !input.isReadyForMoreMediaData { await Task.yield() }
      try #require(adaptor.append(frame, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
    await writer.finishWriting()
    try #require(writer.status == .completed)
  }
}
