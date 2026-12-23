import AVFoundation
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct MediaPlaybackObserverTests {
  @Test func durationAndTimeHelpersClampAndRejectNonFiniteValues() {
    #expect(MediaPlaybackObserver.validDuration(nil) == nil)
    #expect(MediaPlaybackObserver.validDuration(.invalid) == nil)
    #expect(MediaPlaybackObserver.validDuration(.indefinite) == nil)
    #expect(MediaPlaybackObserver.validDuration(.zero) == nil)
    #expect(MediaPlaybackObserver.validDuration(CMTime(seconds: -2, preferredTimescale: 600)) == nil)
    #expect(MediaPlaybackObserver.validDuration(CMTime(seconds: 12.5, preferredTimescale: 600)) == 12.5)

    #expect(MediaPlaybackObserver.clampedTime(-5, duration: 10) == 0)
    #expect(MediaPlaybackObserver.clampedTime(4, duration: 10) == 4)
    #expect(MediaPlaybackObserver.clampedTime(15, duration: 10) == 10)
    #expect(MediaPlaybackObserver.clampedTime(.nan, duration: 10) == 0)

    #expect(MediaPlaybackObserver.fraction(time: 5, duration: 20) == 0.25)
    #expect(MediaPlaybackObserver.fraction(time: 5, duration: nil) == 0)
    #expect(MediaPlaybackObserver.fraction(time: 30, duration: 20) == 1)
  }

  @Test func attachSyncsMuteAndDetachResetsState() {
    let player = AVPlayer()
    player.isMuted = true
    let observer = MediaPlaybackObserver()
    observer.attach(to: player)
    #expect(observer.isMuted)
    #expect(!observer.isPlaying)
    #expect(observer.duration == nil)

    observer.toggleMute()
    #expect(!player.isMuted)

    observer.detach()
    #expect(!observer.isMuted)
    #expect(observer.currentTime == 0)
    #expect(observer.duration == nil)

    // A stale endScrub after detaching and attaching another player is a no-op.
    let second = AVPlayer()
    observer.attach(to: second)
    observer.endScrub(fraction: 0.5)
    #expect(observer.currentTime == 0)
    observer.detach()
  }

  @Test func agentFilePlayerDisablesBuiltInPlaybackControls() {
    let player = AVPlayer()
    let video = AgentFilePlayer(player: player, isAudio: false, name: "demo.mp4", isClear: true)
    let audio = AgentFilePlayer(player: player, isAudio: true, name: "memo.m4a", isClear: true)
    #expect(!video.isAudio)
    #expect(audio.isAudio)
    let videoController = AgentFilePlayer.makesController(player: player, isAudio: false, name: "demo.mp4", isClear: true)
    let audioController = AgentFilePlayer.makesController(player: player, isAudio: true, name: "memo.m4a", isClear: true)
    #expect(videoController.showsPlaybackControls == false)
    #expect(videoController.allowsVideoFrameAnalysis == false)
    #expect(audioController.showsPlaybackControls == false)
    #expect(audioController.allowsVideoFrameAnalysis == false)
  }
}
