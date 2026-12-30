import AVFoundation
import ComposableArchitecture
import SwiftUI
import UIKit

/// Photos, video, audio and files, full screen. Media opens in one dark room:
/// swipe between pages, pinch or double-tap to zoom, tap to show or hide the
/// controls, drag down to put it back. Documents, and anything opened from
/// one, keep a navigation bar, where Back matters.
struct FullscreenViewer: View {
  let viewer: MediaViewerState
  @Bindable private var store: StoreOf<FullscreenViewerFeature>
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @State private var player = MediaViewerPlayer()
  @State private var airPlay = AirPlayRouteMonitor()
  @State private var pictureInPicture: MediaPiPSession
  /// Opened from a floating video, which is still on its way back.
  @State private var isLandingFromPiP: Bool
  /// The page whose video is drawing, in place of its poster.
  @State private var liveVideoID: String?
  /// Bumped by the menu's choices, for their haptic.
  @State private var choices = 0

  /// At this width the transport and the actions share a row.
  private static let wideWidth: CGFloat = 700
  /// Past this many pages the title counts them while the filmstrip moves.
  private static let countedPages = 30

  /// `pictureInPicture` is the presenter's: with one, a video can go on
  /// floating after the viewer closes.
  init(store: StoreOf<FullscreenViewerFeature>, viewer: MediaViewerState, pictureInPicture: MediaPiPSession? = nil) {
    self.viewer = viewer
    self.store = store
    let session = pictureInPicture ?? MediaPiPSession(outlivesViewer: false)
    _pictureInPicture = State(initialValue: session)
    _isLandingFromPiP = State(initialValue: session.coordinator.isActive)
    viewer.statusBarHidden = !(store.isShowingControls || UIAccessibility.isVoiceOverRunning)
    let source = store.documents.first ?? store.selectedPage
    viewer.show(sourceID: source?.id, image: source.flatMap { MediaPageThumbnail.flightImage(for: $0, server: store.preview.server) })
  }

  static func controlsAreVisible(isShowingControls: Bool, voiceOver: Bool, chromeHidden: Bool) -> Bool {
    (isShowingControls || voiceOver) && !chromeHidden
  }

  /// A recording has nothing to look at behind its controls: they stay.
  private var showsControls: Bool { store.isShowingControls || store.selectedPage?.kind == .audio }

  private var controlsVisible: Bool {
    Self.controlsAreVisible(isShowingControls: showsControls, voiceOver: voiceOver, chromeHidden: viewer.chromeHidden)
  }

  private var usesNavigation: Bool {
    !store.documents.isEmpty || store.selectedPage.map { !$0.kind.isMedia } ?? false
  }

