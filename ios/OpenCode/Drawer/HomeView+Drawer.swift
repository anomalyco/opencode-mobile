import ComposableArchitecture
import SwiftUI
import UIKit

struct DrawerArchivedTrigger: Equatable {
  var visible: Bool
  var connected: Bool
  var serverID: String
}

extension HomeView {

  /// The drawer, the root of a navigation stack, so the Archived page
  /// pushes over it.
  func sessionDrawer(width: CGFloat, insets: EdgeInsets) -> some View {
    DrawerNavigation(store: store, selectedSessionID: drawerSelectedSessionID, select: { selectSession($0) }) {
      drawerContent(width: width, insets: insets)
    }
    .frame(width: width)
  }

  private func drawerContent(width: CGFloat, insets: EdgeInsets) -> some View {
    #if DEBUG
    if DrawerPerfProbe.isEnabled { DrawerPerfProbe.drawerBodyEvaluations += 1 }
    #endif
    DrawerTuningRegistration.registerIfNeeded()
    let headerTop = drawerHeaderTop
    let footerBottom = drawerFooterBottom(windowBottom: insets.bottom)
    // When a keyboard is on screen (held beside the open drawer, sliding with
    // the card, or rising/falling), UIKit's `UIScrollView` clamps its bottom
    // scroll-edge pocket to the keyboard's top while `.safeAreaBar` stays at
    // the drawer's bottom, inverting the pocket mid-list. `DrawerFooterBackdrop`
    // anchors the blur and fade to the controls at the drawer's bottom instead.
    let needsFallbackBottom: Bool = if #available(iOS 26, *) { false } else { true }
    let customBottom = needsFallbackBottom || DrawerTunables.bottomMode.value == .custom || DrawerKeyboardMonitor.shared.isKeyboardOnScreen
    return Group {
      sessionList(width: width, insets: insets, footerBottom: footerBottom, customBottom: customBottom)
    }
    .onChange(
      of: DrawerArchivedTrigger(
        visible: isDrawerVisible,
        connected: store.hasConnected,
        serverID: store.server.persistenceID
      ),
      initial: true
    ) { _, trigger in
      if trigger.visible, trigger.connected {
        store.send(.inboxSidebar(.archived(.listRequested)))
      }
    }
    .modifier(DrawerListPerfProbe.Marker())
    // The title and search, and New Session and Settings, lie over the list
    // rather than beside it: rows scroll on beneath them and soften into
    // their edges (a blur rising toward the top, a fade toward the bottom)
    // instead of stopping at a hard line. They set the list's insets, so the
    // first row starts below the title and the last scrolls clear of the
    // controls. The header is an inset with its own edge
    // (`DrawerHeaderBackdrop`): a top `safeAreaBar` holding the search field
    // crashes on iOS 27 as search filters the list.
    .safeAreaInset(edge: .top, spacing: 0) {
      drawerHeader
        .padding(.horizontal, DrawerMetrics.rowEdge)
        .padding(.top, insets.top + headerTop)
        .padding(.bottom, DrawerTunables.headerBottom.value)
        // The title band takes its own touches: a row scrolled beneath it is
        // never tapped, held, or dragged through the title.
        .background { Color.clear.contentShape(.rect) }
        .background(alignment: .top) {
          // Revealed by radius on the blur and opacity on the wash, so the
          // list at rest reads clear without placing a translucent superview
          // above the blur's UIVisualEffectView.
          DrawerHeaderBackdrop(
            opaque: reducedTransparency || contrast == .increased,
            safeTop: insets.top,
            scrollState: headerScroll
          )
        }
    }
    // The buttons are glass, so their bar (and its soft edge) starts part
    // way up them (`DrawerTunables.controlsReach`): rows run on behind their
    // upper part before softening. The buttons draw above their bar.
    .openCodeSafeAreaBar(edge: .bottom, spacing: 0) {
      drawerFloatingControls(width: width, insets: insets, footerBottom: footerBottom, customBottom: customBottom)
        .padding(.top, -drawerControlsReach)
    }
    // Reduce Transparency and Increase Contrast get the opaque, crisp edge.
    .openCodeScrollEdgeEffectStyle(hardBottomEdge ? .hard : .soft, for: .bottom)
    .openCodeScrollEdgeEffectHidden(customBottom, for: .bottom)
    .frame(width: width)
    .frame(maxHeight: .infinity)
    // Follows the active theme (or system appearance: white in light mode, black in dark).
    .background(ThemePalette.canvas)
    // Inside `.ignoresSafeArea()` so `DrawerNavigation`'s bottom safe area
    // never lifts the raised targets above the buttons' upper half.
    .overlay(alignment: .bottom) {
      drawerControlsRaisedTargets(insets: insets, footerBottom: footerBottom)
    }
    .ignoresSafeArea()
    #if DEBUG || PERF
    .coordinateSpace(.named(DrawerControlsTrace.space))
    #endif
  }

