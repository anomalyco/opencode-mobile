import ComposableArchitecture
import SwiftUI

extension SessionView {
  var sessionLifecycle: some View {
    sessionScaffold
    // Keyed by visit and session: the drawer swaps the screen in place, a
    // draft opened from another draft starts a fresh task, and a draft
    // becoming its own session continues the one it started.
    .task(id: store.taskIdentity) {
      LabMarks.mark("session_task_started", sessionID: store.session?.id)
      store.send(.task)
    }
    .onAppear {
      resetDictationPresentation()
      resetLocationPresentation()
      store.send(.visibilityChanged(scenePhase == .active))
      markVisibleSession(scenePhase == .active)
      // A held mic's bar shows its scope at once.
      DotScopeRenderer.prepare()
    }
    .onChange(of: scenePhase) { _, phase in
      store.send(.sceneActiveChanged(phase == .active))
      store.send(.visibilityChanged(phase == .active))
      markVisibleSession(phase == .active)
      if phase != .active {
        photoFlights.reset()
        modelListFocusRestore.cancel()
        // A drag the system took mid-way settles rather than staying put.
        onePicker.settleInteraction()
      }
      if phase == .background { store.send(.sceneEnteredBackground) }
    }
    .onDisappear {
      modelListFocusRestore.cancel()
      photoFlights.reset()
      scrollEdgeBridge.sendTransition.cancel()
      cancelImageImport()
      mediaHost.stop()
      if store.isVisible { store.send(.visibilityChanged(false)) }
      markVisibleSession(false)
    }
    .onChange(of: store.isCovered) { _, _ in
      markVisibleSession(scenePhase == .active)
    }
  }

  var sessionWatchers: some View {
    floatingCallCoverage(sessionLifecycle)
    .onAppear {
      PickerTunables.register()
      ComposerMorphTunables.registerPlusMenuSheet()
    }
    // Also when the experiment is switched on over this session.
    .onChange(of: opening == nil, initial: true) { opening?.transcript = scrollEdgeBridge }
    .modifier(SessionTextPriority(store: store, reader: scrollEdgeBridge))
#if !APP_STORE
    .onChange(of: composerPlaygroundBridge?.commandGeneration) { _, _ in
      guard let commands = composerPlaygroundBridge?.drain() else { return }
      for command in commands {
        handlePlaygroundCommand(command)
      }
    }
#endif
    .onChange(of: store.session?.id) { _, _ in
      markVisibleSession(scenePhase == .active)
    }
    .onChange(of: store.runWorkGeneration) { _, _ in
      guard store.isVisible, !store.isRunning else { return }
      mediaHost.recheckMissing(server: store.server, directory: store.session?.directory)
    }
    .onChange(of: store.taskIdentity) { _, _ in
      cancelImageImport()
      mediaHost.stop()
      scrollEdgeBridge.resetShowsJumpButton()
      attachmentMenuRestoresFocus = false
      attachmentMenuPress.cancelled()
      var still = Transaction()
      still.disablesAnimations = true
      withTransaction(still) {
        attachmentMenu = .closed
        openCapsule = nil
      }
      resetPhotoSheet()
      closeModelPanels()
      resetRequestPanel()
      resetDictationPresentation()
      resetLocationPresentation()
      photoSelection.reset()
    }
  }
}