  var body: some View {
    Group {
      if usesNavigation, let root = store.state.filePage(at: 0) {
        documents(root)
      } else {
        darkRoom
      }
    }
    .task { await store.send(.task).finish() }
    .modifier(MediaViewerAlerts(store: store))
    .background(ActivitySharePresenter(file: store.shareURL) { store.send(.shareDismissed) })
    // The image flies home from the viewer, never from under the editor.
    .fullScreenCover(item: $store.scope(\.drawing, action: \.drawing), onDismiss: {
      if store.closesAfterDrawing { viewer.dismiss() }
    }) { drawing in
      ImageDrawingEditor(store: drawing)
    }
    .modifier(playbackSync)
    .modifier(presentationSync)
    .haptic(.selection, trigger: choices)
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
      store.send(.memoryWarning)
    }
    .onDisappear(perform: disappeared)
  }

  private func disappeared() {
    // The drawing editor covers the viewer, which comes back as it was.
    guard store.drawing == nil else { return }
    if pictureInPicture.outlivesViewer, pictureInPicture.coordinator.isActive, store.selectedPage?.playback != nil {
      pictureInPicture.keep(TranscriptImagePreview(id: store.selectedID, pages: store.preview.pages, server: store.preview.server))
      store.send(.continuedInPictureInPicture)
    }
    player.attach(nil)
    airPlay.stop()
    if !pictureInPicture.outlivesViewer { pictureInPicture.coordinator.detach() }
    store.send(.disappeared)
  }

  // MARK: Keeping up

  private var playbackSync: MediaPlaybackSync {
    MediaPlaybackSync(
      store: store, player: player, airPlay: airPlay,
      showsTime: controlsVisible && store.selectedPage?.kind.isTimeBased == true,
      looksForRoutes: controlsVisible && store.selectedPage?.isVideo == true,
      holdsControls: voiceOver || switchControl
    )
  }

  private var presentationSync: MediaPresentationSync {
    MediaPresentationSync(
      store: store, viewer: viewer, pictureInPicture: pictureInPicture,
      liveVideoID: liveVideoID, showsStatusBar: showsControls || voiceOver, isLandingFromPiP: $isLandingFromPiP
    )
  }

  // MARK: The dark room

  private typealias Page = TranscriptImagePreview.Page

  /// The same room for one page or a thousand.
  private var darkRoom: some View {
    let isLoneFile = store.preview.pages.count == 1 && store.selectedPage.map(isFile) == true
    return pager(tracksFlight: true)
      .overlay {
        if controlsVisible, let page = store.selectedPage {
          controls(page, isInRoom: true).transition(.opacity)
        }
      }
      .animation(Motion.swap.animation(controlsVisible ? .enter : .exit, reduceMotion: reduceMotion), value: controlsVisible)
      .environment(\.colorScheme, .dark)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier(isLoneFile ? "agent-file-viewer" : "media-viewer")
  }

  /// Opened by its path, so Close goes by the file viewer's ID.
  private func isFile(_ page: Page) -> Bool {
    !store.allowsRemove && page.isFilePage && page.id == page.file?.reference.zoomSourceID
  }

  private func pager(tracksFlight: Bool) -> some View {
    MediaPagerView(
      preview: store.preview,
      selectedID: store.selectedID,
      isScrubbing: store.isScrubbingFilmstrip,
      reducesMotion: reduceMotion,
      onSelect: { store.send(.pageSelected($0)) }
    ) { id in
      MediaViewerPage(
        id: id, store: store, viewer: viewer, playback: player.observer,
        pictureInPicture: isLandingFromPiP ? nil : pictureInPicture.coordinator,
        tracksFlight: tracksFlight,
        onVideoReady: { ready in
          if ready { liveVideoID = id } else if liveVideoID == id { liveVideoID = nil }
        }
      )
      // Its own hosting controller starts from a fresh environment.
      .environment(\.colorScheme, .dark)
      .environment(\.mediaViewer, viewer)
      .transformEnvironment(\._accessibilityReduceMotion) { if reduceMotion { $0 = true } }
    }
    .ignoresSafeArea()
  }

  // MARK: Controls

  /// The bars around a page: `isInRoom` leaves the title and actions to the
  /// navigation bar when there is one.
  private func controls(_ page: Page, isInRoom: Bool) -> some View {
    GeometryReader { proxy in
      VStack(spacing: 0) {
        if isInRoom { topBar(page, width: proxy.size.width) }
        Spacer(minLength: 0)
        bottomStack(page, width: proxy.size.width, showsActions: isInRoom)
      }
      .padding(.vertical, 8)
      .frame(width: proxy.size.width, height: proxy.size.height)
    }
  }

  private func topBar(_ page: Page, width: CGFloat) -> some View {
    ZStack {
      if page.displayTitle != nil || page.detail != nil {
        title(page)
          .foregroundStyle(.white)
          .padding(.horizontal, 16)
          .padding(.vertical, 5)
          .frame(minHeight: 44)
          .openCodeGlass(in: .capsule, tint: MediaFrame.controlCircleTint)
          // Clear of Close and AirPlay, whose sides it's centred between.
          .frame(maxWidth: max(120, width - 144))
          .allowsHitTesting(false)
      }
      HStack {
        close(isFile: isFile(page))
        Spacer(minLength: 0)
        if page.isVideo, airPlay.multipleRoutesDetected {
          AirPlayRouteButton(size: 44).transition(.opacity)
        }
      }
    }
    .padding(.horizontal, 16)
  }

  /// At this width the 560 pt transport can sit truly centred with room for
  /// the trailing action capsule on both sides (16 + 200 + 12 + 560 + 12 + 200 + 16).
  private static let centeredTransportWidth: CGFloat = 1_016

  /// The transport is on top, so turning from a photo to a video adds a row
  /// without moving the filmstrip or the actions.
  private func bottomStack(_ page: Page, width: CGFloat, showsActions: Bool) -> some View {
    let isWide = width >= Self.wideWidth
    let showsTransport = page.kind.isTimeBased && page.playback != nil
    return VStack(spacing: 12) {
      if isWide {
        if showsFilmstrip { filmstrip }
        HStack(spacing: 12) {
          if width >= Self.centeredTransportWidth {
            // Balanced halves so the transport stays centred on wide screens.
            ZStack { removeButton }.frame(maxWidth: .infinity, alignment: .leading)
            if showsTransport {
              transport(page).frame(maxWidth: 560).layoutPriority(1).transition(.opacity)
            }
            ZStack { if showsActions { actionCapsule(page) } }
              .frame(maxWidth: .infinity, alignment: .trailing)
          } else {
            // Portrait iPad: fill flush from the 16 pt margin to the actions.
            removeButton
            if showsTransport {
              transport(page).transition(.opacity)
            } else {
              Spacer(minLength: 0)
            }
            if showsActions { actionCapsule(page) }
          }
        }
        .padding(.horizontal, 16)
      } else {
        if showsTransport {
          transport(page).padding(.horizontal, 16).transition(.opacity)
        }
        if showsFilmstrip { filmstrip }
        if showsActions {
          HStack(spacing: 12) {
            removeButton
            Spacer(minLength: 0)
            actionCapsule(page)
          }
          .padding(.horizontal, 16)
        }
      }
    }
    .animation(Motion.swap.animation(showsTransport ? .enter : .exit, reduceMotion: reduceMotion), value: showsTransport)
  }

  private func transport(_ page: Page) -> some View {
    MediaTransportBar(playback: player.observer, style: .fullscreen, isAudio: page.kind == .audio)
  }

  /// For everyone, once there's more than one page. A phone on its side has
  /// too little height left for it.
  static func showsFilmstrip(pages: Int, isCompactHeight: Bool) -> Bool { pages >= 2 && !isCompactHeight }

  private var showsFilmstrip: Bool {
    Self.showsFilmstrip(pages: store.preview.pages.count, isCompactHeight: verticalSizeClass == .compact)
  }

  private var filmstrip: some View {
    MediaFilmstripScrubber(
      pages: store.preview.pages,
      selectedIndex: store.state.selectedIndex ?? 0,
      server: store.preview.server,
      onScrubBegan: { store.send(.filmstripScrubBegan) },
      onScrubSelect: { store.send(.filmstripScrubbed($0)) },
      onScrubEnded: { store.send(.filmstripScrubEnded) },
      onTapSelect: { store.send(.filmstripTapped($0)) },
      onTileUnavailable: { store.send(.filmstripTileUnavailable($0)) }
    )
  }

  @ViewBuilder private var removeButton: some View {
    if store.allowsRemove {
      Button("Remove", systemImage: "trash", role: .destructive) { store.send(.removeTapped) }
        .labelStyle(.iconOnly)
        .foregroundStyle(.red)
        .openCodeGlassButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .disabled(store.isDiscarded)
        .accessibilityIdentifier("image-gallery-remove")
    }
  }

  private func actionCapsule(_ page: Page) -> some View {
    HStack(spacing: 4) { actions(page) }
      .foregroundStyle(.white)
      .buttonStyle(.plain)
      .padding(.horizontal, 6)
      .frame(height: 48)
      .openCodeGlass(in: .capsule, interactive: true, tint: MediaFrame.controlCapsuleTint) // tap-target: ok individual 44 pt controls
      .fixedSize()
  }

  private func title(_ page: Page) -> some View {
    VStack(spacing: 1) {
      if let title = page.displayTitle {
        Text(title).font(page.kind.isMedia ? .subheadline.weight(.semibold) : .headline)
          .truncationMode(.middle).accessibilityIdentifier("image-gallery-title")
      }
      if let detail = countText ?? page.detail {
        Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          .truncationMode(.middle).accessibilityIdentifier("image-gallery-detail")
      }
    }
    .lineLimit(1)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .accessibilityElement(children: .contain)
  }

  /// “312 of 1,000”, only while the filmstrip is crossing a long gallery.
  private var countText: String? {
    let count = store.preview.pages.count
    guard store.isScrubbingFilmstrip, count > Self.countedPages, let index = store.state.selectedIndex else { return nil }
    return "\((index + 1).formatted()) of \(count.formatted())"
  }

  private func close(isFile: Bool) -> some View {
    Button { store.send(.closeTapped) } label: {
      Image(systemName: "xmark")
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(.white)
        .openCodeGlassCircle(44, tint: MediaFrame.controlCircleTint)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Close")
    .accessibilityIdentifier(isFile ? "agent-file-done" : "image-gallery-close")
  }

  // MARK: Actions

  @ViewBuilder private func actions(_ page: Page) -> some View {
    if case .ready(.markdown, _) = page.phase {
      Button(page.showsSource ? "Preview" : "Source") { store.send(.toggleSource) }
        .accessibilityLabel(page.showsSource ? "Show Preview" : "Show Source")
        .accessibilityValue(page.showsSource ? "Source" : "Preview")
        .accessibilityIdentifier("agent-file-source-toggle")
    }
    if page.showsSource {
      button(store.wrapsLines ? "Don’t Wrap Lines" : "Wrap Lines", store.wrapsLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing", .toggleWrap)
    }
    if store.allowsDrawing, page.kind == .image || page.isVideo {
      button("Draw on Image", "pencil.tip.crop.circle", .drawTapped)
        .disabled(page.isVideo ? page.playback?.isItemReady != true : page.original != nil || page.originalFailed || page.image == nil)
        .accessibilityIdentifier("image-gallery-draw")
    }
    if page.kind == .image || page.isVideo { saveButton(page) }
    shareButton(page)
    if page.kind.isMedia { moreMenu(page) }
  }

  private func saveButton(_ page: Page) -> some View {
    let phase = store.state.savePhase(for: page.id)
    let isSavingAnother = store.savePhase.isBusy && store.savingPageID != page.id
    return Button { store.send(.saveTapped) } label: {
      MediaSaveGlyph(phase: phase).openCodeTapTarget()
    }
    .disabled(isSavingAnother || page.isUnavailable || (page.isVideo ? !page.canShareMovie : page.image == nil))
    .accessibilityLabel("Save to Photos")
    .accessibilityValue(phase.accessibilityValue ?? "")
    .accessibilityShowsLargeContentViewer { Label("Save to Photos", systemImage: "square.and.arrow.down") }
    .accessibilityIdentifier("image-gallery-save")
  }

  @ViewBuilder private func shareButton(_ page: Page) -> some View {
    if let progress = store.shareProgress {
      ProgressView().tint(page.kind.isMedia ? .white : nil).frame(width: 44, height: 44)
        .accessibilityLabel("Downloading to share").accessibilityValue(progress)
        .accessibilityIdentifier("agent-file-share-progress")
    } else if page.kind.isMedia || page.isReady {
      button("Share", "square.and.arrow.up", .shareTapped)
        .disabled(page.isVideo ? !page.canShareMovie : page.image == nil && !page.isReady)
        .accessibilityIdentifier(page.isFilePage ? "agent-file-share" : "image-gallery-share")
    }
  }

  private func moreMenu(_ page: Page) -> some View {
    Menu {
      MediaMoreMenu(
        page: page, playback: page.playback == nil ? nil : player.observer,
        canFloat: page.isVideo && pictureInPicture.coordinator.isPossible,
        choose: { change in
          player.isMenuOpen = false
          choices += 1
          change()
        },
        float: { pictureInPicture.coordinator.toggle() },
        copyImage: { store.send(.copyImageTapped) },
        copyPath: { store.send(.copyPathTapped) }
      )
      .onAppear { player.isMenuOpen = true }
      .onDisappear { player.isMenuOpen = false }
    } label: {
      Image(systemName: "ellipsis").font(.body.weight(.medium)).openCodeTapTarget()
    }
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .disabled(page.playback == nil && page.image == nil && page.copyablePath == nil)
    .accessibilityLabel("More")
    .accessibilityIdentifier("image-gallery-more")
  }

  private func button(_ label: String, _ symbol: String, _ action: FullscreenViewerFeature.Action) -> some View {
    Button { store.send(action) } label: {
      Image(systemName: symbol).font(.body.weight(.medium)).openCodeTapTarget()
    }
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .accessibilityLabel(label)
    .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
  }

  // MARK: Documents

  private func documents(_ root: Page) -> some View {
    NavigationStack(path: Binding(
      get: { Array(store.documents.indices) },
      set: { store.send(.popToDepth($0.count)) }
    )) {
      document(root, isRoot: true, isTop: store.documents.isEmpty)
        .navigationDestination(for: Int.self) { index in
          if let page = store.state.filePage(at: index + 1) {
            document(page, isRoot: false, isTop: index + 1 == store.documents.count)
          }
        }
    }
    .accessibilityIdentifier("agent-file-viewer")
  }

  /// Media opened from a document pages and plays as it does in the dark
  /// room, under the bar that leads back.
  private func document(_ page: Page, isRoot: Bool, isTop: Bool) -> some View {
    let isMedia = page.kind.isMedia
    let background: Color = isMedia ? .black : ThemePalette.canvas
    return Group {
      if isMedia, isTop {
        pager(tracksFlight: false)
          .overlay {
            if controlsVisible { controls(page, isInRoom: false).transition(.opacity) }
          }
          .animation(Motion.swap.animation(controlsVisible ? .enter : .exit, reduceMotion: reduceMotion), value: controlsVisible)
      } else if page.isUnavailable {
        MediaAttachmentUnavailableView(name: page.name)
      } else if let file = page.file, let server = store.preview.server {
        FileContent(
          file: file, server: server, phase: page.phase, showsSource: page.showsSource, wrapsLines: store.wrapsLines,
          playback: player.observer,
          retry: { store.send(.loadFile(confirmed: false)) }, confirm: { store.send(.loadFile(confirmed: true)) },
          open: { store.send(.openFile($0)) }, onStreamFailed: { store.send(.streamFailed(page.id, $0)) }
        )
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(background)
    .containerBackground(background, for: .navigation)
    .transformEnvironment(\.colorScheme) { if isMedia { $0 = .dark } }
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) { title(page) }
      if isRoot {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { store.send(.closeTapped) }.accessibilityIdentifier("agent-file-done")
        }
      }
      ToolbarItemGroup(placement: .primaryAction) { actions(page) }
    }
    .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar)
  }
}