  private var hardBottomEdge: Bool {
    reducedTransparency || contrast == .increased || DrawerTunables.bottomEdge.value == .hard
  }

  /// The session list, a collection view (`DrawerListController`) reading
  /// Home's state itself. Only what this view knows (selection, environment,
  /// the gaps) and does (navigation, menus) is passed in.
  private func sessionList(width: CGFloat, insets: EdgeInsets, footerBottom: CGFloat, customBottom: Bool) -> some View {
    let inputs = DrawerListInputs(
      selectedSessionID: drawerSelectedSessionID,
      reducedMotion: reducedMotion,
      increasedContrast: contrast == .increased,
      isDrawerVisible: isDrawerVisible,
      customBottom: customBottom,
      hardBottomEdge: hardBottomEdge,
      topGap: DrawerTunables.topGap.value,
      bottomGap: DrawerTunables.bottomGap.value + drawerControlsReach,
      footerReach: drawerControlsReach,
      style: DrawerListStyle(),
      catchUpFocusRequests: catchUpFocusRequests,
      serverSwap: serverSwapTarget,
      serverCount: max(savedServers.count, 1)
    )
    let actions = DrawerListActions(
      select: { selectSession($0) },
      menu: { rowMenu($0, isPinned: $1) },
      openCatchUp: {
        opening.cancel()
        DrawerKeyboardHold.cardWillChange()
        closeSessionDrawer()
        store.send(.catchUpTapped)
      },
      openWhatsNew: {
        DrawerKeyboardHold.cardWillChange()
        store.send(.whatsNew(.buttonTapped))
      },
      footerTapped: { point in
        guard !search.isFocused else { return }
        let target = DrawerFooterHitTarget.target(
          at: point,
          drawerWidth: width,
          rowEdge: DrawerMetrics.rowEdge,
          rowBottom: insets.bottom + footerBottom,
          controlsHeight: drawerControlsHeight,
          newSessionWidth: drawerNewSessionWidth,
          trailingSlotWidth: DrawerTunables.footerHeight.value,
          showsCall: store.drawerShowsCallButton
        )
        switch target {
        case .newSession:
          if store.connectionStatus != .disconnected { startNewSessionFromDrawer() }
        case .call:
          triggerDrawerCallFromFooter()
        case .settings:
          openSettings()
        case nil:
          break
        }
      }
    )
    return GeometryReader { proxy in
      DrawerListView(
        store: store,
        pinDrag: pinDrag,
        timeReveal: timeReveal,
        headerScroll: headerScroll,
        shortcutMotion: shortcutMotion,
        serverSwap: serverSwap,
        search: search,
        inputs: inputs,
        actions: actions,
        safeArea: proxy.safeAreaInsets
      )
      .ignoresSafeArea()
    }
    .overlay(alignment: .topLeading) {
      #if DEBUG || PERF
      if DrawerTimeReveal.isTraced { DrawerRevealTrace(reveal: timeReveal) }
      if DrawerPinDrag.isTraced { DrawerPinDragTraceView(pinDrag: pinDrag) }
      #endif
    }
  }

