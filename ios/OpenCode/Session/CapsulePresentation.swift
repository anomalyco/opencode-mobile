import ComposableArchitecture
import SwiftUI

/// The capsules above the composer that open into a panel, in the pill row's order.
enum CapsuleID: String {
  case backgroundWork = "background-work"
  case goal
  case sideQuestions = "side-questions"
}

/// How much the capsules say. They always share one line, so when it's too
/// short for all their words the longest go first.
enum CapsuleFit {
  /// “1 subagent · 2 shells”, “Goal”, “btw”.
  case full
  /// Background work is “3 background”.
  case short
  /// Background work is its glyph and count, and the goal its glyph alone.
  case shortest
}

/// A capsule's place in the pill row, and how much it says there.
private struct CapsulePlace {
  let bounds: Anchor<CGRect>
  let fit: CapsuleFit
}

/// The capsules' places in the pill row, so each panel can grow out of its own.
private struct CapsulePlacesKey: PreferenceKey {
  static let defaultValue: [CapsuleID: CapsulePlace] = [:]
  static func reduce(value: inout [CapsuleID: CapsulePlace], nextValue: () -> [CapsuleID: CapsulePlace]) {
    value.merge(nextValue()) { first, _ in first }
  }
}

extension EnvironmentValues {
  /// An open panel covers the composer pills beside and above the capsules.
  @Entry fileprivate var capsulePanelCoversPills = false
}

/// A composer pill an open panel grows over: it steps aside rather than
/// show through the panel's glass.
private struct CoveredByCapsulePanel: ViewModifier {
  @Environment(\.capsulePanelCoversPills) private var covered

  func body(content: Content) -> some View {
    content
      .opacity(covered ? 0 : 1)
      .allowsHitTesting(!covered)
      .accessibilityHidden(covered)
  }
}

extension View {
  /// Marks the place in the pill row where the layer draws a capsule.
  fileprivate func capsulePlace(_ id: CapsuleID, fit: CapsuleFit) -> some View {
    anchorPreference(key: CapsulePlacesKey.self, value: .bounds) { [id: CapsulePlace(bounds: $0, fit: fit)] }
  }

  func coveredByCapsulePanel() -> some View {
    modifier(CoveredByCapsulePanel())
  }

  /// The capsules above the composer and the panels they open into, one at a time.
  /// `isCovered`: a panel grown out of the composer (the model list, the
  /// level picker) stands over the capsules' place, so they hide like the pills.
  /// `transcript`: a vertical drag on a capsule scrolls it.
  /// `onToggle`: before a capsule toggles its panel (the composer gives up focus).
  func capsuleLayer(
    store: StoreOf<SessionFeature>, open: Binding<CapsuleID?>, isCovered: Bool,
    transcript: SessionScrollEdgeBridge, opening: SessionOpening? = nil, onToggle: @escaping () -> Void
  ) -> some View {
    modifier(CapsuleLayer(store: store, open: open, isCovered: isCovered, transcript: transcript, opening: opening, onToggle: onToggle))
  }
}

/// The capsules' places in the pill row, on one line.
/// The capsules themselves, their glass, taps and accessibility, are drawn by
/// `capsuleLayer` above, in the glass containers they morph into their panels in.
struct CapsuleSpaces: View {
  let store: StoreOf<SessionFeature>
  let fit: CapsuleFit

  var body: some View {
    HStack(spacing: 8) {
      if store.hasBackgroundWork {
        BackgroundWorkCapsuleSpace(
          agents: store.activeSubagents.count, shells: store.backgroundShells.count, scripts: store.backgroundScripts.count,
          fit: fit
        )
        .capsulePlace(.backgroundWork, fit: fit)
        .transition(.identity)
      }
      if store.goal != nil {
        GoalCapsuleSpace(isShort: fit == .shortest)
          .capsulePlace(.goal, fit: fit)
          .transition(.identity)
      }
      if !store.sideQuestions.isEmpty {
        SideQuestionCapsuleSpace()
          .capsulePlace(.sideQuestions, fit: fit)
          .transition(.identity)
      }
    }
  }
}

