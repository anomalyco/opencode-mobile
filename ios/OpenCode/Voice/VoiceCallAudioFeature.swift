import ComposableArchitecture
import Foundation
import Synchronization

/// Audio in Calls (experimental): an agent plays music or a clip on the live
/// call (`ios_voice_play_audio`) and pauses, resumes or stops it
/// (`ios_voice_audio_control`); the person does the same from the player row
/// above the composer. The audio itself, and its ducking, live in
/// `CallAudioPlayer`; this holds what the row shows and answers the tools.
@Reducer
struct VoiceCallAudioFeature {
  /// Single-use latch ensuring each play call receives at most one reply even
  /// when replacement or call teardown cancels an in-flight download.
  nonisolated final class ReplyClaim: Equatable, Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
      claimed.withLock { already in
        guard !already else { return false }
        already = true
        return true
      }
    }

    static func == (lhs: ReplyClaim, rhs: ReplyClaim) -> Bool { true }
  }

  @ObservableState
  struct State: Equatable {
    var track: CallAudioTrack?
    var isPaused = false
    /// Turned down while someone speaks.
    var isDucked = false
    /// The play call whose audio is downloading.
    var loading: ClientToolCall?
    /// Owns the one reply for `loading`; excluded from observation and equality.
    @ObservationStateIgnored var loadingReply = ReplyClaim()
    /// Tracks that finished before `.started` arrived for `loading`.
    @ObservationStateIgnored var finishedBeforeStarted: Set<UUID> = []
  }

  private static let maxFinishedBeforeStarted = 16

  enum Action: Equatable {
    case playRequested(ClientToolCall)
    case controlRequested(ClientToolCall)
    /// The play call's one reply went out (`replied`), or found its call
    /// already answered (its socket closed), in which case the track stopped.
    case started(ClientToolCall, Result<CallAudioTrack, CallAudioFailure>, replied: Bool)
    case pauseTapped
    case resumeTapped
    case stopTapped
    case player(CallAudioEvent)
    /// The call ended or failed: the audio stops with it.
    case callEnded
  }

  nonisolated enum Reply {
    static let badURL = "Give an https URL of an audio file."
    static let replaced = "A newer play request replaced this one."
    static let callEnded = "The call ended before the audio started."
    static let cancelled = "The play request was cancelled before the audio started."
    static let nothingPlaying = "Nothing is playing on the call."
    static let badAction = "Use pause, resume or stop."

    static func playing(_ track: CallAudioTrack) -> String {
      var line = "Playing “\(track.title)” on the call"
      if let duration = track.duration { line += " (\(Self.duration(duration)))" }
      return line + ". It ducks while anyone speaks; use ios_voice_audio_control to pause, resume or stop it."
    }

    static func duration(_ seconds: Double) -> String {
      ClockText.minutesAndSeconds(Int(seconds.rounded()))
    }
  }

  nonisolated enum CancelID { case load, events }

  @Dependency(\.callAudio) var callAudio
  @Dependency(\.clientTools) var clientTools
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .playRequested(call):
        guard let raw = call.url, let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host() != nil else {
          return reply(call, .failure(Reply.badURL))
        }
        // Claim and refuse the prior download in this pass, before cancelling it.
        let replaced = claimLoadingReply(&state, .failure(Reply.replaced))
        let claim = ReplyClaim()
        state.loading = call
        state.loadingReply = claim
        state.finishedBeforeStarted.removeAll()
        AppLog.voice.info("Call audio requested")
        // Listening from the request, so a short clip's end isn't missed.
        return .merge(replaced, listen(), load(call, url, claim: claim))

      case let .started(call, result, replied):
        guard state.loading == call else {
          if replied, case let .success(track) = result {
            let callAudio = callAudio
            return .run { _ in await callAudio.stopTrack(track.id) }
          }
          return .none
        }
        let finishedBeforeStarted = state.finishedBeforeStarted
        state.loading = nil
        state.loadingReply = ReplyClaim()
        state.finishedBeforeStarted.removeAll()
        switch result {
        case let .success(track) where replied:
          if finishedBeforeStarted.contains(track.id) {
            // The clip finished while its reply was suspended; it already
            // replaced any earlier track in the player.
            clear(&state)
            AppLog.voice.info("Call audio finished")
            return .cancel(id: CancelID.events)
          }
          state.track = track
          state.isPaused = false
          state.isDucked = false
          return .none
        case .success:
          // Its socket went first: the track stopped, and it had replaced
          // what played.
          AppLog.voice.info("Call audio dropped with its socket")
          clear(&state)
          return .cancel(id: CancelID.events)
        case let .failure(failure):
          AppLog.voice.notice("Call audio failed: \(String(describing: failure))")
          // What was already playing carries on.
          return state.track == nil ? .cancel(id: CancelID.events) : .none
        }

      case let .controlRequested(call):
        guard state.track != nil else { return reply(call, .failure(Reply.nothingPlaying)) }
        switch call.action?.lowercased() {
        case "pause":
          return .merge(pause(&state), reply(call, ClientToolResult(content: [.text("Paused.")])))
        case "resume":
          return .merge(resume(&state), reply(call, ClientToolResult(content: [.text("Resumed.")])))
        case "stop":
          return .merge(stop(&state), reply(call, ClientToolResult(content: [.text("Stopped.")])))
        default:
          return reply(call, .failure(Reply.badAction))
        }

      case .pauseTapped:
        guard state.track != nil, !state.isPaused else { return .none }
        haptics.play(.tap)
        return pause(&state)

      case .resumeTapped:
        guard state.track != nil, state.isPaused else { return .none }
        haptics.play(.tap)
        return resume(&state)

      case .stopTapped:
        guard state.track != nil else { return .none }
        haptics.play(.cancel)
        return stop(&state)

      case let .player(.ducked(isDucked)):
        guard state.track != nil else { return .none }
        state.isDucked = isDucked
        return .none

      case let .player(.finished(id)):
        if let track = state.track, track.id == id {
          clear(&state)
          AppLog.voice.info("Call audio finished")
          return state.loading == nil ? .cancel(id: CancelID.events) : .none
        }
        if state.loading != nil {
          if !state.finishedBeforeStarted.contains(id),
             state.finishedBeforeStarted.count >= Self.maxFinishedBeforeStarted {
            state.finishedBeforeStarted.removeFirst()
          }
          state.finishedBeforeStarted.insert(id)
        }
        return .none

      case .callEnded:
        return endCall(&state)
      }
    }
  }

  /// The call is over: a play still downloading is refused now, in the same
  /// pass, so the reply leaves before the socket does; the audio stops.
  func endCall(_ state: inout State) -> Effect<Action> {
    state.finishedBeforeStarted.removeAll()
    guard state.track != nil || state.loading != nil else { return .none }
    let loading = claimLoadingReply(&state, .failure(Reply.callEnded))
    clear(&state)
    let callAudio = callAudio
    return .merge(
      .cancel(id: CancelID.load),
      .cancel(id: CancelID.events),
      loading,
      .run { _ in await callAudio.stop() }
    )
  }

  /// The download, the start and the reply share `claim`, so the call gets at
  /// most one reply whatever tears it down. Replacement and call teardown claim
  /// the latch synchronously before cancelling and send their own reason; the
  /// cancelled backstop replies only when nobody claimed it. A reply that loses
  /// the latch, finds its socket closed, or is cancelled before `.started` is
  /// delivered stops its own track, so nothing plays that the reducer doesn't own.
  private func load(_ call: ClientToolCall, _ url: URL, claim: ReplyClaim) -> Effect<Action> {
    let callAudio = callAudio, clientTools = clientTools
    return .run { send in
      let result = await callAudio.play(url, call.title)
      guard !Task.isCancelled else {
        if case let .success(track) = result { await callAudio.stopTrack(track.id) }
        if claim.claim() { _ = await clientTools.reply(call, .failure(Reply.cancelled)) }
        return
      }
      let answer = switch result {
      case let .success(track): ClientToolResult(content: [.text(Reply.playing(track))])
      case let .failure(failure): ClientToolResult.failure(failure.message)
      }
      let replied = claim.claim() ? await clientTools.reply(call, answer) : false
      if !replied || Task.isCancelled {
        if case let .success(track) = result { await callAudio.stopTrack(track.id) }
        if Task.isCancelled { return }
      }
      let delivered = await MainActor.run {
        guard !Task.isCancelled else { return false }
        send(.started(call, result, replied: replied))
        return true
      }
      if !delivered, replied, case let .success(track) = result {
        await callAudio.stopTrack(track.id)
      }
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }

  private func claimLoadingReply(_ state: inout State, _ result: ClientToolResult) -> Effect<Action> {
    guard let call = state.loading else { return .none }
    state.loading = nil
    let shouldReply = state.loadingReply.claim()
    state.loadingReply = ReplyClaim()
    state.finishedBeforeStarted.removeAll()
    return shouldReply ? reply(call, result) : .none
  }

  private func pause(_ state: inout State) -> Effect<Action> {
    guard !state.isPaused else { return .none }
    state.isPaused = true
    let callAudio = callAudio
    return .run { _ in await callAudio.pause() }
  }

  private func resume(_ state: inout State) -> Effect<Action> {
    guard state.isPaused else { return .none }
    state.isPaused = false
    let callAudio = callAudio
    return .run { _ in await callAudio.resume() }
  }

  private func stop(_ state: inout State) -> Effect<Action> {
    guard let track = state.track else { return .none }
    clear(&state)
    AppLog.voice.info("Call audio stopped")
    let callAudio = callAudio
    let isLoading = state.loading != nil
    return .merge(
      isLoading ? .none : .cancel(id: CancelID.events),
      .run { _ in
        if isLoading {
          await callAudio.stopTrack(track.id)
        } else {
          await callAudio.stop()
        }
      }
    )
  }

  private func clear(_ state: inout State) {
    state.track = nil
    state.isPaused = false
    state.isDucked = false
  }

  private func listen() -> Effect<Action> {
    let callAudio = callAudio
    return .run { send in
      for await event in callAudio.events() { await send(.player(event)) }
    }
    .cancellable(id: CancelID.events, cancelInFlight: true)
  }

  private func reply(_ call: ClientToolCall, _ result: ClientToolResult) -> Effect<Action> {
    let clientTools = clientTools
    return .run { _ in _ = await clientTools.reply(call, result) }
  }
}