  /// The part of New Session and Settings that rises above their bar
  /// (`controlsReach`) is laid out past the bar's top, where a touch goes to
  /// the list: a tap on Settings' upper half opened the row beneath it.
  /// These targets, over the list, take that strip's taps for the buttons.
  /// The bar must keep the real buttons: the system draws the soft edge only
  /// for controls the bar holds.
  private func drawerControlsRaisedTargets(insets: EdgeInsets, footerBottom: CGFloat) -> some View {
    HStack(spacing: 0) {
      Color.clear
        .frame(width: drawerNewSessionWidth)
        .contentShape(.rect)
        .onTapGesture { if store.connectionStatus != .disconnected { startNewSessionFromDrawer() } }
      Spacer(minLength: 0)
      if store.drawerShowsCallButton {
        Color.clear
          .frame(width: DrawerTunables.footerHeight.value)
          .contentShape(.rect)
          .onTapGesture { triggerDrawerCallFromFooter() }
      }
      Color.clear
        .frame(width: DrawerTunables.footerHeight.value)
        .contentShape(.rect)
        .onTapGesture { openSettings() }
    }
    .frame(height: drawerControlsReach)
    .padding(.horizontal, DrawerMetrics.rowEdge)
    // Up to the bar's top: the controls' height less what rises above it,
    // and the room below them.
    .padding(.bottom, drawerControlsHeight - drawerControlsReach + insets.bottom + footerBottom)
    .ignoresSafeArea()
    .modifier(DrawerSearchFocusHitTesting(state: search))
    .accessibilityHidden(true)
  }

  func startNewSessionFromDrawer() {
    guard store.connectionStatus != .disconnected else { return }
    opening.cancel()
    DrawerKeyboardHold.cardWillChange()
    endSearch()
    closeSessionDrawer()
    store.send(.newSessionTapped)
  }

  private func triggerDrawerCallFromFooter() {
    // As the Call button's lower half: out of it when idle, no tap while
    // disconnected, and no tap while a hung-up call's shape is still landing.
    let live = store.drawerCallIsLive
    if floatingCallCenter.isLanding, !live { return }
    if !live, store.connectionStatus == .disconnected { return }
    if !live { floatingCallCenter.breakoutFrom = floatingCallCenter.drawerCallButton }
    store.send(.drawerCallTapped)
  }

  /// Room above the title and search: search's centre sits on the session
  /// header buttons' centre line (`headerControls`), so beside the session
  /// (an iPad's sidebar, or the phone's drawer open over the card) they
  /// read as one row.
  private var drawerHeaderTop: CGFloat {
    TranscriptMetrics.clustered + (HeaderBlurTunables.buttonSize.value - DrawerSearchPill.size) / 2
  }

  /// Room below New Session and Settings: their centre sits on the resting
  /// composer's centre line, level with its + button.
  private func drawerFooterBottom(windowBottom: CGFloat) -> CGFloat {
    ComposerTunables.restingBottomGap(windowBottom: windowBottom)
      + (ComposerTunables.barHeight.value - DrawerTunables.footerHeight.value) / 2
  }

