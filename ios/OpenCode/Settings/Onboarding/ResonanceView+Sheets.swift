import SwiftUI
import UIKit

/// The Add Server sheet (`.sheet`): the pairing link, an optional name and
/// Connect, over the scrim. The root shows it while `screen.isManualOpen`.
struct ResonanceManualSheet: View {
  let screen: ResonanceScreen
  let geometry: ResonanceGeometry
  let palette: ResonancePalette
  @Binding var link: String
  @Binding var name: String
  let onCancel: () -> Void
  let onPaste: () -> Void
  let onConnect: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  /// The hint's bold and code runs, scaled with its footnote text style.
  @ScaledMetric(relativeTo: .footnote) private var hintStrongSize: CGFloat = 12.5
  @ScaledMetric(relativeTo: .footnote) private var hintCodeSize: CGFloat = 11.5
  /// The keyboard's last reported frame in screen coordinates, nil when hidden.
  @State private var keyboardFrame: CGRect?
  /// How far the keyboard lifts the sheet, never past `geometry.top`.
  @State private var keyboardRise: CGFloat = 0
  /// Bottom padding under Connect: 44 pt at rest, rising to clear any overlap past `keyboardRise`.
  @State private var connectBottomPadding: CGFloat = 44
  /// Weak reference to the hosting window for screen-to-window keyboard overlap.
  @State private var windowBox = SheetWindowBox()
  /// The grab's drag, following the finger down and springing back.
  @State private var dragOffset: CGFloat = 0

  init(
    screen: ResonanceScreen, geometry: ResonanceGeometry, palette: ResonancePalette,
    link: Binding<String>, name: Binding<String>,
    onCancel: @escaping () -> Void, onPaste: @escaping () -> Void, onConnect: @escaping () -> Void
  ) {
    self.screen = screen
    self.geometry = geometry
    self.palette = palette
    _link = link
    _name = name
    self.onCancel = onCancel
    self.onPaste = onPaste
    self.onConnect = onConnect
  }

  var body: some View {
    ZStack(alignment: .bottom) {
      palette.scrim
        .onTapGesture(perform: onCancel)
      sheet
        .offset(y: dragOffset - keyboardRise)
    }
    .ignoresSafeArea()
    .background {
      SheetWindowProbe { window in
        guard let window else {
          windowBox.window = nil
          windowBox.refresh = {}
          return
        }
        windowBox.refresh = { liftSheet(animated: false) }
        guard windowBox.window !== window else { return }
        windowBox.window = window
        Task { @MainActor in
          windowBox.refresh()
        }
      }
      .frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
      keyboardFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      liftSheet(animated: true)
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
      keyboardFrame = nil
      liftSheet(animated: true)
    }
    .onChange(of: geometry) { _, _ in
      liftSheet(animated: false)
    }
    .onChange(of: dynamicTypeSize) { _, _ in
      liftSheet(animated: false)
    }
  }

  /// Under accessibility text sizes the nav stacks and the sheet opens under
  /// the mark's band instead of lifting toward `geometry.top`.
  private var isAccessibilitySize: Bool { dynamicTypeSize.isAccessibilitySize }

  /// The sheet's top edge in the design (clamped to `geometry.top`), or under
  /// the mark's band at accessibility text sizes.
  nonisolated static func sheetTop(for geometry: ResonanceGeometry, isAccessibilitySize: Bool) -> CGFloat {
    isAccessibilitySize
      ? geometry.top + ResonanceGeometry.accessibleBand
      : max(geometry.top, geometry.bottomAnchored(372))
  }

  /// How much of `windowFrame` a docked keyboard covers, all in screen points.
  /// Floating or undocked keyboards (not resting on `screenMaxY`) yield 0.
  nonisolated static func dockedKeyboardOverlap(
    keyboardFrame: CGRect?,
    windowFrame: CGRect,
    screenMaxY: CGFloat
  ) -> CGFloat {
    guard let end = keyboardFrame, !end.isNull, end.width > 0, end.height > 0,
          end.maxY >= screenMaxY - 1 else { return 0 }
    let overlap = end.intersection(windowFrame)
    return overlap.isNull ? 0 : overlap.height
  }

