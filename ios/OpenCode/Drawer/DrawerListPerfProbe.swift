import SwiftUI
import UIKit

/// `PerformanceSmoothnessTests.testDrawerFling`: the drawer list's first
/// visible render and memory delta. A probe in the list's background starts
/// timing when the list first becomes visible (immediately when mounted
/// visible, or on `DrawerListController.drawerWillShow` when the phone drawer
/// mounts hidden at launch) and marks `drawer_list_first_frame` on the first
/// display frame showing at least four rows, then `drawer_list_footprint` once
/// a second for 20 s. Active only in `DEBUG` / `PERF` builds launched with
/// `OPENCODE_PERF_FRAMES=1`; otherwise a no-op.
enum DrawerListPerfProbe {
  #if DEBUG || PERF
  @MainActor static let isEnabled = ProcessInfo.processInfo.environment["OPENCODE_PERF_FRAMES"] == "1"
  @MainActor private static var mountTime: CFTimeInterval?
  @MainActor private static var mountFootprint = 0
  @MainActor private static var marked = false
  private static let timeout: CFTimeInterval = 20
  @MainActor fileprivate static var hasExpired: Bool { mountTime.map { CACurrentMediaTime() - $0 > timeout } ?? false }

  @MainActor static func mountStarted() {
    guard isEnabled, mountTime == nil else { return }
    mountTime = CACurrentMediaTime()
    mountFootprint = LabMarks.physicalFootprintKB()
  }

  @MainActor fileprivate static func frame(_ root: UIView?) -> Bool {
    guard !hasExpired else { return true }
    guard !marked, let mountTime, let root else { return marked }
    guard let list = collectionView(in: root), list.visibleCells.count >= 4 else { return false }
    marked = true
    let footprint = LabMarks.physicalFootprintKB()
    LabMarks.mark("drawer_list_first_frame", values: [
      "ms": Int(((CACurrentMediaTime() - mountTime) * 1_000).rounded()),
      "footprintKB": footprint,
      "deltaKB": footprint - mountFootprint,
      "cells": list.visibleCells.count,
    ])
    for second in 1...20 {
      DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(second)) {
        LabMarks.mark("drawer_list_footprint", values: ["footprintKB": LabMarks.physicalFootprintKB(), "second": second])
      }
    }
    return true
  }

  @MainActor private static func collectionView(in view: UIView) -> UICollectionView? {
    if let list = view as? UICollectionView { return list }
    for subview in view.subviews {
      if let found = collectionView(in: subview) { return found }
    }
    return nil
  }
  #endif

  /// Behind the drawer's list: waits until the drawer is visible, then watches
  /// frames until rows show. Nothing outside a probed lab run.
  struct Marker: ViewModifier {
    func body(content: Content) -> some View {
      #if DEBUG || PERF
      if DrawerListPerfProbe.isEnabled {
        content.background { Probe().allowsHitTesting(false).accessibilityHidden(true) }
      } else {
        content
      }
      #else
      content
      #endif
    }
  }

  #if DEBUG || PERF
  private struct Probe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) {}
  }

  final class ProbeView: UIView {
    private var link: CADisplayLink?
    private var observingShow = false

    var isMeasuring: Bool { link != nil }
    var isWaitingToShow: Bool { observingShow }

    private var isHiddenInHierarchy: Bool {
      var ancestor = superview
      while let current = ancestor {
        if current.isHidden { return true }
        ancestor = current.superview
      }
      return false
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard window != nil, !DrawerListPerfProbe.marked, !DrawerListPerfProbe.hasExpired else {
        stop()
        return
      }
      if isHiddenInHierarchy {
        // Defer timing and the display link until `drawerWillShow` so the phone
        // drawer's hidden launch mount neither inflates the metric nor spins a
        // 120 Hz callback while closed.
        stopLink()
        observeShowIfNeeded()
      } else {
        beginMeasuring()
      }
    }

    @objc private func drawerWillShow(_ notification: Notification) {
      guard window != nil,
            let shown = notification.object as? UIView,
            isDescendant(of: shown),
            !isHiddenInHierarchy
      else { return }
      beginMeasuring()
    }

    @objc private func windowDidBecomeVisible(_ notification: Notification) {
      guard let window, (notification.object as? UIWindow) === window, !isHiddenInHierarchy else { return }
      beginMeasuring()
    }

    private func observeShowIfNeeded() {
      guard !observingShow else { return }
      observingShow = true
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(drawerWillShow(_:)),
        name: DrawerListController.drawerWillShow,
        object: nil
      )
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(windowDidBecomeVisible(_:)),
        name: UIWindow.didBecomeVisibleNotification,
        object: nil
      )
    }

    private func stopObservingShow() {
      guard observingShow else { return }
      observingShow = false
      NotificationCenter.default.removeObserver(self, name: DrawerListController.drawerWillShow, object: nil)
      NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeVisibleNotification, object: nil)
    }

    private func beginMeasuring() {
      stopObservingShow()
      guard window != nil, !DrawerListPerfProbe.marked else { return }
      DrawerListPerfProbe.mountStarted()
      guard !DrawerListPerfProbe.hasExpired, link == nil else { return }
      link = DisplayLinkTarget.link { [weak self] link in
        guard let self else {
          link.invalidate()
          return
        }
        self.tick()
      }
    }

    private func stopLink() {
      link?.invalidate()
      link = nil
    }

    private func stop() {
      stopObservingShow()
      stopLink()
    }

    private func tick() {
      if window == nil || DrawerListPerfProbe.hasExpired {
        stop()
        return
      }
      if isHiddenInHierarchy { return }
      // The drawer's own host: the nearest ancestor holding a collection view.
      var root: UIView? = superview
      while let candidate = root, DrawerListPerfProbe.collectionView(in: candidate) == nil {
        root = candidate.superview
      }
      if DrawerListPerfProbe.frame(root) || window == nil {
        stop()
      }
    }
  }
  #endif
}