  /// New Session and Settings, pinned to the drawer's bottom. They never move
  /// with the keyboard: the drawer's host ignores it (`SessionDrawerContainer`),
  /// since laid out above the keyboard they rose as it did, and an inset the
  /// host failed to update (the keyboard going away while the drawer opened)
  /// left them stranded mid-drawer.
  private func drawerFloatingControls(width: CGFloat, insets: EdgeInsets, footerBottom: CGFloat, customBottom: Bool) -> some View {
    return VStack(spacing: 0) {
      VStack(spacing: 0) {
        // The Spacer is the gap: as an HStack item it would take a second
        // spacing beside the first, room New Session's words need.
        HStack(spacing: 0) {
          Button {
            startNewSessionFromDrawer()
          } label: {
            DrawerNewSessionLabel()
              .dynamicTypeSize(...DynamicTypeSize.accessibility1)
              // Dim the label, not the glass: a translucent pill lets the list
              // rows scrolling under it read straight through.
              .foregroundStyle(store.connectionStatus == .disconnected ? .tertiary : .primary)
              .openCodeGlass(in: .capsule, interactive: true)
              .openCodeTapTarget()
          }
          .buttonStyle(.plain)
          .disabled(store.connectionStatus == .disconnected)
          .accessibilityLabel("New Session")
          .accessibilityShowsLargeContentViewer {
            Label("New Session", systemImage: "square.and.pencil")
          }
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { drawerNewSessionWidth = $0 }
          Spacer(minLength: 12)
          DrawerFooterTrailing(store: store, openSettings: openSettings)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { drawerControlsHeight = $0 }
      }
      // The pill and the cog stand on the row highlights' outer edges.
      .padding(.horizontal, DrawerMetrics.rowEdge)
      .padding(.bottom, insets.bottom + footerBottom)
      // Their band takes its own touches, the disabled pill's included: a
      // row scrolled beneath them is never tapped through them.
      .background { Color.clear.contentShape(.rect) }
      .background(alignment: .bottom) {
        if customBottom {
          DrawerFooterBackdrop(
            opaque: hardBottomEdge,
            reach: drawerControlsReach,
            insetBottom: insets.bottom
          )
        }
      }
      .frame(width: width)
      .background {
        #if DEBUG || PERF
        if DrawerControlsTrace.isTraced { DrawerControlsTraceProbe(trace: controlsTrace) }
        #endif
      }
      // Search's keyboard covers them: fade them out of its way.
      .modifier(DrawerSearchFocusFade(state: search, reducedMotion: reducedMotion))
    }
    .overlay(alignment: .topLeading) {
      #if DEBUG || PERF
      if DrawerControlsTrace.isTraced { DrawerControlsTraceView(trace: controlsTrace) }
      #endif
    }
  }

  /// The screen Scrawl recordings name while nothing covers Home.
  var visibleScreenName: String {
    if store.catchUp != nil { return "Catch Up" }
    if isSessionDrawerPresented || store.isDrawerOpen { return "Sessions" }
    guard let top = store.topDetail else { return "Sessions" }
    if top.browser.pageID != nil { return "In-App Browser" }
    if !store.subagentStack.isEmpty { return "Session · subagent" }
    return top.session == nil ? "New Session" : "Session"
  }

  var tuningContext: TuningContext {
    if store.isSettingsShown { return .settings }
    if store.catchUp != nil { return .catchUp }
    // From the first frame of opening, not once it settles.
    return isSessionDrawerPresented || store.isDrawerOpen ? .drawer : .session
  }

  /// How far the buttons rise above their bar.
  var drawerControlsReach: CGFloat {
    drawerControlsHeight * min(max(DrawerTunables.controlsReach.value, 0), 1)
  }

  private func rowMenu(_ session: OpenCodeSession, isPinned: Bool) -> UIMenu {
    SessionRowMenu(store: store, session: session, isPinned: isPinned).uiMenu
  }

  /// Whether selecting `sessionID` changes what sits on screen (another
  /// session, a pushed subagent, or the root session’s open in-app browser).
  static func selectionChangesScreen(_ sessionID: String, in state: HomeFeature.State) -> Bool {
    state.sessionDetail?.session?.id != sessionID
      || !state.subagentStack.isEmpty
      || state.sessionDetail?.browser.isOpen == true
  }

  private func selectSession(_ sessionID: String) {
    if let session = answersBeforeOpening(sessionID) {
      let serverID = store.server.persistenceID
      DrawerKeyboardHold.cardWillChange()
      opening.answer(sessionID, as: arrival(of: session)) {
        guard store.server.persistenceID == serverID else { return nil }
        return rows(of: session)
      } current: {
        currentRows()
      } then: {
        // Server switched before the frame arrived: keep the new server's screen.
        guard store.server.persistenceID == serverID else {
          opening.putBack()
          endSearch()
          closeSessionDrawer()
          return
        }
        let wasAlreadyOpen = store.sessionDetail?.session?.id == sessionID
        chosenSessionID = sessionID
        store.send(.sessionTapped(sessionID))
        // Gone meanwhile, or already opened while rows were held (so SwiftUI
        // won't push another update): restore the current session's rows and send.
        if store.sessionDetail?.session?.id != sessionID || wasAlreadyOpen { opening.putBack() }
        endSearch()
        closeSessionDrawer()
      }
      return
    }
    opening.cancel()
    let changesScreen = Self.selectionChangesScreen(sessionID, in: store.state)
    // Another session opens with the keyboard down from its first frame.
    if changesScreen { DrawerKeyboardHold.cardWillChange() }
    // An uncached session keeps the old one's card until it loads; the
    // drawer closes onto the one chosen, in the same update.
    chosenSessionID = sessionID
    if changesScreen {
      store.send(.sessionTapped(sessionID))
    } else if store.state.isHidden(sessionID) {
      store.send(.unhideSession(sessionID))
    }
    endSearch()
    closeSessionDrawer()
  }

  /// Quick Session Opening: the drawer and the header answer a tap at once,
  /// and the session follows on the next frame (`SessionOpening`). Only for a
  /// session taking the root's place under a phone's open drawer.
  private func answersBeforeOpening(_ sessionID: String) -> OpenCodeSession? {
    guard opensSessionsQuickly, !reducedMotion, !UIAccessibility.isVoiceOverRunning, isSessionDrawerPresented,
          store.catchUp == nil, store.subagentStack.isEmpty,
          let detail = store.sessionDetail, detail.session?.id != sessionID, !detail.browser.isOpen,
          let session = store.sessions.first(where: { $0.id == sessionID }), session.parentID == nil else { return nil }
    return session
  }

  private func rows(of session: OpenCodeSession) -> SessionTranscriptView? {
    guard let bridge = opening.transcript, let detail = store.state.openingRows(of: session) else { return nil }
    return rows(from: Store(initialState: detail) { EmptyReducer() }, in: bridge)
  }

  private func currentRows() -> SessionTranscriptView? {
    guard let bridge = opening.transcript,
          let detail = store.scope(\.sessionDetail, action: \.sessionDetail.presented) else { return nil }
    return rows(from: detail, in: bridge)
  }

  private func rows(from store: StoreOf<SessionFeature>, in bridge: SessionScrollEdgeBridge) -> SessionTranscriptView {
    SessionTranscriptView(
      store: store, scrollEdgeBridge: bridge, dismissKeyboard: {}, onPreviewImage: { _ in }, onOpenFile: { _ in },
      top: .init(), holdsWorking: serverConnectionNotice != nil
    )
  }

  /// nil while the screen it replaces shows more of its own than its rows and its name.
  private func arrival(of session: OpenCodeSession) -> SessionOpening.Arrival? {
    guard let detail = store.sessionDetail, detail.session != nil, detail.errorMessage == nil, !detail.hasPromptContent,
          !detail.isAnsweringRequest, detail.voice == nil else { return nil }
    return SessionOpening.Arrival(
      identity: TranscriptIdentity(serverID: store.server.persistenceID, visit: 0, sessionID: session.id),
      title: SessionView.headerTitle(of: session),
      project: SessionListContext.project(for: session, in: store.projects)?.name
    )
  }

  /// Cancels a pending Quick Session Opening and keeps `isSessionDrawerPresented`
  /// aligned with the drawer controller, which already began closing on the tap.
  func cancelOpening() {
    guard opening.isAnswering else { return }
    opening.cancel()
    closeSessionDrawer()
  }

  /// Opens a session from a hardware keyboard shortcut (⌘1–⌘9, ⌥⌘↑/⌥⌘↓).
  /// Unlike `selectSession`, checks `topDetail?.session?.id` so pressing a
  /// root session’s shortcut while viewing a pushed subagent sends
  /// `.sessionTapped` and pops back to the root, while already viewing that
  /// session on top is a quiet no-op.
  func selectSessionFromShortcut(_ sessionID: String) {
    let wasAnswering = opening.isAnswering
    opening.cancel()
    guard store.topDetail?.session?.id != sessionID else {
      if wasAnswering { closeSessionDrawer() }
      return
    }
    DrawerKeyboardHold.cardWillChange()
    if selectedSessionID != sessionID { chosenSessionID = sessionID }
    store.send(.sessionTapped(sessionID))
    endSearch()
    closeSessionDrawer()
  }

  /// Opens the sidebar or slide-over drawer if hidden and focuses search (⌘F).
  func focusDrawerSearchFromShortcut() {
    let usesSidebar = !store.showsDrawerLabel
    if usesSidebar {
      if !store.isSidebarShown {
        store.send(.settings(.sidebarToggled))
      }
    } else if !isSessionDrawerPresented {
      setSessionDrawerPresented(true)
    }
    if !search.isSearching {
      withAnimation(DrawerSearchPill.morph(opening: true, reduceMotion: reducedMotion)) {
        search.isSearching = true
      }
    }
    DrawerKeyboardHold.setDrawerSearching(true)
    search.requestFocus()
  }

  /// Starts composer dictation when the hardware-keyboard shortcut is held.
  /// Locks the hold immediately so the waveform bar shows without finger-drag
  /// guides, while keeping the draft untouched until release or cancel.
  func startDictationFromShortcut(in window: UIWindow?) -> Int? {
    guard !SessionKeyboardShortcuts.isBlockedByOverlay(
      state: store.state,
      isBlockedByAppOverlay: isBlockedByAppOverlay,
      hasPresentedModal: SessionKeyboardShortcuts.hasPresentedModalController(in: window)
    ) else { return nil }
    guard !search.isSearching, store.search.isEmpty else { return nil }
    guard !(store.showsDrawerLabel && isSessionDrawerPresented) else { return nil }
    guard store.sessionDetail?.callOwnsAudio != true else { return nil }
    guard let top = store.topDetail, !top.isDictating, !top.isFinishingDictation else { return nil }
    if let topID = store.subagentStack.ids.last {
      store.send(.subagentStack(.element(id: topID, action: .micPressBegan)))
      store.send(.subagentStack(.element(id: topID, action: .micPressInterrupted)))
    } else {
      store.send(.sessionDetail(.presented(.micPressBegan)))
      store.send(.sessionDetail(.presented(.micPressInterrupted)))
    }
    guard let started = store.topDetail, started.isDictating else { return nil }
    return started.dictationRecording
  }

  /// Finishes the keyboard-held dictation matching `recording` and inserts its words into the draft.
  func finishDictationFromShortcut(recording: Int) {
    if let child = store.subagentStack.last(where: { $0.isDictating && $0.dictationRecording == recording }) {
      store.send(.subagentStack(.element(id: child.id, action: .dictationInsertTapped)))
    } else if let detail = store.sessionDetail, detail.isDictating, detail.dictationRecording == recording {
      store.send(.sessionDetail(.presented(.dictationInsertTapped)))
    }
  }

  /// Discards the keyboard-held dictation matching `recording` without touching the draft.
  func cancelDictationFromShortcut(recording: Int) {
    if let child = store.subagentStack.last(where: { $0.isDictating && $0.dictationRecording == recording }) {
      store.send(.subagentStack(.element(id: child.id, action: .micPressCancelled)))
    } else if let detail = store.sessionDetail, detail.isDictating, detail.dictationRecording == recording {
      store.send(.sessionDetail(.presented(.micPressCancelled)))
    }
  }

  /// The drawer's own spring (`Motion.release`, `SessionDrawerContainer`)
  /// is the one curve: no SwiftUI animation wraps the change.
  func setSessionDrawerPresented(_ presented: Bool) {
    isSessionDrawerPresented = presented
  }

  func closeSessionDrawer() {
    pinDrag.cancelDrag()
    setSessionDrawerPresented(false)
  }

  /// Settings pushes over the open drawer, which waits beneath it.
  func openSettings() {
    store.send(.settingsTapped)
  }
}

/// The footer's trailing controls: the Call button and Settings in one
/// glass capsule (`glassEffectUnion`), each a `footerHeight` square.
/// Without a call to offer or show (Voice not set up) the capsule is
/// Settings' circle alone: Settings keeps its square and place, and the
/// call's half folds into it. It also tells the floating call whether the
/// drawer is open (`isDrawerOpen`), so a call ending lands in the call's
/// half only while it shows. Its own view, so a call's changes redraw only it.
private struct DrawerFooterTrailing: View {
  let store: StoreOf<HomeFeature>
  let openSettings: () -> Void
  @Namespace private var glass
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.floatingCallCenter) private var floatingCallCenter