private struct CapsuleLayer: ViewModifier {
  let store: StoreOf<SessionFeature>
  @Binding var open: CapsuleID?
  let isCovered: Bool
  let transcript: SessionScrollEdgeBridge
  let opening: SessionOpening?
  let onToggle: () -> Void
  /// The capsule whose glass is its panel's: `open`, on the morph's animation.
  @State private var raised: CapsuleID?

  init(
    store: StoreOf<SessionFeature>, open: Binding<CapsuleID?>, isCovered: Bool,
    transcript: SessionScrollEdgeBridge, opening: SessionOpening? = nil, onToggle: @escaping () -> Void
  ) {
    self.store = store
    _open = open
    self.isCovered = isCovered
    self.transcript = transcript
    self.opening = opening
    self.onToggle = onToggle
    BackgroundWorkTunables.register()
  }

  func body(content: Content) -> some View {
    content
      .environment(\.capsulePanelCoversPills, raised != nil)
      .overlayPreferenceValue(CapsulePlacesKey.self) { places in
        GeometryReader { proxy in
          let context = CapsuleContext(
            frames: places.mapValues { proxy[$0.bounds] }, fit: places.values.first?.fit ?? .full,
            size: proxy.size, safeTop: proxy.safeAreaInsets.top,
            origin: proxy.frame(in: .global).origin, open: $open, raised: $raised,
            isCovered: isCovered, opening: opening, transcript: transcript, onToggle: onToggle
          )
          // Keep `hiddenWhileOpening` off this always-mounted full-screen
          // ZStack: on iOS 27 its wrapper leaves the header's hosted
          // Open sessions button reporting unhittable to accessibility even
          // when `opening` is nil. The scrim and each mounted capsule hide
          // themselves instead.
          ZStack(alignment: .topLeading) {
            CapsuleScrim(isRaised: raised != nil, isOpen: open != nil, opening: opening) { open = nil }
            BackgroundWorkCapsule(store: store, context: context)
            GoalCapsule(store: store, context: context)
            SideQuestionCapsule(store: store, context: context)
          }
          .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
      }
  }
}

/// The dim behind a raised capsule panel. Reads `opening?.arriving` in its own
/// body so the layer stays still, and stays hidden from accessibility.
private struct CapsuleScrim: View {
  let isRaised: Bool
  let isOpen: Bool
  let opening: SessionOpening?
  let dismiss: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let isHidden = opening?.arriving != nil
    Color.black.opacity(colorScheme == .dark ? 0.32 : 0.1)
      .opacity(isRaised && !isHidden ? 1 : 0)
      .animation(Motion.dim.animation(isRaised ? .enter : .exit, reduceMotion: reducedMotion), value: isRaised)
      .ignoresSafeArea()
      .contentShape(.rect)
      .onTapGesture(perform: dismiss)
      .allowsHitTesting(isRaised && isOpen && !isHidden)
      .accessibilityHidden(true)
  }
}

/// What the layer hands each capsule.
struct CapsuleContext {
  /// The capsules' places in the pill row, in the layer.
  let frames: [CapsuleID: CGRect]
  let fit: CapsuleFit
  let size: CGSize
  let safeTop: CGFloat
  /// The layer's origin in the window.
  let origin: CGPoint
  let open: Binding<CapsuleID?>
  let raised: Binding<CapsuleID?>
  let isCovered: Bool
  let opening: SessionOpening?
  let transcript: SessionScrollEdgeBridge
  let onToggle: () -> Void
}

/// What a presentation hands its panel's content.
struct CapsulePanelContext {
  /// The tallest the panel may stand.
  let maxHeight: CGFloat
  /// Its glyphs and clocks run. The hidden copy measured while the capsule
  /// shows holds still.
  let isLive: Bool
  let isScrollable: Bool
  let onScrollOffset: (CGFloat) -> Void
  let onContentHeight: (CGFloat) -> Void
  /// Runs a control's action, unless the finger is dragging the panel.
  let act: (() -> Void) -> Void
  let dismiss: () -> Void
}

