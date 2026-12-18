import AVFoundation
import Foundation

/// Abstracts `AVAudioSession` and playback lifecycle so `VoiceAudioEngine`'s
/// routing and gain-ramp state machine can be unit-tested deterministically
/// without hardware audio I/O.
nonisolated protocol VoiceAudioSessionControlling: Sendable {
  var category: AVAudioSession.Category { get }
  var mode: AVAudioSession.Mode { get }
  var categoryOptions: AVAudioSession.CategoryOptions { get }
  var outputPorts: [AVAudioSession.Port] { get }
  var isInputAvailable: Bool { get }
  var outputLatency: TimeInterval { get }
  var ioBufferDuration: TimeInterval { get }
  var routeDescription: String { get }

  func requestRecordPermission() async -> Bool
  func setPreferredInputNil() throws
  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws
  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws
  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws
  func setActive(_ active: Bool) throws
  /// `setActive(false, options: .notifyOthersOnDeactivation)`.
  func deactivate() throws
  func overrideOutputAudioPort(_ portOverride: AVAudioSession.PortOverride) throws
  func notePlaybackStarted()
  func notePlaybackEnqueued(bytes: Int)
  func notePlaybackVolume(_ volume: Float)
  func noteStopped()
}

nonisolated extension VoiceAudioSessionControlling {
  func notePlaybackStarted() {}
  func notePlaybackEnqueued(bytes: Int) {}
  func notePlaybackVolume(_ volume: Float) {}
  func noteStopped() {}
}

nonisolated struct LiveVoiceAudioSession: VoiceAudioSessionControlling {
  private var session: AVAudioSession { .sharedInstance() }

  var category: AVAudioSession.Category { session.category }
  var mode: AVAudioSession.Mode { session.mode }
  var categoryOptions: AVAudioSession.CategoryOptions { session.categoryOptions }
  var outputPorts: [AVAudioSession.Port] { session.currentRoute.outputs.map(\.portType) }
  var isInputAvailable: Bool { session.isInputAvailable }
  var outputLatency: TimeInterval { session.outputLatency }
  var ioBufferDuration: TimeInterval { session.ioBufferDuration }
  var routeDescription: String { VoiceAudioQuality.route() }

  func requestRecordPermission() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }

  func setPreferredInputNil() throws {
    try session.setPreferredInput(nil)
  }

  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws {
    try session.setCategory(category, mode: mode, options: options)
  }

  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {
    try session.setPrefersNoInterruptionsFromSystemAlerts(value)
  }

  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {
    try session.setAllowHapticsAndSystemSoundsDuringRecording(value)
  }

  func setActive(_ active: Bool) throws {
    try session.setActive(active)
  }

  func deactivate() throws {
    try session.setActive(false, options: .notifyOthersOnDeactivation)
  }

  func overrideOutputAudioPort(_ portOverride: AVAudioSession.PortOverride) throws {
    try session.overrideOutputAudioPort(portOverride)
  }
}