  var body: some View {
    let showsCall = store.drawerShowsCallButton
    let size = DrawerTunables.footerHeight.value
    Group {
      if #available(iOS 26, *) {
        GlassEffectContainer(spacing: 0) {
          HStack(spacing: 0) {
            if showsCall {
              DrawerCallButton(store: store)
                .frame(width: size, height: size)
                .openCodeTapTarget()
                // tap-target: ok the button fills its half (`contentShape(.rect)`).
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectUnion(id: "footer", namespace: glass)
                .transition(.opacity)
            }
            settingsButton
              .frame(width: size, height: size)
              .openCodeTapTarget()
              // tap-target: ok the button fills its square (`contentShape(.rect)`).
              .glassEffect(.regular.interactive(), in: .capsule)
              .glassEffectUnion(id: "footer", namespace: glass)
              // The call's half stands left of Settings: the orb breaks out of
              // it, and a call ending with the drawer open lands there.
              .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { settings in
                let slot = settings.offsetBy(dx: -settings.width, dy: 0)
                floatingCallCenter.drawerCallButton = store.drawerShowsCallButton ? DrawerCallButton.circle(in: slot) : nil
              }
          }
        }
      } else {
        HStack(spacing: 0) {
          if showsCall {
            DrawerCallButton(store: store)
              .frame(width: size, height: size)
              .openCodeTapTarget()
              .transition(.opacity)
          }
          settingsButton
            .frame(width: size, height: size)
            .openCodeTapTarget()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { settings in
              let slot = settings.offsetBy(dx: -settings.width, dy: 0)
              floatingCallCenter.drawerCallButton = store.drawerShowsCallButton ? DrawerCallButton.circle(in: slot) : nil
            }
        }
        .openCodeGlass(in: .capsule) // tap-target: ok each button inside owns its 44 pt target
      }
    }
    .animation(store.isDrawerOpen && store.hasConnected ? Motion.layout.animation(showsCall ? .enter : .exit, reduceMotion: reducedMotion) : nil, value: showsCall)
    .onChange(of: store.isDrawerOpen, initial: true) { _, open in floatingCallCenter.isDrawerOpen = open }
    .onChange(of: showsCall) { _, shows in if !shows { floatingCallCenter.drawerCallButton = nil } }
    .onDisappear {
      floatingCallCenter.isDrawerOpen = false
      floatingCallCenter.drawerCallButton = nil
    }
  }

  private var settingsButton: some View {
    Button {
      openSettings()
    } label: {
      Label("Settings", systemImage: "gearshape.fill")
        .labelStyle(.iconOnly)
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Settings")
    .accessibilityShowsLargeContentViewer {
      Label("Settings", systemImage: "gearshape.fill")
    }
  }
}

