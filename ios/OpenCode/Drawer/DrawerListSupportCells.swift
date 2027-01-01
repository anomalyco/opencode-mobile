import ComposableArchitecture
import SwiftUI
import UIKit

/// Catch Up or What’s New above the sections, collapsing on the drawer's
/// shortcut spring (`DrawerShortcutMotion`): height, insets, scale and blur. Hosted SwiftUI (`RollingNumber`,
/// the hold menus); the row reads the motion itself, so the spring never
/// reaches the collection view as anything but a size change.
struct DrawerListShortcutRow: View {
  enum Kind { case catchUp, whatsNew }
  let kind: Kind
  let motion: DrawerShortcutMotion
  let shortcuts: DrawerListShortcuts
  let style: DrawerListStyle
  let reducedMotion: Bool
  let showsCatchUp: Bool
  let showsWhatsNew: Bool
  let openCatchUp: () -> Void
  let markAllRead: () -> Void
  let openWhatsNew: () -> Void
  let hideWhatsNew: () -> Void

  var body: some View {
    let catchUpProgress = motion.catchUpProgress(fallback: showsCatchUp)
    let whatsNewProgress = motion.whatsNewProgress(fallback: showsWhatsNew)
    switch kind {
    case .catchUp:
      let count = shortcuts.catchUpCount > 0 ? shortcuts.catchUpCount : max(motion.displayedCatchUpCount, 1)
      let canMarkAllRead = shortcuts.catchUpCount > 0 ? shortcuts.canMarkAllRead : motion.displayedCanMarkAllRead
      // Finished, it stays All Caught Up while it rests and folds away.
      let finished = shortcuts.catchUpFinished || (shortcuts.catchUpCount == 0 && motion.finishStart != nil)
      collapse(
        progress: catchUpProgress,
        wantsOpen: motion.catchUpWantsOpen(fallback: showsCatchUp),
        top: style.shortcutsTop * catchUpProgress,
        bottom: style.shortcutsBelow * (1 - whatsNewProgress) * catchUpProgress
      ) {
        if finished {
          DrawerCatchUpFinishedLabel(
            start: motion.finishStart,
            fromCount: count,
            reducedMotion: reducedMotion,
            cornerRadius: style.cornerRadius
          )
        } else {
          catchUpButton(count: count, canMarkAllRead: canMarkAllRead)
        }
      }
    case .whatsNew:
      collapse(
        progress: whatsNewProgress,
        wantsOpen: motion.whatsNewWantsOpen(fallback: showsWhatsNew),
        top: (style.shortcutsGap * catchUpProgress + style.shortcutsTop * (1 - catchUpProgress)) * whatsNewProgress,
        bottom: style.shortcutsBelow * whatsNewProgress
      ) {
        WhatsNewButton(action: openWhatsNew, onHide: hideWhatsNew)
      }
    }
  }

  private func catchUpButton(count: Int, canMarkAllRead: Bool) -> some View {
    Button(action: openCatchUp) {
      DrawerShortcutLabel(title: "Catch Up", systemImage: "rectangle.stack") {
        RollingNumber(
          count,
          font: .textStyle(DrawerTunables.countFont.value.uiTextStyle, monospacedDigits: true),
          alignment: .trailing
        )
        .foregroundStyle(.secondary)
      }
      .background(Color(.systemBackground), in: .rect(cornerRadius: style.cornerRadius))
      .contentShape(.contextMenuPreview, .rect(cornerRadius: style.cornerRadius))
    }
    .buttonStyle(.plain)
    .modifier(RecentRowMenu(enabled: canMarkAllRead) {
      Button("Mark All as Read", systemImage: "envelope.open", action: markAllRead)
    })
    .accessibilityLabel("Catch Up")
    .accessibilityActions {
      if canMarkAllRead { Button("Mark All as Read", action: markAllRead) }
    }
    .accessibilityValue(count == 1 ? "1 session" : "\(count) sessions")
    .accessibilityHint("Swipe through unread and waiting sessions")
    .accessibilityIdentifier("drawer-catch-up")
  }

  private func collapse<Content: View>(
    progress: CGFloat,
    wantsOpen: Bool,
    top: CGFloat,
    bottom: CGFloat,
    @ViewBuilder content: () -> Content
  ) -> some View {
    let clamped = min(max(progress, 0), 1)
    let minScale = DrawerTunables.shortcutScale.value
    let scale = reducedMotion ? 1 : (minScale + (1 - minScale) * clamped)
    let blur = reducedMotion ? 0 : DrawerTunables.shortcutBlur.value
    return content()
      .scaleEffect(scale, anchor: .top)
      .modifier(MotionBlurReveal(progress: clamped, maxBlur: blur, rise: 0))
      .frame(height: clamped >= 0.999 ? nil : max(0, style.rowHeight * clamped), alignment: .top)
      .allowsHitTesting(wantsOpen)
      .padding(.top, top)
      .padding(.bottom, bottom)
      .padding(.horizontal, style.rowEdge)
  }
}

/// No sessions, or no results for a search, on the text edge.
struct DrawerListEmptyRow: View {
  let search: String
  let style: DrawerListStyle

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if search.isEmpty {
        Text("No Sessions")
          .font(.headline)
        Text("Start one with New Session.")
          .foregroundStyle(.secondary)
      } else {
        Text("No Results for “\(search)”")
          .font(.headline)
        Text("Check the spelling or try a new search.")
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 12)
    .accessibilityElement(children: .combine)
    .padding(.leading, style.rowEdge + style.textInset)
    .padding(.trailing, style.rowEdge)
    .accessibilityIdentifier("drawer-empty")
  }
}

/// Under the last row: a spinner while the next page is read, or the read
/// that failed with Try Again.
struct DrawerListFooterRow: View {
  let footer: DrawerListFooter
  let style: DrawerListStyle
  let retry: () -> Void

  var body: some View {
    Group {
      switch footer {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity)
          .accessibilityLabel("Loading more sessions")
          .accessibilityIdentifier("drawer-load-more")
      case .failed:
        HStack(spacing: 8) {
          Text("Couldn’t load more sessions")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
          Button("Try Again", action: retry)
            .font(.footnote.weight(.semibold))
            .frame(minHeight: 44)
            .accessibilityIdentifier("drawer-load-more-retry")
        }
        .padding(.leading, style.rowEdge + style.textInset)
        .padding(.trailing, style.rowEdge + style.textInset)
      }
    }
    .frame(minHeight: style.rowHeight)
  }
}

/// A deletion that failed, above the sections.
struct DrawerListDeletionErrorRow: View {
  let message: String
  let style: DrawerListStyle

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
        .accessibilityHidden(true)
      Text(message)
    }
    .padding(.leading, style.textInset)
    .font(.footnote)
    .foregroundStyle(.red)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .padding(.horizontal, style.rowEdge)
    .accessibilityIdentifier("drawer-deletion-error")
  }
}

/// After the last row: the Archived page, where archived sessions are
/// searched, opened and brought back.
struct DrawerListArchivedRow: View {
  let style: DrawerListStyle
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      DrawerShortcutLabel(title: "Archived", systemImage: "archivebox") {
        Image(systemName: "chevron.forward")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .padding(.horizontal, style.rowEdge)
    .padding(.vertical, 8)
    .accessibilityLabel("Archived")
    .accessibilityHint("Shows archived sessions")
    .accessibilityIdentifier("drawer-archived")
  }
}