  /// Computes the sheet lift and Connect's bottom padding for a docked keyboard overlap.
  nonisolated static func keyboardLayout(
    overlap: CGFloat,
    sheetTop: CGFloat,
    geometryTop: CGFloat,
    isAccessibilitySize: Bool
  ) -> (rise: CGFloat, connectBottomPadding: CGFloat) {
    let rise = isAccessibilitySize ? 0 : min(overlap, max(0, sheetTop - geometryTop))
    let bottomPadding: CGFloat = isAccessibilitySize
      ? (overlap > 0 ? overlap + 12 : 44)
      : (overlap > rise ? max(44, (overlap - rise) + 12) : 44)
    return (rise, bottomPadding)
  }

  private var sheetTop: CGFloat {
    Self.sheetTop(for: geometry, isAccessibilitySize: isAccessibilitySize)
  }

  /// Rises by the docked keyboard's overlap so the fields and Connect stay above
  /// it, stopping at `geometry.top` and padding Connect for any remaining overlap.
  private func liftSheet(animated: Bool) {
    let overlap: CGFloat = if let window = windowBox.window {
      Self.dockedKeyboardOverlap(
        keyboardFrame: keyboardFrame,
        windowFrame: window.convert(window.bounds, to: window.screen.coordinateSpace),
        screenMaxY: window.screen.coordinateSpace.bounds.maxY
      )
    } else {
      0
    }
    let layout = Self.keyboardLayout(
      overlap: overlap,
      sheetTop: sheetTop,
      geometryTop: geometry.top,
      isAccessibilitySize: isAccessibilitySize
    )
    guard layout.rise != keyboardRise || layout.connectBottomPadding != connectBottomPadding else { return }
    if animated {
      withAnimation(Motion.keyboard.animation(reduceMotion: reduceMotion)) {
        keyboardRise = layout.rise
        connectBottomPadding = layout.connectBottomPadding
      }
    } else {
      keyboardRise = layout.rise
      connectBottomPadding = layout.connectBottomPadding
    }
  }