/// The drawer's Call button, the footer capsule's half beside Settings and
/// the app's one call button. Idle it starts a call on the screen behind
/// the drawer, else the last viewed session (`drawerCallTapped`); during a
/// call it shows the call is live (green), and a tap grows the orb into its
/// card. The orb breaks out of, and a call ending with the drawer open lands
/// fading into, a circle in its half (`FloatingCallCenter.drawerCallButton`).
/// Its glass is the footer's capsule.
struct DrawerCallButton: View {
  let store: StoreOf<HomeFeature>
  @Environment(\.floatingCallCenter) private var floatingCallCenter
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @State private var frame: CGRect = .zero

  /// The circle a floating call breaks out of and lands back in, centred in
  /// the button's half, a composer control's size.
  static func circle(in square: CGRect) -> CGRect {
    let diameter = ComposerTunables.buttonDiameter.value
    return CGRect(x: square.midX - diameter / 2, y: square.midY - diameter / 2, width: diameter, height: diameter)
  }

  var body: some View {
    // A hung-up call's shape is still landing in it: it reads live until
    // the shape has landed, and takes no tap meanwhile, so a redial never
    // starts under the last call's landing.
    let landing = floatingCallCenter.isLanding
    let live = store.drawerCallIsLive || landing
    let disconnected = !live && store.connectionStatus == .disconnected
    Button {
      // Idle, the orb breaks out of this half.
      if !live, frame.width > 0 { floatingCallCenter.breakoutFrom = Self.circle(in: frame) }
      store.send(.drawerCallTapped)
    } label: {
      Image(systemName: live ? "phone.badge.waveform.fill" : "phone.fill")
        .foregroundStyle(live ? AnyShapeStyle(.green) : AnyShapeStyle(disconnected ? .tertiary : .primary))
        .contentTransition(.symbolEffect(.replace))
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(disconnected || (landing && !store.drawerCallIsLive))
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
      frame = $0
      if store.drawerShowsCallButton, $0.width > 0 {
        floatingCallCenter.drawerCallButton = Self.circle(in: $0)
      }
    }
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: live)
    .accessibilityLabel(live ? "Show Call" : "Start Call")
    .accessibilityValue(live ? "Call in progress" : "")
    .accessibilityIdentifier("drawer-call")
    .accessibilityShowsLargeContentViewer {
      Label(live ? "Show Call" : "Start Call", systemImage: "phone.fill")
    }
  }
}

