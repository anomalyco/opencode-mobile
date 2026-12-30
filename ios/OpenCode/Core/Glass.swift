import SwiftUI

nonisolated enum GlassGeometry {
  /// Interactive glass's pressed outline does not clamp oversized radii like
  /// a resting RoundedRectangle path does. Pass it a radius that already fits.
  static func radius(_ radius: CGFloat, height: CGFloat) -> CGFloat {
    min(max(0, radius), max(0, height) / 2)
  }
}

/// Transition used by `openCodeGlassTransition(_:)` on iOS 26 and newer.
enum OpenCodeGlassTransition {
  case materialize
  case matchedGeometry
}

/// Edge style used by `openCodeScrollEdgeEffectStyle(_:for:)` on iOS 26 and newer.
enum OpenCodeScrollEdgeStyle {
  case soft
  case hard
}

/// System close button: `Button(role: .close)` on iOS 26 and newer, and a
/// standard `xmark` button labeled "Close" on iOS 18.
struct OpenCodeCloseButton: View {
  let action: () -> Void

  var body: some View {
    if #available(iOS 26, *) {
      Button(role: .close, action: action)
    } else {
      Button("Close", systemImage: "xmark", action: action)
        .labelStyle(.iconOnly)
    }
  }
}

/// Groups nearby Liquid Glass surfaces on iOS 26 and newer; passes content
/// straight through on iOS 18.
struct OpenCodeGlassContainer<Content: View>: View {
  let spacing: CGFloat?
  let content: Content

  init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    if #available(iOS 26, *) {
      GlassEffectContainer(spacing: spacing) {
        content
      }
    } else {
      content
    }
  }
}

private struct OpenCodeMaterialFallback<S: Shape>: ViewModifier {
  let shape: S
  let tint: Color?
  let isEnabled: Bool
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast

  func body(content: Content) -> some View {
    let increased = contrast == .increased
    content
      .background {
        if isEnabled {
          if reduceTransparency {
            shape.fill(Color(.secondarySystemBackground))
          } else {
            shape.fill(.regularMaterial)
          }
          if let tint {
            shape.fill(tint)
          }
        }
      }
      .overlay {
        if isEnabled {
          shape.stroke(
            Color.primary.opacity(increased ? 0.3 : 0.12),
            lineWidth: increased ? 1 : 0.5
          )
          .allowsHitTesting(false)
        }
      }
  }
}

extension View {
  /// Liquid Glass on iOS 26 and newer, optionally tinted or interactive;
  /// a native regular material with a hairline stroke on iOS 18.
  /// Passing `isEnabled: false` renders `.identity` on iOS 26+ (preserving
  /// view identity) and omits the fallback surface on iOS 18.
  @ViewBuilder
  func openCodeGlass<S: Shape>(
    in shape: S,
    interactive: Bool = false,
    tint: Color? = nil,
    isEnabled: Bool = true
  ) -> some View {
    if #available(iOS 26, *) {
      let base = tint.map { Glass.regular.tint($0) } ?? .regular
      let glass: Glass = isEnabled ? (interactive ? base.interactive() : base) : .identity
      glassEffect(glass, in: shape)
    } else {
      modifier(OpenCodeMaterialFallback(shape: shape, tint: tint, isEnabled: isEnabled))
    }
  }

  /// Associates a glass surface with a morph identity on iOS 26 and newer.
  @ViewBuilder
  func openCodeGlassID(_ id: (some Hashable & Sendable)?, in namespace: Namespace.ID) -> some View {
    if #available(iOS 26, *) {
      glassEffectID(id, in: namespace)
    } else {
      self
    }
  }

  /// Unites sibling glass surfaces into one shape on iOS 26 and newer.
  @ViewBuilder
  func openCodeGlassUnion(id: (some Hashable & Sendable)?, namespace: Namespace.ID) -> some View {
    if #available(iOS 26, *) {
      glassEffectUnion(id: id, namespace: namespace)
    } else {
      self
    }
  }

  /// Sets a glass surface's insertion/removal transition on iOS 26 and newer.
  @ViewBuilder
  func openCodeGlassTransition(_ transition: OpenCodeGlassTransition) -> some View {
    if #available(iOS 26, *) {
      glassEffectTransition(transition == .materialize ? .materialize : .matchedGeometry)
    } else {
      self
    }
  }

  /// Native glass button style on iOS 26 and newer; bordered on iOS 18.
  @ViewBuilder
  func openCodeGlassButtonStyle() -> some View {
    if #available(iOS 26, *) {
      buttonStyle(.glass)
    } else {
      buttonStyle(.bordered)
    }
  }

  /// Native prominent glass button style on iOS 26 and newer; bordered prominent on iOS 18.
  @ViewBuilder
  func openCodeGlassProminentButtonStyle() -> some View {
    if #available(iOS 26, *) {
      buttonStyle(.glassProminent)
    } else {
      buttonStyle(.borderedProminent)
    }
  }

  /// Native prominent glass. Keeping this here prevents custom blue rectangles
  /// from drifting away from the platform's interaction and accessibility states.
  @ViewBuilder
  func openCodePrimaryButton() -> some View {
    if #available(iOS 26, *) {
      buttonStyle(.glassProminent)
        .controlSize(.large)
    } else {
      buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
  }

  /// Neutral companion to the primary action.
  @ViewBuilder
  func openCodeSecondaryButton() -> some View {
    if #available(iOS 26, *) {
      buttonStyle(.glass)
        .controlSize(.large)
    } else {
      buttonStyle(.bordered)
        .controlSize(.large)
    }
  }

  /// Places a bar in the safe area: `safeAreaBar` on iOS 26 and newer,
  /// `safeAreaInset` on iOS 18.
  @ViewBuilder
  func openCodeSafeAreaBar<V: View>(
    edge: VerticalEdge,
    alignment: HorizontalAlignment = .center,
    spacing: CGFloat? = nil,
    @ViewBuilder content: () -> V
  ) -> some View {
    if #available(iOS 26, *) {
      safeAreaBar(edge: edge, alignment: alignment, spacing: spacing, content: content)
    } else {
      safeAreaInset(edge: edge, alignment: alignment, spacing: spacing, content: content)
    }
  }

  /// Configures the system scroll-edge effect style on iOS 26 and newer.
  @ViewBuilder
  func openCodeScrollEdgeEffectStyle(_ style: OpenCodeScrollEdgeStyle, for edges: Edge.Set) -> some View {
    if #available(iOS 26, *) {
      scrollEdgeEffectStyle(style == .hard ? .hard : .soft, for: edges)
    } else {
      self
    }
  }

  /// Hides or shows the system scroll-edge effect on iOS 26 and newer.
  @ViewBuilder
  func openCodeScrollEdgeEffectHidden(_ hidden: Bool = true, for edges: Edge.Set = .all) -> some View {
    if #available(iOS 26, *) {
      scrollEdgeEffectHidden(hidden, for: edges)
    } else {
      self
    }
  }

  /// Sets a navigation bar subtitle on iOS 26 and newer.
  @ViewBuilder
  func openCodeNavigationSubtitle(_ subtitle: String) -> some View {
    if #available(iOS 26, *) {
      navigationSubtitle(subtitle)
    } else {
      self
    }
  }
}
