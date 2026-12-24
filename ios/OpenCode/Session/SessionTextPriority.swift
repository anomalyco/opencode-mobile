import ComposableArchitecture
import SwiftUI

/// Compact Image Previews: what this session reads and streams goes before its images (`MediaPriority`). Its own body, so
/// only it is evaluated again when that changes, and with the experiment off it reads nothing.
struct SessionTextPriority: ViewModifier {
  private struct Traffic: Equatable {
    var isReading = false
    var isReplying = false
  }

  let store: StoreOf<SessionFeature>
  let reader: SessionScrollEdgeBridge
  @Shared(.experimental(.compactImagePreviews)) private var previewsSwitch

  private var traffic: Traffic {
    guard ExperimentalFeature.compactImagePreviews.isActive(previewsSwitch) else { return Traffic() }
    return Traffic(isReading: store.refresh != nil || store.isLoadingEarlier, isReplying: store.isRunning)
  }

  func body(content: Content) -> some View {
    content
      .onAppear { set(traffic) }
      .onChange(of: traffic) { set($1) }
      .onDisappear { set(Traffic()) }
  }

  private func set(_ traffic: Traffic) {
    MediaPriority.note(reader, isReading: traffic.isReading, isReplying: traffic.isReplying)
  }
}