/// New Session's label in its pill. The symbol's ink sits as far from the
/// pill's leading end as from its top at every text size (OC-477), so its
/// leading padding shrinks as the symbol grows; the trailing stays
/// `footerPadding`.
struct DrawerNewSessionLabel: View {
  /// The symbol's ink height at body size, scaled with the (capped) text.
  @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = 17
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  /// The label's width with its words at their smallest scale.
  @State private var smallestLabelWidth: CGFloat = 0

  var body: some View {
    // At accessibility sizes, beside the call button and Settings, the words
    // may not fit a phone's drawer: a circle like theirs, named by the Large
    // Content Viewer, rather than “New S…”. `ViewThatFits` measures the
    // label at full size, so its ideal width is the smallest it scales to:
    // the words stay whenever they fit at `minimumScaleFactor`.
    if dynamicTypeSize.isAccessibilitySize {
      ViewThatFits(in: .horizontal) {
        label
          .frame(idealWidth: smallestLabelWidth > 0 ? smallestLabelWidth : nil)
        symbol
          .offset(x: -bearing)
          .frame(width: height, height: height)
      }
      .background {
        smallestLabel
          .fixedSize()
          .hidden()
          .accessibilityHidden(true)
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { smallestLabelWidth = $0 }
      }
    } else {
      label
    }
  }

