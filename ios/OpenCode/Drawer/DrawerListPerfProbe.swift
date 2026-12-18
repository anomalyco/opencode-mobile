import SwiftUI
import UIKit

/// `PerformanceSmoothnessTests.testDrawerFling`: the drawer list's first
/// render and memory. A probe in the list's background notes when the list
/// was made and marks `drawer_list_first_frame` on the first display frame
/// that shows rows, then `drawer_list_footprint` once a second for 20 s. PERF and DEBUG
/// builds launched with `OPENCODE_PERF_FRAMES=1` only; otherwise nothing.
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

  /// Behind the drawer's list: notes the mount and watches frames until
  /// rows show. Nothing outside a probed lab run.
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
    func makeUIView(context: Context) -> ProbeView {
      DrawerListPerfProbe.mountStarted()
      return ProbeView()
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {}
  }

  final class ProbeView: UIView {
    private var link: CADisplayLink?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard window != nil, !DrawerListPerfProbe.marked, !DrawerListPerfProbe.hasExpired else {
        stopLink()
        return
      }
      guard link == nil else { return }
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

    private func tick() {
      if window == nil || DrawerListPerfProbe.hasExpired {
        stopLink()
        return
      }
      var ancestor = superview
      while let current = ancestor {
        if current.isHidden { return }
        ancestor = current.superview
      }
      // The drawer's own host: the nearest ancestor holding a collection view.
      var root: UIView? = superview
      while let candidate = root, DrawerListPerfProbe.collectionView(in: candidate) == nil {
        root = candidate.superview
      }
      if DrawerListPerfProbe.frame(root) || window == nil {
        stopLink()
      }
    }
  }
  #endif
}
