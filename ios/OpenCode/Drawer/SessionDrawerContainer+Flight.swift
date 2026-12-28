import UIKit

/// The drawer closing onto a session just tapped. The card, its scrim and the list behind it play the spring's own path on
/// the render server, so the session being built on the main thread never holds them. The spring underneath still steps
/// the layers' own values, and lands them.
extension SessionDrawerViewController {
  private static var flightKey: String { "session-opening" }

  func closeOntoTappedSession() {
    guard isPresented, catchUp == nil, sidebarShown == nil, !isPanInFlight else { return }
    setPresented(false, animated: true)
    guard var path = spring, !keyboardHold.isHolding, !AnimationTimeScale.shared.isScaled, drawerWidth > 0 else { return }
    let step: CGFloat = 1.0 / 120
    var offsets: [CGFloat] = []
    repeat {
      offsets.append(min(max(path.position, 0), drawerWidth))
    } while !path.step(step).contains(.settled) && offsets.count < 240
    offsets.append(path.target)
    let maximum = DrawerDim.maximum(for: traitCollection)
    let shares = offsets.map { $0 / drawerWidth }
    // As far along as the spring's own first step would be.
    let began = CACurrentMediaTime() - 1.0 / 60
    fly(cardView.layer, "transform.translation.x", offsets, step: step, began: began)
    fly(dimmingView.layer, "opacity", shares, step: step, began: began)
    fly(drawerHost.view.layer, "transform.scale", shares.map { DrawerDepth.scale(progress: $0, reducedMotion: !recedes) }, step: step, began: began)
    fly(drawerDimView.layer, "opacity", shares.map { DrawerDim.alpha(progress: $0, maximum: maximum) }, step: step, began: began)
    isFlying = true
  }

  /// Leaves the card where it is drawn: the spring's own value may be a held-up frame behind.
  func endFlight(landed: Bool) {
    guard isFlying else { return }
    isFlying = false
    let drawn = cardView.layer.presentation().map(\.transform.m41)
    for layer in [cardView.layer, dimmingView.layer, drawerHost.view.layer, drawerDimView.layer] { layer.removeAnimation(forKey: Self.flightKey) }
    if !landed, let drawn { apply(offset: min(max(drawn, 0), drawerWidth)) }
  }

  private func fly(_ layer: CALayer, _ property: String, _ values: [CGFloat], step: CGFloat, began: CFTimeInterval) {
    let flight = CAKeyframeAnimation(keyPath: property)
    flight.values = values
    flight.calculationMode = .linear
    flight.duration = CFTimeInterval(step) * CFTimeInterval(values.count - 1)
    flight.beginTime = layer.convertTime(began, from: nil)
    flight.fillMode = .both
    flight.isRemovedOnCompletion = false
    flight.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    layer.add(flight, forKey: Self.flightKey)
  }
}
