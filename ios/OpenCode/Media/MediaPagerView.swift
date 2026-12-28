import SwiftUI
import UIKit

/// How a change of page is shown: only a step to the page beside it slides.
nonisolated enum MediaPagerTurn: Equatable, Sendable {
  case none, jump, forward, backward

  static func from(_ old: Int?, to new: Int, isScrubbing: Bool, reducesMotion: Bool) -> Self {
    guard let old else { return .jump }
    guard old != new else { return .none }
    guard !isScrubbing, !reducesMotion, abs(new - old) == 1 else { return .jump }
    return new > old ? .forward : .backward
  }
}

/// The viewer's pages, turned sideways like Photos'. `UIPageViewController`
/// holds the page on screen and one either side, so a thousand pages cost what
/// three do. Each page draws itself from the store; this decides only which
/// pages exist and which one is up.
struct MediaPagerView<Page: View>: UIViewControllerRepresentable {
  let preview: TranscriptImagePreview
  let selectedID: String
  /// The filmstrip is moving: each page it passes is put up at once.
  let isScrubbing: Bool
  let reducesMotion: Bool
  let onSelect: (String) -> Void
  @ViewBuilder let page: (String) -> Page

  static var pageSpacing: CGFloat { 20 }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeUIViewController(context: Context) -> UIPageViewController {
    let pager = UIPageViewController(
      transitionStyle: .scroll,
      navigationOrientation: .horizontal,
      options: [.interPageSpacing: Self.pageSpacing]
    )
    pager.view.backgroundColor = .clear
    pager.view.accessibilityIdentifier = "image-gallery"
    pager.delegate = context.coordinator
    context.coordinator.start(pager)
    return pager
  }

  func updateUIViewController(_ pager: UIPageViewController, context: Context) {
    context.coordinator.update(self, in: pager)
  }

  static func dismantleUIViewController(_ pager: UIPageViewController, coordinator: Coordinator) {
    pager.dataSource = nil
    pager.delegate = nil
  }

  @MainActor
  final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private var parent: MediaPagerView
    /// The pages `UIPageViewController` holds now; it asks for one again
    /// while it still has it.
    private var live: [String: WeakPage] = [:]
    private var neighbors: [String?] = []
    /// A step sideways is under way: another change must not slide over it.
    private var isSliding = false
    /// A thrown filmstrip can pass a hundred pages a second. Its thumbnails
    /// show each one; the pages themselves keep to `scrubInterval`.
    private static var scrubInterval: Duration { .milliseconds(50) }
    private var lastScrubbed: ContinuousClock.Instant?
    private var waitingScrub: Task<Void, Never>?

    private struct WeakPage { weak var controller: MediaPageController? }

    init(_ parent: MediaPagerView) { self.parent = parent }

    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

    // MARK: Updating

    func start(_ pager: UIPageViewController) {
      setSource(of: pager)
      show(parent.selectedID, .jump, in: pager)
    }

    func update(_ parent: MediaPagerView, in pager: UIPageViewController) {
      self.parent = parent
      for (id, page) in live {
        guard let controller = page.controller else {
          live[id] = nil
          continue
        }
        controller.rootView = AnyView(parent.page(id))
      }
      setSource(of: pager)
      let shown = shownID(in: pager)
      guard let selected = parent.preview.index(of: parent.selectedID) else { return }
      guard shown != parent.selectedID else {
        // Pages came or went beside this one: the ones it holds are stale.
        if neighbors != neighborIDs(of: selected), !isMoving(pager) { show(parent.selectedID, .jump, in: pager) }
        return
      }
      let turn = MediaPagerTurn.from(
        shown.flatMap(parent.preview.index(of:)), to: selected,
        isScrubbing: parent.isScrubbing || isSliding || isMoving(pager), reducesMotion: parent.reducesMotion
      )
      if parent.isScrubbing {
        guard waitingScrub == nil else { return }
        if let last = lastScrubbed, last.duration(to: .now) < Self.scrubInterval {
          waitingScrub = Task { [weak self, weak pager] in
            try? await Task.sleep(until: last + Self.scrubInterval, clock: .continuous)
            guard let self, let pager else { return }
            waitingScrub = nil
            lastScrubbed = nil
            update(self.parent, in: pager)
          }
          return
        }
        lastScrubbed = .now
      }
      show(parent.selectedID, turn, in: pager)
    }

    private func show(_ id: String, _ turn: MediaPagerTurn, in pager: UIPageViewController) {
      guard turn != .none, let index = parent.preview.index(of: id) else { return }
      neighbors = neighborIDs(of: index)
      let controller = controller(for: id)
      guard turn != .jump else {
        isSliding = false
        pager.setViewControllers([controller], direction: .forward, animated: false)
        return
      }
      isSliding = true
      pager.setViewControllers([controller], direction: turn == .forward ? .forward : .reverse, animated: true) { [weak self, weak pager] _ in
        // On a later turn: called back from inside its own transition, it
        // keeps the pages it had cached beside the old one.
        Task { @MainActor [weak self, weak pager] in
          guard let self, let pager, isSliding else { return }
          isSliding = false
          guard shownID(in: pager) == id, parent.selectedID == id, !isMoving(pager) else { return }
          pager.setViewControllers([self.controller(for: id)], direction: .forward, animated: false)
        }
      }
    }

    /// A lone page has nowhere to turn, and doesn't pull at its edges.
    private func setSource(of pager: UIPageViewController) {
      let source = parent.preview.pages.count > 1 ? self : nil
      if pager.dataSource !== source { pager.dataSource = source }
    }

    private func shownID(in pager: UIPageViewController) -> String? {
      (pager.viewControllers?.first as? MediaPageController)?.id
    }

    /// A finger, or what it threw, is moving the pages: they're left alone.
    private func isMoving(_ pager: UIPageViewController) -> Bool {
      guard let scroll = pager.view.subviews.lazy.compactMap({ $0 as? UIScrollView }).first else { return false }
      return scroll.isDragging || scroll.isDecelerating
    }

    private func neighborIDs(of index: Int) -> [String?] { [id(at: index - 1), id(at: index + 1)] }

    private func id(at index: Int) -> String? {
      parent.preview.pages.indices.contains(index) ? parent.preview.pages[index].id : nil
    }

    private func controller(for id: String) -> MediaPageController {
      if let controller = live[id]?.controller { return controller }
      let controller = MediaPageController(id: id, rootView: AnyView(parent.page(id)))
      live[id] = WeakPage(controller: controller)
      return controller
    }

    private func controller(beside controller: UIViewController, by offset: Int) -> UIViewController? {
      guard let shown = controller as? MediaPageController, let index = parent.preview.index(of: shown.id) else { return nil }
      return id(at: index + offset).map { self.controller(for: $0) }
    }

    // MARK: UIPageViewController

    func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
      self.controller(beside: controller, by: -1)
    }

    func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
      self.controller(beside: controller, by: 1)
    }

    func pageViewController(
      _ pager: UIPageViewController,
      didFinishAnimating finished: Bool,
      previousViewControllers: [UIViewController],
      transitionCompleted completed: Bool
    ) {
      guard completed, let id = shownID(in: pager), let index = parent.preview.index(of: id) else { return }
      neighbors = neighborIDs(of: index)
      if id != parent.selectedID { parent.onSelect(id) }
    }
  }
}

/// One page, see-through so the dark room and the session behind it show.
final class MediaPageController: UIHostingController<AnyView> {
  let id: String

  init(id: String, rootView: AnyView) {
    self.id = id
    super.init(rootView: rootView)
    view.backgroundColor = .clear
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
}