/// A capsule's glyph and words, laid out like a composer pill's.
struct CapsuleLabel<Glyph: View, Words: View>: View {
  let glyphWidth: CGFloat
  /// No words: the glyph in the middle of a tap target's width.
  var isGlyphOnly = false
  @ViewBuilder let glyph: Glyph
  @ViewBuilder let words: Words

  var body: some View {
    let glyphMargin = (44 - glyphWidth) / 2
    HStack(spacing: 0) {
      glyph
        .font(.subheadline)
        .frame(width: glyphWidth)
        .accessibilityHidden(true)
      words
        .offset(y: BackgroundWorkTunables.countNudge.value)
        .padding(.leading, ComposerTunables.pillGlyphGap.value)
        .opens(!isGlyphOnly)
    }
    // The glyph's ink as far from the glass's leading edge as from its top
    // and bottom, concentric with the capsule's end (OC-477).
    .padding(.leading, isGlyphOnly ? glyphMargin : BackgroundWorkTunables.glyphLeading.value)
    .padding(.trailing, isGlyphOnly ? glyphMargin : ComposerTunables.pillTrailing.value)
    .frame(minHeight: 34)
  }
}

/// A capsule above the composer and the panel it opens into: one piece of
/// Liquid Glass that morphs between them.
struct CapsulePresentation<Value, Label: View, Panel: View>: View {
  let id: CapsuleID
  let store: StoreOf<SessionFeature>
  let context: CapsuleContext
  /// What the capsule shows now; nil leaves no capsule, and closes the panel
  /// over what it last showed. Read live: a motion's completion asks again.
  let value: () -> Value?
  /// The capsule as VoiceOver reads it; a change resizes its glass.
  let summary: (Value) -> String
  let hint: String
  let identifier: String
  /// The panel's height before its first measurement.
  let estimatedHeight: (Value) -> CGFloat
  let label: (_ value: Value, _ isPaused: Bool) -> Label
  let panel: (Value, CapsulePanelContext) -> Panel

  init(
    _ id: CapsuleID, store: StoreOf<SessionFeature>, context: CapsuleContext, value: @escaping () -> Value?,
    summary: @escaping (Value) -> String, hint: String, identifier: String, estimatedHeight: @escaping (Value) -> CGFloat,
    @ViewBuilder label: @escaping (_ value: Value, _ isPaused: Bool) -> Label,
    @ViewBuilder panel: @escaping (Value, CapsulePanelContext) -> Panel
  ) {
    self.id = id
    self.store = store
    self.context = context
    self.value = value
    self.summary = summary
    self.hint = hint
    self.identifier = identifier
    self.estimatedHeight = estimatedHeight
    self.label = label
    self.panel = panel
    // A session that opens on running work shows its capsule at once.
    _capsuleShown = State(initialValue: value() != nil)
    _capsuleMounted = State(initialValue: value() != nil)
  }

  @State private var stage = BackgroundWorkStage.closed
  /// Landed open: accessibility meets the panel. (The orbs run throughout.)
  @State private var settled = false
  /// The panel's content height, measured while the capsule shows, so the panel's
  /// glass is laid out at its real height before it morphs.
  @State private var contentHeight: CGFloat?
  @State private var retained = Retained()
  /// The session whose work the glass shows.
  @State private var glassSession: String?
  /// Each open, close, or reset starts a new motion; a superseded one's
  /// completion must not settle or close the glass mid-flight.
  @State private var motion = 0
  @State private var dragController = BackgroundWorkDragController()
  @GestureState private var isGestureActive = false
  @State private var scrollOffset: CGFloat = 0
  /// The capsule's glass is up: it follows the work on an animation, so it
  /// materializes and dematerializes inside the container.
  @State private var capsuleShown = false
  /// The container and the capsule's last frame and rows stay until its
  /// glass has finished leaving.
  @State private var capsuleMounted = false
  /// UIKit draws the session: false under a pushed subagent or web page,
  /// behind Catch Up's card or under Settings, so the glyphs and the shell
  /// probe stop there.
  @State private var isDrawn = true
  @Namespace private var glassNamespace
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// What the glass last showed. When that ends, the capsule and its rows
  /// leave the session at once; the panel closes over what it had.
  final class Retained {
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
    var capsule: CGRect?
    var value: Value?
  }