// MARK: - A page

/// One page of the viewer, drawn from the store by itself: the pager keeps
/// only three.
private struct MediaViewerPage: View {
  let id: String
  let store: StoreOf<FullscreenViewerFeature>
  let viewer: MediaViewerState
  let playback: MediaPlaybackObserver
  let pictureInPicture: VideoPiPCoordinator?
  let tracksFlight: Bool
  let onVideoReady: (Bool) -> Void
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

  private typealias Page = TranscriptImagePreview.Page

  private var isSelected: Bool { store.selectedID == id }
  private var isHidden: Bool { isSelected && tracksFlight && viewer.mediaHidden }
  private var showsControls: Bool {
    FullscreenViewer.controlsAreVisible(isShowingControls: store.isShowingControls, voiceOver: voiceOver, chromeHidden: viewer.chromeHidden)
  }

  var body: some View {
    ZStack {
      if let page = store.preview.page(id) { content(page) }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  @ViewBuilder private func content(_ page: Page) -> some View {
    if page.isUnavailable || page.loadFailed || page.file == nil && page.phase == .failed(.unreadable) {
      MediaAttachmentUnavailableView(name: page.name ?? page.displayTitle,
        onRetry: page.loadFailed ? { store.send(.retryPageTapped(page.id)) } : nil, isTransientFailure: page.loadFailed)
        .frame(width: 240, height: 160)
        .clipShape(.rect(cornerRadius: MediaFrame.cornerRadius, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture { store.send(.imageTapped) }
    } else if let image = picture(page) {
      ZoomableImagePage(
        image: image, label: page.label, isSelected: isSelected, isHidden: isHidden,
        onSingleTap: { store.send(.imageTapped) }, onZoomChange: zoomChanged, onFrame: frameChanged
      )
    } else if let file = page.file, let server = store.preview.server {
      FileContent(
        file: file, server: server, phase: page.phase, showsSource: page.showsSource, wrapsLines: store.wrapsLines,
        playback: playback, poster: page.isVideo ? MediaPageThumbnail.poster(for: page, server: server) : nil,
        isSelected: isSelected, showsControls: showsControls, isHidden: isHidden,
        pipController: isSelected ? pictureInPicture : nil,
        retry: { store.send(.loadFile(confirmed: false)) }, confirm: { store.send(.loadFile(confirmed: true)) },
        open: { store.send(.openFile($0)) }, onStreamFailed: { store.send(.streamFailed(page.id, $0)) },
        onSingleTap: { store.send(.imageTapped) }, onZoomChange: zoomChanged, onFrame: frameChanged,
        onReadyForDisplay: onVideoReady
      )
    } else if let player = page.playback {
      VideoPage(
        player: player.player, playback: playback, poster: page.image, label: page.label,
        isSelected: isSelected, showsControls: showsControls, isHidden: isHidden,
        pipController: isSelected ? pictureInPicture : nil,
        onSingleTap: { store.send(.imageTapped) }, onZoomChange: zoomChanged, onFrame: frameChanged,
        onReadyForDisplay: onVideoReady
      )
    } else {
      MediaWaitingSpinner()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture { store.send(.imageTapped) }
    }
  }

  /// A photo, or what's at hand until it's read: its thumbnail, whose place
  /// the original takes without moving. A video from Photos shows its poster
  /// the same way until its player is ready.
  private func picture(_ page: Page) -> UIImage? {
    if page.isVideo { return page.file == nil && page.playback == nil ? page.image : nil }
    guard page.kind == .image else { return nil }
    if let image = page.image { return image }
    switch page.phase {
    case .opening, .resolved, .downloading: return MediaPageThumbnail.cached(for: page, server: store.preview.server)
    default: return nil
    }
  }

  private func zoomChanged(_ isZoomed: Bool) {
    guard isSelected else { return }
    viewer.isZoomed = isZoomed
    if isZoomed, let page = store.preview.page(id), MediaReferenceResolver.showsCopy(page, server: store.preview.server) {
      store.send(.zoomed(pageID: id))
    }
  }

  private func frameChanged(_ frame: CGRect) {
    if tracksFlight { viewer.mediaFrames[id] = frame }
  }
}

// MARK: - The menu

/// What the capsule has no room for. `choose` answers a change of setting;
/// the reducer answers a copy.
private struct MediaMoreMenu: View {
  let page: TranscriptImagePreview.Page
  let playback: MediaPlaybackObserver?
  let canFloat: Bool
  let choose: (@escaping () -> Void) -> Void
  let float: () -> Void
  let copyImage: () -> Void
  let copyPath: () -> Void

  var body: some View {
    if let playback {
      Picker(selection: Binding(get: { playback.playbackRate }, set: { rate in choose { playback.setRate(rate) } })) {
        ForEach(MediaPlaybackSpeed.allCases) { Text($0.title).tag($0) }
      } label: {
        Label("Playback Speed", systemImage: "gauge.with.dots.needle.67percent")
      }
      .pickerStyle(.menu)
      Toggle("Loop", systemImage: "repeat", isOn: Binding(
        get: { playback.isLooping }, set: { _ in choose { playback.toggleLoop() } }
      ))
      if canFloat {
        Button("Picture in Picture", systemImage: "pip.enter", action: float)
      }
      if !playback.subtitleOptions.isEmpty {
        Picker(selection: Binding(
          get: { playback.selectedSubtitleID }, set: { id in choose { playback.selectSubtitle(id) } }
        )) {
          Text("Off").tag(String?.none)
          ForEach(playback.subtitleOptions) { Text($0.title).tag(Optional($0.id)) }
        } label: {
          Label("Subtitles", systemImage: "captions.bubble")
        }
        .pickerStyle(.menu)
      }
    }
    Section {
      if page.kind == .image, page.image != nil {
        Button("Copy Image", systemImage: "doc.on.doc", action: copyImage)
      }
      if page.copyablePath != nil {
        Button("Copy Path", systemImage: "link", action: copyPath)
      }
    }
  }
}

// MARK: - Alerts

private struct MediaViewerAlerts: ViewModifier {
  let store: StoreOf<FullscreenViewerFeature>

  func body(content: Content) -> some View {
    content
      .alert("Couldn’t share file", isPresented: Binding(
        get: { store.shareError != nil }, set: { if !$0 { store.send(.shareDismissed) } }
      )) { Button("OK", role: .cancel) {} } message: { Text(store.shareError?.detail ?? "") }
      .alert("Couldn’t capture frame", isPresented: Binding(
        get: { store.frameCaptureFailed }, set: { if !$0 { store.send(.frameCaptureErrorDismissed) } }
      )) { Button("OK", role: .cancel) {} }
      .alert(store.saveFailure?.title ?? "", isPresented: Binding(
        get: { store.saveFailure != nil }, set: { if !$0 { store.send(.saveFailureDismissed) } }
      ), presenting: store.saveFailure) { failure in
        if failure.error == .permissionDenied {
          Button("Open Settings") { store.send(.openSettingsTapped) }
          Button("Cancel", role: .cancel) {}
        } else {
          Button("OK", role: .cancel) {}
        }
      } message: { failure in
        if failure.error == .permissionDenied { Text("Allow OpenCode to add photos in Settings.") }
      }
      .onChange(of: store.savePhase) { _, phase in
        if phase == .saved { AccessibilityNotification.Announcement("Saved to Photos").post() }
      }
  }
}

// MARK: - Playback

/// Attaches the one set of controls to whichever page is playing, and tells
/// the reducer when they were last used.
private struct MediaPlaybackSync: ViewModifier {
  let store: StoreOf<FullscreenViewerFeature>
  let player: MediaViewerPlayer
  let airPlay: AirPlayRouteMonitor
  let showsTime: Bool
  let looksForRoutes: Bool
  let holdsControls: Bool

  func body(content: Content) -> some View {
    content
      .onChange(of: holdsControls, initial: true) { _, holds in player.holdsControls = holds }
      .onChange(of: store.selectedPage?.playback.map(ObjectIdentifier.init), initial: true) { _, _ in
        player.onActivity = { [store] in store.send(.playbackActivity(allowsAutoHide: $0)) }
        player.attach(store.selectedPage?.playback)
      }
      .onChange(of: player.observer.isScrubbing) { _, _ in player.report() }
      .onChange(of: showsTime, initial: true) { _, shows in player.observer.isObservingTime = shows }
      .onChange(of: looksForRoutes, initial: true) { _, looks in
        if looks { airPlay.start() } else { airPlay.stop() }
      }
  }
}

/// The viewer's controls and the audio session, joined to one page's player
/// at a time. The page owns the player; this only borrows it.
@MainActor
final class MediaViewerPlayer {
  let observer = MediaPlaybackObserver()
  /// A control was used or playback changed, and whether the controls may
  /// leave by themselves now.
  var onActivity: ((_ allowsAutoHide: Bool) -> Void)?
  /// VoiceOver or Switch Control is finding its way around them.
  var holdsControls = false { didSet { if holdsControls != oldValue { report() } } }
  /// The menu hangs off a control: it would go with it.
  var isMenuOpen = false { didSet { if isMenuOpen != oldValue { report() } } }

  private weak var playback: FilePlayback?
  private var inheritedSuperseded: (@MainActor () -> Void)?
  private var wasMuted = false
  private var lastReport = false
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init() {
    observer.onPlaybackActivity = { [weak self] in self?.activity() }
  }

  #if DEBUG
  /// `-lab-pin-media-controls`: UI tests reach a control without racing the
  /// timer that hides it.
  private static let pinsControls = ProcessInfo.processInfo.arguments.contains("-lab-pin-media-controls")
  #else
  private static let pinsControls = false
  #endif

  private var allowsAutoHide: Bool {
    observer.isPlaying && !observer.isScrubbing && !holdsControls && !isMenuOpen && !Self.pinsControls
  }

  /// Muted, or a recording with no sound, it leaves the person's music alone.
  private var isHeard: Bool { !observer.isMuted && (observer.hasAudioTrack || !observer.isItemReady) }

  func attach(_ next: FilePlayback?) {
    guard next !== playback || next == nil else { return }
    observer.detach()
    playback?.onSuperseded = inheritedSuperseded
    playback = next
    guard let next else {
      inheritedSuperseded = nil
      return report()
    }
    wasMuted = next.player.isMuted
    inheritedSuperseded = next.onSuperseded
    next.onSuperseded = { [weak self] in self?.observer.pause() }
    observer.startPlayback = { [weak self, weak next] player in
      guard let next, self?.isHeard == true else { return player.play() }
      next.setAudioActive(true) { [weak self] in
        // It may have been paused, or a finger put on the bar, meanwhile.
        guard let observer = self?.observer, observer.wantsPlayback, !observer.isScrubbing else { return }
        player.play()
      }
    }
    observer.onPlayStateChanged = { [weak self, weak next] wants in
      guard let next else { return }
      if !wants { next.setAudioActive(false) } else if self?.isHeard == true { next.setAudioActive(true) }
    }
    observer.attach(to: next.player, loader: next.loader)
  }

  /// Says once that the controls must stay; every use while they may go
  /// starts the wait again.
  func report() {
    let allows = allowsAutoHide
    guard allows || lastReport else { return }
    lastReport = allows
    onActivity?(allows)
  }

  private func activity() {
    if wasMuted != observer.isMuted {
      wasMuted = observer.isMuted
      muteChanged()
    }
    report()
  }

  /// Taking or giving up the audio session can stop the player, which was
  /// never asked to.
  private func muteChanged() {
    guard let playback, observer.wantsPlayback else { return }
    playback.setAudioActive(isHeard) { [weak self, weak playback] in
      guard let self, let playback, self.playback === playback, !observer.isScrubbing, !observer.didReachEnd,
            playback.player.timeControlStatus == .paused else { return }
      observer.play()
    }
  }
}

// MARK: - Presentation

/// Keeps the flight told what's on screen, and closes the viewer.
private struct MediaPresentationSync: ViewModifier {
  let store: StoreOf<FullscreenViewerFeature>
  let viewer: MediaViewerState
  let pictureInPicture: MediaPiPSession
  let liveVideoID: String?
  let showsStatusBar: Bool
  @Binding var isLandingFromPiP: Bool

  /// Everything the flight depends on, as one value to watch.
  nonisolated private struct Shown: Equatable {
    var id: String?
    var image: ObjectIdentifier?
    var isLive: Bool
  }

  private var page: TranscriptImagePreview.Page? { store.documents.first ?? store.selectedPage }

  private var shown: Shown {
    let page = page
    return Shown(
      id: page?.id,
      image: page?.image.map(ObjectIdentifier.init),
      // Floating, the page is a placeholder: its poster flies home instead.
      isLive: store.documents.isEmpty && page?.playback != nil && page?.id == liveVideoID && !pictureInPicture.coordinator.isActive
    )
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: shown) { _, shown in
        let image = page.flatMap { MediaPageThumbnail.flightImage(for: $0, server: store.preview.server) }
        viewer.show(sourceID: shown.id, image: image, isLiveVideo: shown.isLive)
      }
      .onChange(of: showsStatusBar, initial: true) { _, shows in viewer.setStatusBarHidden(!shows) }
      .onChange(of: store.isDismissed) { _, dismissed in
        if dismissed { viewer.dismiss() }
      }
      .onChange(of: store.isDiscarded) { _, discarded in
        if discarded { viewer.discard() }
      }
      .onChange(of: pictureInPicture.coordinator.isActive) { _, isActive in
        if !isActive {
          isLandingFromPiP = false
        } else if pictureInPicture.outlivesViewer, !isLandingFromPiP, UIApplication.shared.applicationState == .active {
          // It floats over the session from here, not over its own page.
          store.send(.closeTapped)
        }
      }
  }
}

/// A video floating in picture in picture after its viewer has closed. The
/// screen that presents viewers keeps one and gives it to each, so the video
/// outlives the viewer it left.
@MainActor
final class MediaPiPSession {
  let coordinator = VideoPiPCoordinator()
  let outlivesViewer: Bool
  /// Presents the viewer again, on the page that was floating. The page still
  /// has its player, and is still marked if that was borrowed.
  var onRestore: ((TranscriptImagePreview) -> Void)?
  /// The floating video was closed. A player borrowed from the transcript
  /// (`Page.isBorrowedPlayback`) goes back to it now.
  var onEnd: ((_ page: TranscriptImagePreview.Page) -> Void)?
  /// Holds the player for as long as it floats.
  private var floating: TranscriptImagePreview?
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init(outlivesViewer: Bool = true) {
    self.outlivesViewer = outlivesViewer
    guard outlivesViewer else { return }
    coordinator.onRestore = { [weak self] in self?.restore() }
    coordinator.onStop = { [weak self] in self?.end() }
  }

  fileprivate func keep(_ preview: TranscriptImagePreview) { floating = preview }

  /// Closes it, for a session left behind.
  func stop() {
    guard floating != nil else { return }
    coordinator.detach()
    end()
  }

  private func end() {
    guard let preview = floating else { return }
    floating = nil
    if let page = preview.page(preview.id) { onEnd?(page) }
  }

  private func restore() {
    guard let preview = floating else { return }
    floating = nil
    onRestore?(preview)
  }
}
