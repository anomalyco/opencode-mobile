import ComposableArchitecture
import SwiftUI

/// A session tapped in the drawer, with Quick Session Opening (experimental): what the screen answers with before the
/// session itself is built.
///
/// Building it takes several frames of the main thread. So the tap's own frame only sets the drawer moving, on the render
/// server where that work can't hold it up, names the session in the header and clears the old one's rows. The rows the
/// phone has go into the list in the frame after it, and the rest of the session follows them.
@MainActor @Observable
final class SessionOpening {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  struct Arrival: Equatable {
    var identity: TranscriptIdentity
    var title: String
    var project: String?
  }

  /// Read only by the header's title and the composer's pills, so nothing else is drawn again for it.
  private(set) var arriving: Arrival?
  @ObservationIgnored var closeDrawer: (() -> Void)?
  @ObservationIgnored weak var transcript: SessionScrollEdgeBridge?
  @ObservationIgnored weak var view: UIView?
  @ObservationIgnored private var link: UIUpdateLink?
  /// Which answer a commit belongs to: a second tap drops the first one's.
  @ObservationIgnored private var turn = 0
  @ObservationIgnored private var open: (() -> Void)?

  var isAnswering: Bool { open != nil }

  /// `arrival` is nil while the old session's words stand elsewhere on the card too: it leaves whole, and only the drawer
  /// answers.
  func answer(_ arrival: Arrival?, rows: @escaping () -> SessionTranscriptView?, then open: @escaping () -> Void) {
    self.open = open
    if let arrival {
      arriving = arrival
      transcript?.holdsRows = true
      transcript?.onHideRows?(true)
    }
    closeDrawer?()
    let shows = arrival != nil
    link?.isEnabled = false
    guard let view, view.window != nil else { return finish() }
    turn += 1
    let turn = turn
    link = .afterCommit(in: view) { [weak self] in
      guard let self, self.turn == turn else { return }
      guard shows, let transcript, let rows = rows() else { return finish() }
      transcript.onShowRows?(rows.configuration(using: .init()))
      link = .afterCommit(in: view) { [weak self] in
        guard self?.turn == turn else { return }
        self?.finish()
      }
    }
  }

  /// Opens the session now, when it waits for a frame.
  func finish() {
    link?.isEnabled = false
    link = nil
    guard let open else { return }
    turn += 1
    self.open = nil
    transcript?.holdsRows = false
    open()
    if arriving != nil { arriving = nil }
  }
}

/// The header's title, which names a tapped session before the store has it.
struct ArrivingTitle<Content: View>: View {
  let opening: SessionOpening?
  let identity: TranscriptIdentity
  let title: String
  let project: String?
  let isSyncing: Bool
  @ViewBuilder let content: (SessionOpening.Arrival, _ isSyncing: Bool) -> Content

  var body: some View {
    let arriving = opening?.arriving
    content(arriving ?? .init(identity: identity, title: title, project: project), arriving == nil && isSyncing)
  }
}

extension View {
  /// The old session's pills don't stand under the new one's name.
  func hiddenWhileOpening(_ opening: SessionOpening?) -> some View {
    modifier(HiddenWhileOpening(opening: opening))
  }
}

private struct HiddenWhileOpening: ViewModifier {
  let opening: SessionOpening?

  func body(content: Content) -> some View {
    content.opacity(opening?.arriving == nil ? 1 : 0)
  }
}

/// See `SessionDrawerContainer.contentInputs`.
struct SessionContentInputs: Equatable {
  var store: ObjectIdentifier
  var listContext: SessionListContext
  var usesSidebar: Bool
  var isSidebarShown: Bool
  var isCatchingUp: Bool
}