  private var isCovered: Bool { context.isCovered }
  /// Other capsules share the row, so the panel stands above it. Glass only
  /// morphs between shapes that overlap, so there the panel materializes
  /// instead, growing from its capsule.
  private var isLifted: Bool { context.frames.keys.contains { $0 != id } }
  private var hasValue: Bool { value() != nil }

  private var isPresented: Bool {
    get { context.open.wrappedValue == id }
    nonmutating set {
      if newValue {
        context.open.wrappedValue = id
      } else if isPresented {
        context.open.wrappedValue = nil
      }
    }
  }

  private func setStage(_ stage: BackgroundWorkStage) {
    self.stage = stage
    if stage == .panel {
      context.raised.wrappedValue = id
    } else if context.raised.wrappedValue == id {
      context.raised.wrappedValue = nil
    }
  }

  #if DEBUG
  @State private var trace = GlassMorphTrace()
  @State private var dragTrace = GlassMorphTrace()
  /// `-lab-glass-trace`: each stage the glass passed through, and why it
  /// closed without landing (`fade`, `reset`), for UI tests.
  @State private var stageLog: [String] = []
  @State private var countChanges = 0
  /// Window frames of the capsule's glass and the panel, for the trace.
  @State private var traced = TracedFrames()
  final class TracedFrames {
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
    var pill = CGRect.zero
    var panel = CGRect.zero
    var placed = CGRect.zero
  }
  #endif

  var body: some View {
    let current = value()
    let hasValue = current != nil
    ZStack(alignment: .topLeading) {
      // Keeps the modifiers below (onChange and DEBUG trace probes) mounted
      // while no capsule is shown; an empty Optional drops them in SwiftUI.
      Color.clear
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      surface(value: current)
    }
    .frame(width: context.size.width, height: context.size.height, alignment: .topLeading)
      // An open or closing panel stands over the other capsules.
      .zIndex(stage == .closed ? 0 : 1)
      .onChange(of: isPresented) { _, presented in
        if presented {
          guard stage != .panel else { return }
          #if DEBUG
          trace.begin(
            "open", from: traced.pill, region: traced.pill.union(traced.panel),
            followingGlyphs: true
          )
          #endif
          open()
        } else if stage == .panel {
          #if DEBUG
          let startRect = traced.placed != .zero ? traced.placed : traced.panel
          trace.begin(
            "close", from: startRect, region: traced.pill.union(traced.panel).union(startRect),
            followingGlyphs: true
          )
          #endif
          close()
        }
      }
      #if DEBUG
      .overlay(alignment: .topLeading) {
        if GlassMorphTrace.isEnabled {
          Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("\(id.rawValue)-glass-trace")
            .accessibilityValue([trace.summary, dragTrace.summary].filter { !$0.isEmpty }.joined(separator: "|"))
          Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("\(id.rawValue)-stages")
            .accessibilityValue(stageLog.joined(separator: " "))
        }
      }
      .onChange(of: stage) { _, stage in
        if GlassMorphTrace.isEnabled { stageLog.append(String(describing: stage)) }
      }
      // `-lab-count-trace`: each change of counts with the capsule at rest,
      // as `count-<n>`, follows its glass resizing and how far its words reach.
      .onChange(of: current.map(summary)) { _, _ in
        guard GlassMorphTrace.tracesCounts, stage == .closed, traced.pill != .zero,
              abs(traced.pill.minX - 20) < 2 else { return }
        countChanges += 1
        trace.begin("count-\(countChanges)", from: traced.pill, region: traced.pill, matchingCorner: true, probingInk: true)
      }
      #endif
      .onChange(of: hasValue) { _, hasValue in
        if hasValue {
          // Work returning mid-fade starts a capsule at rest.
          motion += 1
          if !isPresented {
            setStage(.closed)
            dragController.reset()
          }
          capsuleMounted = true
          withAnimation(Motion.microIn.animation(reduceMotion: reducedMotion)) { capsuleShown = true }
        } else if isPresented {
          // The binding's change closes it.
          isPresented = false
        } else if stage != .closed {
          // Mid-close: the glass leaves where it is.
          close()
        } else {
          dismissCapsule()
        }
      }
      // Opening taps, closing is quiet, like the attachment menu.
      .haptic(.tap, trigger: isPresented) { _, open in open }
      .onChange(of: store.session?.id) { _, _ in reset() }
      .onChange(of: store.taskIdentity) { _, _ in reset() }
      // A call takes the composer's place; its transcript covers the pills.
      .onChange(of: store.voice != nil) { _, inCall in
        if inCall { isPresented = false }
      }
      .onChange(of: isCovered) { _, covered in
        if covered {
          dragController.reset()
          if isPresented {
            isPresented = false
          } else if stage != .closed {
            close()
          }
        } else if hasValue {
          capsuleShown = true
        }
      }
      .onChange(of: store.isCovered) { _, covered in
        if covered { settleClosedImmediately() }
      }
      .onChange(of: isDrawn) { _, drawn in
        if !drawn, isPresented || stage != .closed || dragController.drag.isDragging {
          settleClosedImmediately()
        }
      }
      .onDisappear {
        settleClosedImmediately()
      }
      .onChange(of: isGestureActive) { _, active in
        if !active, dragController.drag.isDragging, stage == .panel {
          finishDrag(velocity: 0)
        }
      }
  }

