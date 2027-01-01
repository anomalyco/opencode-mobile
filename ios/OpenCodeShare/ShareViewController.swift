import Intents
import SwiftUI
import UIKit

/// The share sheet's principal class: hosts `ShareView`, sends from here
/// (`ShareSender`), and hands the rest to the app (ShareHandoff.swift).
final class ShareViewController: UIViewController {
  private var model: ShareModel?
  private var dictationEngine: ShareDictationEngine?
  private var loading: Task<Void, Never>?
  private var sendTask: Task<Void, Never>?
  private var saveTask: Task<Void, Never>?

  override func viewDidLoad() {
    super.viewDidLoad()
    // The extension has its own sandbox and bundle ID, so remove the HTTP
    // cache earlier builds kept here too.
    Task.detached(priority: .utility) {
      LegacyResponseCache.remove(in: .cachesDirectory, bundleID: Bundle.main.bundleIdentifier)
    }
    let dictationEngine = ShareDictationEngine(hostView: view)
    self.dictationEngine = dictationEngine

    // A Share Sheet suggestion names its session (`ShareSuggestion`).
    let conversation = (extensionContext?.intent as? INSendMessageIntent)?.conversationIdentifier
    let model = ShareModel(
      targets: nil,
      credentials: nil,
      store: nil,
      hasLoadedTargets: false,
      dictationClient: dictationEngine.client
    )
    model.onDictationSendReady = { [weak self] in self?.send() }
    self.model = model
    if model.dictation.isEnabled {
      // The dictation bar's scope compiles its pipelines ahead of the first
      // press (only once one has been shown on this install).
      DotScopeRenderer.prepare()
    }
    // The app the sheet is over: Control Center, a banner, or leaving it.
    // Selector observers go with this controller.
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(hostBecameActive), name: .NSExtensionHostDidBecomeActive, object: nil)
    center.addObserver(self, selector: #selector(hostResignedActive), name: .NSExtensionHostWillResignActive, object: nil)
    center.addObserver(self, selector: #selector(hostResignedActive), name: .NSExtensionHostDidEnterBackground, object: nil)
    let host = UIHostingController(rootView: ShareView(
      model: model,
      onCancel: { [weak self] in
        // From network Send until it closes, the sheet is the send's to end.
        guard !model.isSendingOrSaving, let self, !self.completed, self.saveTask == nil else { return }
        self.completed = true
        model.discardFiles()
        self.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
      },
      onSend: { [weak self] in self?.send() },
      onSendLater: { [weak self] in self?.sendLater() },
      onContinue: { [weak self] in self?.continueInApp() },
      onDone: { [weak self] in self?.finish() }
    ))
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)

    let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
      .flatMap { $0.attachments ?? [] }
    loading = Task {
      let (targets, credentials, store) = await Task.detached(priority: .userInitiated) {
        let targets = ShareTargets.load()
        let store = ShareHandoffStore.live
        let credentials = targets != nil ? ShareCredentialStore.live.load() : nil
        return (targets, credentials, store)
      }.value
      guard !Task.isCancelled else { return }
      model.configure(targets: targets, credentials: credentials, store: store, conversation: conversation)
      if targets != nil {
        await model.load(providers)
      } else {
        model.isLoading = false
      }
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    guard presentedViewController == nil,
          isBeingDismissed || parent?.isBeingDismissed == true else { return }
    if let coordinator = transitionCoordinator, coordinator.isInteractive {
      let model = model
      coordinator.notifyWhenInteractionChanges { context in
        guard !context.isCancelled else { return }
        MainActor.assumeIsolated { model?.dictation.teardown() }
      }
    } else {
      model?.dictation.teardown()
    }
  }

  /// However the sheet goes (a swipe down included), its own copies of
  /// shared files go with it; a saved share keeps its own.
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    loading?.cancel()
    model?.dictation.teardown()
    let activeSend = completed ? nil : sendTask
    let activeSave = saveTask
    activeSend?.cancel()
    if activeSend != nil || activeSave != nil {
      let model = model
      Task {
        if let activeSend { await activeSend.value }
        if let activeSave { await activeSave.value }
        model?.discardFiles()
      }
    } else {
      model?.discardFiles()
    }
  }