  private static let minimumScale: CGFloat = 0.7

  private var height: CGFloat { DrawerTunables.footerHeight.value }
  private var bearing: CGFloat { DrawerTunables.footerGlyphBearing.value * glyph / 17 }

  private var symbol: some View {
    // Its pencil weighs its mass low: lifted, the symbol's blurred
    // optical centre sits on the end-cap's centre.
    Image(systemName: "square.and.pencil")
      .offset(y: -DrawerTunables.footerGlyphRise.value * glyph / 17)
      .font(.body.weight(.semibold))
  }

  private var label: some View {
    padded(Label {
      Text("New Session")
    } icon: {
      symbol
    }
      .font(.body.weight(.semibold))
      .lineLimit(1)
      .minimumScaleFactor(Self.minimumScale))
  }

  /// The label with its words as small as `minimumScaleFactor` lets them
  /// get (the symbol doesn't scale), for its smallest width.
  private var smallestLabel: some View {
    padded(Label {
      Text("New Session")
        .font(.system(size: glyph * Self.minimumScale, weight: .semibold))
    } icon: {
      symbol
    }
      .font(.body.weight(.semibold))
      .lineLimit(1))
  }

  private func padded(_ label: some View) -> some View {
    label
      .padding(.leading, max(4, (height - glyph) / 2 - bearing))
      .padding(.trailing, DrawerTunables.footerPadding.value)
      .frame(minHeight: height)
  }
}

/// The drawer's, Catch Up's and Server Flow's knobs, listed in the Tuning
/// Panel while tuning is on. A registration takes a lock per knob and the
/// drawer's body runs often; nothing ever unregisters these, so each store
/// registers them once, the first body after tuning turns on (turning it on
/// bumps the revision every tunable read observes).
@MainActor
enum DrawerTuningRegistration {
  private static var registered = Set<ObjectIdentifier>()

  static func registerIfNeeded(in store: TuningStore = .shared) {
    guard store.isEnabled, registered.insert(ObjectIdentifier(store)).inserted else { return }
    DrawerTunables.register(in: store)
    CatchUpTunables.register(in: store)
    ServerFlowTunables.register(in: store)
  }
}