  /// The capsule's frame, or while the panel is up or closing, where it last was.
  private func capsule(_ live: CGRect?) -> CGRect? {
    if let live { retained.capsule = live }
    return live ?? (stage == .closed && !capsuleMounted ? nil : retained.capsule)
  }

  @ViewBuilder
  private func surface(value: Value?) -> some View {
    let live = context.frames[id]
    if let capsule = capsule(live) {
      // Kept while the capsule's glass leaves with the work, so it goes
      // inside the container, never with it.
      GlassEffectContainer {
        ZStack(alignment: .topLeading) {
          if let shown = shown(value) {
            glass(shown, capsule: capsule, isLive: live != nil, hasValue: value != nil)
          }
        }
        .frame(width: context.size.width, height: context.size.height, alignment: .topLeading)
      }
      // Like the pills it grows from, it hides under a panel grown out of
      // the composer, and while a tapped session is arriving.
      .hiddenUnderComposerPanel(isCovered)
      .hiddenWhileOpening(context.opening)
      .background { DrawnProbe { isDrawn = $0 } }
    }
  }

  @ViewBuilder
  private func glass(_ value: Value, capsule: CGRect, isLive: Bool, hasValue: Bool) -> some View {
    let isPanel = stage == .panel
    let pill = capsule.insetBy(dx: 0, dy: BackgroundWorkMotion.capsuleInset)
    // Rooted on the capsule: its bottom edge is the capsule's, and it widens
    // across the composer's column and up. Beside other capsules it stands
    // above their row, so a tap on one switches panels.
    let leading = context.frames.values.map(\.minX).min() ?? pill.minX
    let rowTop = (context.frames.values.map(\.minY).min() ?? capsule.minY) + BackgroundWorkMotion.capsuleInset
    let bottom = isLifted ? rowTop - ComposerTunables.pillGap.value : pill.maxY
    let maxHeight = max(160, bottom - context.safeTop - 72)
    let height = max(pill.height, min(contentHeight ?? estimatedHeight(value), maxHeight))
    let panel = CGRect(
      x: leading, y: bottom - height,
      width: max(pill.width, context.size.width - 2 * leading), height: height
    )
    #if DEBUG
    let origin = context.origin
    let _ = (traced.pill = pill.offsetBy(dx: origin.x, dy: origin.y), traced.panel = panel.offsetBy(dx: origin.x, dy: origin.y))
    #endif
    // The panel's own gate stays mounted: a closing panel's leaving copy
    // can outlive the close (a fling holds off its removal), and with its
    // drag gesture it took every drag over the transcript (p547). Gated
    // here, live, it takes nothing from the moment any close begins.
    ZStack(alignment: .topLeading) {
      if isPanel {
        panelGlass(value, panel: panel, pill: pill, maxHeight: maxHeight)
          .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: isLifted)
          .transition(
            isLifted && !reducedMotion
              ? .scale(
                scale: BackgroundWorkMotion.liftedScale,
                anchor: UnitPoint(x: pill.midX / context.size.width, y: panel.maxY / context.size.height)
              ).combined(with: .opacity)
              : .opacity
          )
      }
    }
    .allowsHitTesting(isPanel && isPresented)
    if !isPanel, capsuleShown {
      capsuleButton(value, capsule: capsule, hasValue: hasValue)
        // It slides over as a capsule ahead of it resizes, joins or leaves.
        .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: capsule.minX - leading)
    }
    if !isPanel, isLive {
      // Measured while the capsule shows, out of sight and touch, so
      // opening lays the panel out at its real height at once.
      panelContent(value, maxHeight: maxHeight, isLive: false, isScrollable: false)
        .frame(width: panel.width)
        .fixedSize(horizontal: false, vertical: true)
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  /// The capsule: its glass shares the panel's identity, so tapping it
  /// morphs this glass into the panel.
  private func capsuleButton(_ value: Value, capsule: CGRect, hasValue: Bool) -> some View {
    let height = max(0, capsule.height - 2 * BackgroundWorkMotion.capsuleInset)
    // Keep the panel's shape type and glass identity, but give interactive
    // glass the actual end-cap radius instead of relying on path clamping.
    let shape = RoundedRectangle(cornerRadius: GlassGeometry.radius(BackgroundWorkMotion.panelRadius, height: height), style: .continuous)
    // From the capsule's leading edge to the trailing one: the glass sizes
    // to its own words inside it, so its width, its words and its glyph
    // change in one transaction rather than waiting on the pill row's.
    let room = max(capsule.width, context.size.width - capsule.minX)
    return Button {
      context.onToggle()
      isPresented.toggle()
    } label: {
      label(value, !isDrawn || isCovered)
      #if DEBUG
      .environment(\.glyphStepTrace, GlassMorphTrace.isEnabled ? "capsule" : nil)
      #endif
      .frame(height: height)
      // A word leaving fades where it stood; never past the glass.
      .clipShape(shape)
      .glassEffect(.regular.interactive(), in: shape)
      .glassEffectID(id, in: glassNamespace)
      // Arriving or leaving with the work, it materializes in place.
      .glassEffectTransition(reducedMotion || !hasValue || isLifted ? .materialize : .matchedGeometry)
      .padding(.vertical, BackgroundWorkMotion.capsuleInset)
      // Touches only: a VoiceOver shape here left the capsule unhittable
      // once a call's captions closed over it.
      .openCodeTapTarget(accessibility: false)
    }
    .buttonStyle(.plain)
    // VoiceOver's frame is the button's whole 44 pt target, not the glass.
    .openCodeAccessibilityTarget()
    .passesDragsToTranscript(context.transcript)
    .accessibilityIdentifier(identifier)
    .accessibilityLabel(summary(value))
    // Open, the panel replaces it, so it only ever reads collapsed.
    .accessibilityValue("Collapsed")
    .accessibilityHint(hint)
    // Its words changing: the glass resizes with them, on one spring that a
    // change arriving mid-flight retargets.
    .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: summary(value))
    .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: context.fit)
    // Glass keeps the transition it was made with, so sharing the row or
    // not makes it anew, inside the place that slides.
    .id(isLifted)
    .frame(width: room, height: capsule.height, alignment: .leading)
    .position(x: capsule.minX + room / 2, y: capsule.midY)
  }

  private func panelGlass(_ value: Value, panel: CGRect, pill: CGRect, maxHeight: CGFloat) -> some View {
    let (placed, scale) = dragController.drag.placed(panel: panel, pill: pill, reduceMotion: reducedMotion)
    let shape = RoundedRectangle(cornerRadius: GlassGeometry.radius(BackgroundWorkMotion.panelRadius, height: placed.height), style: .continuous)
    let isScrollable = (contentHeight ?? 0) > maxHeight + 0.5
    #if DEBUG
    let _ = (traced.placed = placed.offsetBy(dx: context.origin.x, dy: context.origin.y))
    #endif
    let gesture = DragGesture(minimumDistance: 6, coordinateSpace: .global)
      .updating($isGestureActive) { _, active, _ in
        active = true
      }
      .onChanged { value in
        handleDragChanged(value, panel: panel, pill: pill, isScrollable: isScrollable)
      }
      .onEnded { value in
        handleDragEnded(value, panel: panel, pill: pill)
      }
    // The orbs and shell glyphs run from the morph's first frame, both ways:
    // only accessibility waits for the glass to land.
    return panelContent(value, maxHeight: maxHeight, isLive: isDrawn, isScrollable: isScrollable)
      #if DEBUG
      .environment(\.glyphStepTrace, GlassMorphTrace.isEnabled ? "rows" : nil)
      #endif
      .frame(width: panel.width, height: panel.height, alignment: .bottom)
      .scaleEffect(scale, anchor: .topLeading)
      .frame(width: placed.width, height: placed.height, alignment: .topLeading)
      .clipShape(shape)
      .glassEffect(.regular, in: shape)
      .glassEffectID(id, in: glassNamespace)
      // With no capsule left to land in, the panel's glass leaves in place.
      .glassEffectTransition(reducedMotion || !hasValue || isCovered || isLifted ? .materialize : .matchedGeometry)
      .contentShape(shape)
      // High priority when not scrolling so a drag that starts on a row
      // never also opens it; simultaneous when scrollable so a scrolled list
      // scrolls to its top before the panel takes over.
      .highPriorityGesture(gesture, including: isScrollable ? .subviews : .all)
      .simultaneousGesture(gesture, including: isScrollable ? .all : .subviews)
      // Accessibility meets the panel once it has landed: a moving element
      // posts its frames every frame, and that work lands on the main
      // thread mid-morph.
      .accessibilityElement(children: .contain)
      .accessibilityAddTraits(settled ? .isModal : [])
      .accessibilityAction(.escape) { isPresented = false }
      .accessibilityIdentifier(settled ? "\(id.rawValue)-panel" : "")
      .accessibilityHidden(!settled || isCovered)
      .position(x: placed.midX, y: placed.midY)
  }

  private func handleDragChanged(_ value: DragGesture.Value, panel: CGRect, pill: CGRect, isScrollable: Bool) {
    let wasDragging = dragController.drag.isDragging
    dragController.update(
      translation: value.translation.height,
      velocity: value.velocity.height,
      scrollOffset: scrollOffset,
      isScrollable: isScrollable
    )
    #if DEBUG
    if !wasDragging, dragController.drag.isDragging {
      let startRect = traced.placed != .zero ? traced.placed : traced.panel
      dragTrace.begin("drag", from: startRect, region: traced.pill.union(traced.panel).insetBy(dx: -40, dy: -80))
    }
    #endif
  }

  private func handleDragEnded(_ value: DragGesture.Value, panel: CGRect, pill: CGRect) {
    let (placed, _) = dragController.drag.placed(panel: panel, pill: pill, reduceMotion: reducedMotion)
    finishDrag(velocity: value.velocity.height, remainingDistance: max(40, pill.minY - placed.minY))
  }

  private func finishDrag(velocity: CGFloat, remainingDistance: CGFloat? = nil) {
    dragController.end(velocity: velocity) { releaseVelocity in
      let remaining = remainingDistance ?? max(40, (contentHeight ?? 180) - dragController.drag.offset)
      #if DEBUG
      let startRect = traced.placed != .zero ? traced.placed : traced.panel
      trace.begin(
        "close", from: startRect, region: traced.pill.union(traced.panel).union(startRect),
        followingGlyphs: true
      )
      #endif
      close(releaseVelocity: releaseVelocity, remainingDistance: remaining)
      isPresented = false
    }
  }

  private func panelContent(_ value: Value, maxHeight: CGFloat, isLive: Bool, isScrollable: Bool) -> Panel {
    panel(value, CapsulePanelContext(
      maxHeight: maxHeight,
      isLive: isLive,
      isScrollable: isScrollable,
      onScrollOffset: { scrollOffset = $0 },
      onContentHeight: measured,
      act: { action in
        guard !dragController.drag.isDragging else { return }
        action()
      },
      dismiss: { isPresented = false }
    ))
  }

  /// The rows' height. Open, a change (work starting or ending) moves the
  /// panel's top on the glass's spring.
  private func measured(_ height: CGFloat) {
    guard height != contentHeight else { return }
    if stage == .panel {
      withAnimation(Motion.layout.animation(height > (contentHeight ?? 0) ? .enter : .exit, reduceMotion: reducedMotion)) { contentHeight = height }
    } else {
      contentHeight = height
    }
  }

  /// The capsule's glass becomes the panel's: the stage flips inside one
  /// animation and the container morphs the shape. Mid-close, it turns back.
  private func open() {
    glassSession = store.session?.id
    motion += 1
    let current = motion
    settled = false
    scrollOffset = 0
    dragController.reset()
    withAnimation(BackgroundWorkMotion.morph(opening: true, reduceMotion: reducedMotion), completionCriteria: .logicallyComplete) {
      setStage(.panel)
    } completion: {
      guard current == motion, isPresented, stage == .panel else { return }
      settled = true
    }
  }

  /// The drawer swaps sessions in place: nothing of the last session's
  /// glass, mid-morph or measured, carries over to the next.
  private func settleClosedImmediately() {
    let wasClosingUnderPanel = stage != .closed && isCovered
    motion += 1
    dragController.reset()
    scrollOffset = 0
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      isPresented = false
      setStage(.closed)
      settled = false
      capsuleShown = !wasClosingUnderPanel && hasValue
      capsuleMounted = hasValue
    }
  }

  private func reset() {
    #if DEBUG
    if GlassMorphTrace.isEnabled, stage != .closed { stageLog.append("reset") }
    #endif
    contentHeight = nil
    settleClosedImmediately()
    retained = Retained()
    glassSession = nil
  }

  /// What the capsule shows, or once that has ended, what it last showed.
  private func shown(_ value: Value?) -> Value? {
    if let value {
      retained.value = value
      return value
    }
    return stage == .closed && !capsuleMounted ? nil : retained.value
  }

  /// The work ended with the capsule at rest: its glass dematerializes in
  /// the container, which leaves once it has.
  private func dismissCapsule() {
    motion += 1
    let current = motion
    withAnimation(Motion.microOut.animation(reduceMotion: reducedMotion), completionCriteria: .removed) {
      capsuleShown = false
    } completion: {
      guard current == motion, !hasValue else { return }
      capsuleMounted = false
    }
  }

  /// The panel's glass morphs back into the capsule's on the spring it
  /// opened on. Without a capsule to land in, it leaves where it is.
  private func close(releaseVelocity: CGFloat = 0, remainingDistance: CGFloat = 180) {
    guard stage != .closed else { return }
    // Opening a subagent swaps the session before the close begins.
    guard store.session?.id == glassSession else { return reset() }
    dragController.stopReturn()
    settled = false
    motion += 1
    let current = motion
    guard hasValue else {
      #if DEBUG
      if GlassMorphTrace.isEnabled { stageLog.append("fade") }
      #endif
      // The panel's frame and rows are kept (stage `.capsule`) until its
      // glass has left. Logically complete, not removed: the glyphs keep
      // running in the leaving views, which can hold off their removal.
      withAnimation(Motion.microOut.animation(reduceMotion: reducedMotion), completionCriteria: .logicallyComplete) {
        setStage(.capsule)
        capsuleShown = false
      } completion: {
        guard current == motion, !isPresented, stage == .capsule else { return }
        setStage(.closed)
        dragController.reset()
        if !hasValue { capsuleMounted = false }
      }
      return
    }
    #if DEBUG
    LabMarks.mark("background_work_close")
    #endif
    let animation = BackgroundWorkMotion.closeAnimation(
      releaseVelocity: releaseVelocity,
      remainingDistance: remainingDistance,
      reduceMotion: reducedMotion
    )
    withAnimation(animation, completionCriteria: .logicallyComplete) {
      setStage(.capsule)
      if isCovered { capsuleShown = false }
    } completion: {
      guard current == motion, !isPresented, stage == .capsule else { return }
      setStage(.closed)
      dragController.reset()
      if !isCovered, hasValue { capsuleShown = true }
    }
  }
}