  private var sheet: some View {
    VStack(spacing: 0) {
      grabAndNav
      ScrollView {
        VStack(spacing: 0) {
          head("Pairing link")
            .padding(.top, 8)
          linkRow
            .padding(.top, 8)
          hint
            .padding(.top, 9)
          head("Server name (optional)")
            .padding(.top, 24)
          nameRow
            .padding(.top, 8)
        }
        .padding(.bottom, 12)
      }
      .scrollBounceBehavior(.basedOnSize)
      .scrollDismissesKeyboard(.interactively)
      ResonancePrimaryButton("Connect", palette: palette, isEnabled: screen.isConnectEnabled, action: onConnect)
        .padding(.horizontal, 4)
        .padding(.top, 12)
        .padding(.bottom, connectBottomPadding)
    }
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, alignment: .top)
    .frame(height: max(0, geometry.size.height - sheetTop))
    .background { sheetFill }
    .overlay(alignment: .top) { sheetHairline }
    .hidesFromScreenshots()
  }

  private var sheetFill: some View {
    UnevenRoundedRectangle(topLeadingRadius: 38, topTrailingRadius: 38)
      .fill(palette.sheet)
      .shadow(
        color: .black.opacity(colorScheme == .dark ? 0.38 : 0.09),
        radius: colorScheme == .dark ? 30 : 16,
        x: 0,
        y: colorScheme == .dark ? -24 : -12
      )
  }

  /// The design's `inset 0 .5px 0 var(--hair)`.
  private var sheetHairline: some View {
    UnevenRoundedRectangle(topLeadingRadius: 38, topTrailingRadius: 38)
      .inset(by: 0.25)
      .stroke(palette.hair, lineWidth: 0.5)
      .mask(alignment: .top) {
        Rectangle().frame(height: 1)
      }
      .allowsHitTesting(false)
  }

  private var grabAndNav: some View {
    VStack(spacing: 0) {
      RoundedRectangle(cornerRadius: 3)
        .fill(palette.fg3.opacity(0.7))
        .frame(width: 36, height: 5)
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
      nav
        .padding(.top, 2)
    }
    .contentShape(Rectangle())
    .gesture(sheetDrag)
  }

  @ViewBuilder private var nav: some View {
    if isAccessibilitySize {
      VStack(alignment: .leading, spacing: 4) {
        cancelButton
        Text("Add Server")
          .resonanceText(.navTitle)
          .foregroundStyle(palette.fg)
          .accessibilityAddTraits(.isHeader)
      }
      .padding(.horizontal, 4)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    } else {
      fixedNav
    }
  }

  private var cancelButton: some View {
    Button(action: onCancel) {
      Text("Cancel")
        .resonanceText(.sheetButton)
        .foregroundStyle(palette.fg)
        .openCodeTapTarget()
    }
    .openCodePressStyle()
  }

  private var fixedNav: some View {
    ZStack {
      Text("Add Server")
        .resonanceText(.navTitle)
        .foregroundStyle(palette.fg)
      HStack(spacing: 0) {
        cancelButton
        Spacer(minLength: 0)
      }
    }
    .padding(.horizontal, 4)
    .frame(height: 52)
  }

  /// A group head: its text sits in the screen's 22 pt line box.
  private func head(_ title: String) -> some View {
    Text(title)
      .resonanceText(.groupHead)
      .foregroundStyle(palette.fg3)
      .padding(.leading, 16)
      .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
  }

  private var linkRow: some View {
    HStack(spacing: 8) {
      TextField(
        "Pairing link", text: $link,
        prompt: Text("https://…/auth/connect/…").foregroundStyle(palette.fg3)
      )
      .resonanceText(.fieldMono)
      .foregroundStyle(palette.fg)
      .keyboardType(.URL)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .submitLabel(.go)
      .onSubmit { onConnect() }
      .accessibilityLabel("Pairing link")
      .frame(minHeight: 40)
      pasteButton
    }
    .padding(.leading, 14)
    .padding(.trailing, 8)
    .frame(minHeight: 48)
    .background(palette.group, in: RoundedRectangle(cornerRadius: 14))
  }

  private var pasteButton: some View {
    Button(action: onPaste) {
      Text(screen.linkPasted ? "Pasted" : "Paste")
        .resonanceText(.pasteButton)
        .foregroundStyle(palette.fg)
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .background(palette.track, in: Capsule())
        .openCodeTapTarget()
    }
    .openCodePressStyle()
  }

  private var hint: some View {
    Group {
      if let problem = screen.manualProblem {
        Text(problem)
          .foregroundStyle(palette.problem)
      } else {
        Text(hintCopy)
          .foregroundStyle(palette.fg3)
      }
    }
    .resonanceText(.groupHint)
    .padding(.horizontal, 14)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var hintCopy: AttributedString {
    var text = AttributedString("Copy from ")
    var settings = AttributedString("Settings → Pairing")
    settings.font = .system(size: hintStrongSize, weight: .medium)
    settings.foregroundColor = palette.fg2
    text.append(settings)
    text.append(AttributedString(" on Desktop, or run "))
    var command = AttributedString("opencode pair --remote")
    command.font = .system(size: hintCodeSize, design: .monospaced)
    command.foregroundColor = palette.fg2
    text.append(command)
    text.append(AttributedString("."))
    return text
  }

  private var nameRow: some View {
    TextField(
      "Server name", text: $name,
      prompt: Text(screen.namePrompt).foregroundStyle(palette.fg3)
    )
    .resonanceText(.field)
    .foregroundStyle(palette.fg)
    .textInputAutocapitalization(.words)
    .submitLabel(.go)
    .onSubmit { onConnect() }
    .accessibilityLabel("Server name")
    .frame(minHeight: 40)
    .padding(.leading, 14)
    .padding(.trailing, 8)
    .frame(minHeight: 48)
    .background(palette.group, in: RoundedRectangle(cornerRadius: 14))
  }

  private var sheetDrag: some Gesture {
    DragGesture(minimumDistance: 1)
      .onChanged { value in
        dragOffset = max(0, value.translation.height)
      }
      .onEnded { value in
        if value.translation.height > 80 {
          dragOffset = 0
          onCancel()
        } else {
          withAnimation(ResonanceTunables.sheet.animation(reduceMotion: reduceMotion)) {
            dragOffset = 0
          }
        }
      }
  }
}