  @objc private func hostBecameActive() { model?.isHostActive = true }
  @objc private func hostResignedActive() { model?.isHostActive = false }

  /// The request completes or cancels once.
  private var completed = false

  private func finish() {
    guard !completed else { return }
    completed = true
    extensionContext?.completeRequest(returningItems: nil)
  }

  /// Commits `.sending` synchronously on `@MainActor`, waits for the server
  /// to take it, shows the checkmark, then closes.
  private func send() {
    guard let model, sendTask == nil, saveTask == nil, let prepared = model.beginSend() else { return }
    isModalInPresentation = true
    sendTask = Task {
      defer {
        self.sendTask = nil
        self.isModalInPresentation = model.isSendingOrSaving
      }
      guard let sent = await model.performSend(prepared) else { return }
      model.discardFiles()
      // The suggestion and the notification go, side by side and off the
      // main actor, while the checkmark lands; the sheet closes once both
      // have, or a second after the checkmark at most.
      let body = ShareComposition.notificationBody(
        text: prepared.text,
        images: prepared.imageCount,
        files: prepared.fileCount
      )
      let followUp = Task.detached {
        async let donated: Void = ShareSuggestion.donate(serverKey: sent.serverKey, sessionID: sent.sessionID, title: sent.title)
        async let notified: Void = ShareNotifier.sent(
          title: sent.title, body: body, serverKey: sent.serverKey, sessionID: sent.sessionID
        )
        _ = await (donated, notified)
      }
      try? await Task.sleep(for: ShareComposition.SendMotion.closeDelay)
      await Self.first(of: followUp, orAfter: .milliseconds(720))
      finish()
    }
  }

  /// Returns when `task` ends or `limit` passes, whichever is first; the
  /// task carries on either way.
  private static func first(of task: Task<Void, Never>, orAfter limit: Duration) async {
    let (ended, continuation) = AsyncStream<Void>.makeStream()
    let waiter = Task { await task.value; continuation.finish() }
    let timer = Task { try? await Task.sleep(for: limit); continuation.finish() }
    for await _ in ended {}
    waiter.cancel()
    timer.cancel()
  }

  private func sendLater() {
    guard let model, saveTask == nil, sendTask == nil, !model.isSendingOrSaving else { return }
    isModalInPresentation = true
    saveTask = Task {
      defer {
        self.saveTask = nil
        self.isModalInPresentation = model.isSendingOrSaving
      }
      if await model.sendLater() { finish() }
    }
  }

  /// Saves the share as the session's draft, then opens the app on it. A
  /// share extension has no API to open its app: like Telegram's Share to
  /// Story and Bluesky's extension, it asks the `UIApplication` found up the
  /// responder chain. Apple may close that path, so a notification to tap
  /// stands in when the app doesn't open.
  private func continueInApp() {
    guard let model, saveTask == nil, sendTask == nil, model.canContinue else { return }
    isModalInPresentation = true
    saveTask = Task {
      defer {
        self.saveTask = nil
        self.isModalInPresentation = model.isSendingOrSaving
      }
      guard await model.saveToContinue() else { return }
      let title = model.destination?.title ?? "OpenCode"
      openApp(ShareConversation.continueURL) { [weak self] opened in
        Task { @MainActor in
          if opened {
            self?.finish()
          } else if await ShareNotifier.continueInApp(title: title) {
            self?.finish()
          } else {
            model.phase = .continueManually
            self?.isModalInPresentation = model.isSendingOrSaving
          }
        }
      }
    }
  }

  private func openApp(_ url: URL, completion: @escaping @Sendable (Bool) -> Void) {
#if APP_STORE
    // The App Store build skips the responder-chain open: the notification opens the app.
    completion(false)
#else
    var responder: UIResponder? = self
    while let current = responder {
      if let application = current as? UIApplication {
        application.open(url, options: [:], completionHandler: completion)
        return
      }
      responder = current.next
    }
    completion(false)
#endif
  }
}