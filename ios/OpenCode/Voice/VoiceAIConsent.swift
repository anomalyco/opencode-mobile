import ComposableArchitecture
import CryptoKit
import Sharing
import SwiftUI

/// Who hears a server-brokered call, as the consent sheet asks about them.
nonisolated enum VoiceAIConsentSubject: Hashable, Sendable, Identifiable {
  case openAI
  case geminiLive
  case xAI
  /// A provider configured on one server.
  case custom(Custom)

  /// The same ID on two servers can be two different services, so consent
  /// to one holds only on the server that listed it.
  struct Custom: Hashable, Sendable {
    /// The `persistenceID` of the server that listed it.
    let serverID: String
    let host: ServerVoiceCustomHost

    /// A digest: app storage keys can't hold the dots of an address.
    var storageKey: String {
      let scope = "\(serverID.utf8.count):\(serverID)\(host.id)"
      return "custom-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }
  }

  init(_ model: BrokeredVoiceModel, on server: OpenCodeServer) {
    switch model.provider {
    // OpenCode hosts its voice models on its OpenAI account.
    case .openAI, .openCode: self = .openAI
    case .google: self = .geminiLive
    case .xAI: self = .xAI
    case let .custom(host): self = .custom(Custom(serverID: server.persistenceID, host: host))
    }
  }

  /// Who hears a call `server` brokers on `call`: the listed model's
  /// provider, else the one the built-in model goes to.
  init(call: VoiceRoute.Server, model: BrokeredVoiceModel?, on server: OpenCodeServer) {
    if let model, model.route == call {
      self.init(model, on: server)
      return
    }
    switch call {
    case .openAI: self = .openAI
    case .geminiLive: self = .geminiLive
    case .xaiRealtime: self = .xAI
    }
  }

  var id: Self { self }

  var storageKey: String {
    switch self {
    case .openAI: ServerVoiceProvider.openAI.rawValue
    case .geminiLive: ServerVoiceProvider.geminiLive.rawValue
    case .xAI: "xai"
    case let .custom(custom): custom.storageKey
    }
  }
}

/// Whether calls ask for consent: only the App Store build does.
nonisolated struct VoiceAIConsentPolicy: Sendable {
  var isRequired: Bool
}

nonisolated extension VoiceAIConsentPolicy: DependencyKey {
#if APP_STORE
  static let liveValue = Self(isRequired: true)
#else
  static let liveValue = Self(isRequired: false)
#endif
  static let testValue = liveValue
}

nonisolated extension DependencyValues {
  var voiceAIConsent: VoiceAIConsentPolicy {
    get { self[VoiceAIConsentPolicy.self] }
    set { self[VoiceAIConsentPolicy.self] = newValue }
  }
}

/// What a start does about consent before it changes anything.
nonisolated enum VoiceAIConsentGate: Equatable, Sendable {
  /// Nothing to ask before starting. Every server session is still checked.
  case proceed
  case ask(VoiceAIConsentSubject)
  /// Who hears the call isn't known until the server answers. The start
  /// holds the microphone and its cue until it is, and consent is given.
  case deferred
}

/// The App Store build asks once per provider before a call first sends the
/// microphone to it (App Review 5.1.2(i), docs/releasing.md#app-store-build).
/// Other builds never ask.
nonisolated enum VoiceAIConsent {
  static func isGiven(_ provider: VoiceAIConsentSubject) -> Bool {
    @Shared(.voiceAIConsent(provider)) var given
    return given
  }

  /// Only from a reducer (`VoiceFeature`'s `aiConsentAnswered`).
  static func record(_ provider: VoiceAIConsentSubject) {
    @Shared(.voiceAIConsent(provider)) var given
    guard !given else { return }
    $given.withLock { $0 = true }
  }

  /// Who hears the call, as the sheet names them.
  static func company(_ provider: VoiceAIConsentSubject) -> String {
    switch provider {
    case .openAI: "OpenAI"
    case .geminiLive: "Google"
    case .xAI: "xAI"
    case let .custom(custom): custom.host.id
    }
  }

  /// Before a start: asks only when who hears the call is already known.
  /// `awaitsServer`: the server's list, or its probe, is still to decide
  /// that, so `missing` asks once the route has settled.
  static func gate(
    _ policy: VoiceAIConsentPolicy, route: VoiceRoute, model: BrokeredVoiceModel?,
    on server: OpenCodeServer, awaitsServer: Bool
  ) -> VoiceAIConsentGate {
    guard policy.isRequired else { return .proceed }
    if awaitsServer { return .deferred }
    guard let subject = missing(policy, route: route, model: model, on: server) else { return .proceed }
    return .ask(subject)
  }

  /// The subject still to ask before `server` brokers a call on `route`.
  static func missing(
    _ policy: VoiceAIConsentPolicy, route: VoiceRoute, model: BrokeredVoiceModel?, on server: OpenCodeServer
  ) -> VoiceAIConsentSubject? {
    guard policy.isRequired, case let .server(call) = route else { return nil }
    let subject = VoiceAIConsentSubject(call: call, model: model, on: server)
    return isGiven(subject) ? nil : subject
  }
}

/// A start stopped before its session because who hears it needs consent first.
nonisolated struct VoiceAIConsentNeeded: Error {
  let subject: VoiceAIConsentSubject
}

extension VoiceFeature.State {
  /// Puts a start that stopped to ask for consent back where a call waits
  /// before its first start, as if consent had been asked up front. What
  /// the start learned of servers is kept, so Continue starts on it.
  mutating func awaitAIConsent(_ subject: VoiceAIConsentSubject) {
    phase = .connecting
    startedTarget = nil
    startedViewing = nil
    activeRoute = .phoneKey(.gptLive)
    activeVoice = .default
    usesDelegator = false
    usesSessionDelegator = false
    callPlace = nil
    callMemory = nil
    callNote = nil
    callLogID = nil
    isMuted = false
    pendingAIConsent = subject
  }
}

extension VoiceFeature {
  /// Stops a start to ask for consent.
  func awaitAIConsent(_ subject: VoiceAIConsentSubject, _ state: inout State) -> Effect<Action> {
    guard state.phase == .connecting, state.startedTarget != nil else { return .none }
    if let log = state.callLogID { voiceCallLog.finish(log) }
    state.awaitAIConsent(subject)
    return .none
  }
  /// The consent sheet's answer: Continue records it and starts the call;
  /// Not Now (or a swipe) backs out of the call.
  func answerAIConsent(_ agreed: Bool, _ state: inout State) -> Effect<Action> {
    guard let provider = state.pendingAIConsent else { return .none }
    state.pendingAIConsent = nil
    guard agreed else {
      haptics.play(.cancel)
      return .send(.delegate(.ended))
    }
    VoiceAIConsent.record(provider)
    return .send(.start)
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// The person agreed that calls may send audio to `provider`.
  nonisolated static func voiceAIConsent(_ provider: VoiceAIConsentSubject) -> Self {
    Self[.appStorage("voice-ai-consent-\(provider.storageKey)"), default: false]
  }
}

/// Before the first call to a provider: what it hears and where it goes,
/// with Continue and Not Now. Swiping it away is Not Now.
struct VoiceAIConsentSheet: View {
  let provider: VoiceAIConsentSubject
  let onAnswer: (Bool) -> Void

  private var company: String { VoiceAIConsent.company(provider) }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Image(systemName: "waveform")
          .font(.title.weight(.semibold))
          .foregroundStyle(.tint)
          .frame(width: 56, height: 56)
          .background(.tint.opacity(0.15), in: .rect(cornerRadius: 14))
          .accessibilityHidden(true)
        Text("Voice Calls Use \(company)")
          .font(.title2.weight(.bold))
          .accessibilityAddTraits(.isHeader)
        Text("Voice calls send your microphone audio to \(company) through your OpenCode server, so it can hear you and answer. \(company) handles it under its own privacy policy.")
        Text("Dictation stays on this \(ThisDevice.name). You can turn Voice off in Settings at any time.")
          .foregroundStyle(.secondary)
        Link("Privacy Policy", destination: AppLinks.privacyPolicy)
          .font(.subheadline)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 24)
      .padding(.top, 32)
    }
    .scrollBounceBehavior(.basedOnSize)
    .safeAreaInset(edge: .bottom, spacing: 16) {
      VStack(spacing: 12) {
        Button { onAnswer(true) } label: {
          Text("Continue").frame(maxWidth: .infinity)
        }
        .openCodePrimaryButton()
        .accessibilityIdentifier("voice-consent-continue")
        Button { onAnswer(false) } label: {
          Text("Not Now").frame(maxWidth: .infinity)
        }
        .openCodeSecondaryButton()
        .accessibilityIdentifier("voice-consent-not-now")
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 8)
    }
    .presentationDetents([.fraction(0.62), .large])
    .screenName("Voice Consent")
  }
}