private final class SheetWindowBox {
  weak var window: UIWindow?
  var refresh: () -> Void = {}
  nonisolated deinit {}
}

/// Captures the enclosing `UIWindow` so docked keyboard overlap is computed in
/// the window's screen coordinate space (handling Stage Manager and floating keyboards).
private struct SheetWindowProbe: UIViewRepresentable {
  let onWindow: (UIWindow?) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.isUserInteractionEnabled = false
    view.isHidden = true
    view.onWindow = onWindow
    return view
  }

  func updateUIView(_ uiView: ProbeView, context: Context) {
    uiView.onWindow = onWindow
    onWindow(uiView.window)
  }

  final class ProbeView: UIView {
    var onWindow: ((UIWindow?) -> Void)?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      onWindow?(window)
    }
  }
}

/// A pairing link that arrived on its own (`.alert`): Pair or Cancel over the
/// scrim. A tap outside doesn't dismiss it.
struct ResonanceDeepLinkAlert: View {
  let deepLink: ResonanceScreen.DeepLink
  let geometry: ResonanceGeometry
  let palette: ResonancePalette
  let onCancel: () -> Void
  let onPair: () -> Void

  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  init(
    deepLink: ResonanceScreen.DeepLink, geometry: ResonanceGeometry, palette: ResonancePalette,
    onCancel: @escaping () -> Void, onPair: @escaping () -> Void
  ) {
    self.deepLink = deepLink
    self.geometry = geometry
    self.palette = palette
    self.onCancel = onCancel
    self.onPair = onPair
  }

  var body: some View {
    ZStack(alignment: .top) {
      palette.scrim
      card
        .padding(.horizontal, 45)
        .padding(.top, geometry.bottomAnchored(340) - geometry.dy / 2)
    }
    .ignoresSafeArea()
  }

  private var card: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(deepLink.title)
        .resonanceText(.alertTitle)
        .foregroundStyle(palette.fg)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, 8)
      Text(deepLink.message)
        .resonanceText(.alertBody)
        .foregroundStyle(palette.fg2)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .padding(.top, 5)
      HStack(spacing: 8) {
        alertButton(
          "Cancel", style: .alertButton, fill: palette.track, ink: palette.fg, action: onCancel
        )
        alertButton(
          "Pair", style: .alertPrimary, fill: palette.ctaBackground, ink: palette.ctaForeground, action: onPair
        )
      }
      .padding(.top, 20)
    }
    .padding(EdgeInsets(top: 22, leading: 16, bottom: 16, trailing: 16))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      if reduceTransparency {
        RoundedRectangle(cornerRadius: 30).fill(palette.sheet)
      }
    }
    .glassEffect(reduceTransparency ? .identity : .regular, in: RoundedRectangle(cornerRadius: 30))
    .shadow(color: .black.opacity(0.35), radius: 35, x: 0, y: 30)
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(.isModal)
  }

  private func alertButton(
    _ title: String, style: ResonanceTextStyle, fill: Color, ink: Color, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .resonanceText(style)
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .background(fill, in: Capsule())
    }
    .openCodePressStyle()
  }
}
