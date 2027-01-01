import CoreGraphics
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// What the composer glides by when the keyboard's predictive bar hides or
/// returns without an animation: only what the keyboard's cover of its window
/// changed (`DockedKeyboard.unanimatedStep`).
struct ComposerKeyboardStepTests {
  // iPhone 17 Pro Max: the bar hiding takes the keys from 347 to 320 pt.
  let screenMaxY: CGFloat = 956
  let withBar = CGRect(x: 0, y: 609, width: 440, height: 347)
  let withoutBar = CGRect(x: 0, y: 636, width: 440, height: 320)

  @Test func aFullScreenWindowGlidesByTheBar() {
    let window = CGRect(x: 0, y: 0, width: 440, height: 956)
    #expect(DockedKeyboard.unanimatedStep(from: withBar, to: withoutBar, over: window, screenMaxY: screenMaxY) == 27)
    #expect(DockedKeyboard.unanimatedStep(from: withoutBar, to: withBar, over: window, screenMaxY: screenMaxY) == -27)
  }

  /// Stage Manager: a window above the keys keeps its safe area, so its
  /// composer holds still.
  @Test func aWindowTheKeyboardDoesntCoverDoesntMove() {
    let above = CGRect(x: 40, y: 60, width: 360, height: 500)
    #expect(DockedKeyboard.unanimatedStep(from: withBar, to: withoutBar, over: above, screenMaxY: screenMaxY) == nil)
    #expect(DockedKeyboard.unanimatedStep(from: withoutBar, to: withBar, over: above, screenMaxY: screenMaxY) == nil)
    let beside = CGRect(x: 500, y: 0, width: 300, height: 956)
    #expect(DockedKeyboard.unanimatedStep(from: withBar, to: withoutBar, over: beside, screenMaxY: screenMaxY) == nil)
  }

  /// A window whose bottom sits between the keys' two tops only gains what
  /// the keys covered of it.
  @Test func aPartlyCoveredWindowGlidesByItsShare() {
    let window = CGRect(x: 40, y: 60, width: 360, height: 560)
    #expect(DockedKeyboard.unanimatedStep(from: withBar, to: withoutBar, over: window, screenMaxY: screenMaxY) == 11)
  }

  /// UIKit posts the last change again each time its keyboard-tracking window
  /// lays out, which the gliding hold causes every frame: a repeat must not
  /// seed the hold again, or it runs away (the composer drawn hundreds of
  /// points from its slot).
  @Test func aRepeatedNotificationSeedsOnce() {
    var seeds = ComposerKeyboardStepSeeds()
    #expect(seeds.seed(hold: 0, step: 27, end: withoutBar) == 27)
    #expect(seeds.seed(hold: 20, step: 27, end: withoutBar) == nil)
    #expect(seeds.seed(hold: 12, step: 27, end: withoutBar) == nil)
  }

  /// The bar hiding and showing again are two steps, the second carrying
  /// what's left of the first.
  @Test func aChangeBackIsAStep() {
    var seeds = ComposerKeyboardStepSeeds()
    #expect(seeds.seed(hold: 0, step: 27, end: withoutBar) == 27)
    #expect(seeds.seed(hold: 10, step: -27, end: withBar) == -17)
    #expect(seeds.seed(hold: -17, step: 27, end: withoutBar) == 10)
  }

  /// A change that isn't a step (animated, or while the app is inactive)
  /// still moves the keys: the same step after it is a new one.
  @Test func aStepAfterAnotherChangeCounts() {
    var seeds = ComposerKeyboardStepSeeds()
    #expect(seeds.seed(hold: 0, step: 27, end: withoutBar) == 27)
    #expect(seeds.seed(hold: 0, step: nil, end: withBar) == nil)
    #expect(seeds.seed(hold: 0, step: 27, end: withoutBar) == 27)
  }

  /// However the steps arrive, the hold stays within one step's limit.
  @Test func theHoldStaysWithinOneStep() {
    var seeds = ComposerKeyboardStepSeeds()
    #expect(seeds.seed(hold: 70, step: 60, end: withoutBar) == ComposerKeyboardStepSeeds.limit)
    #expect(seeds.seed(hold: -70, step: -60, end: withBar) == -ComposerKeyboardStepSeeds.limit)
  }

  @Test func anUndockedKeyboardDoesntMoveIt() {
    let window = CGRect(x: 0, y: 0, width: 440, height: 956)
    let floating = withBar.offsetBy(dx: 0, dy: -200), floatingShort = withoutBar.offsetBy(dx: 0, dy: -200)
    #expect(DockedKeyboard.unanimatedStep(from: floating, to: floatingShort, over: window, screenMaxY: screenMaxY) == nil)
  }

  @Test func subPixelEndJitterIsIgnored() {
    var seeds = ComposerKeyboardStepSeeds()
    #expect(seeds.seed(hold: 0, step: 27, end: withoutBar) == 27)
    let jittered = CGRect(x: withoutBar.minX, y: withoutBar.minY + 0.3, width: withoutBar.width, height: withoutBar.height - 0.3)
    #expect(seeds.seed(hold: 20, step: 27, end: jittered) == nil)
    let moved = CGRect(x: withoutBar.minX, y: withoutBar.minY + 1, width: withoutBar.width, height: withoutBar.height - 1)
    #expect(seeds.seed(hold: 20, step: 1, end: moved) == 21)
  }

  @MainActor
  @Test func stopsOnAnimatedChangeAndHide() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let screen = hosted.window.screen.coordinateSpace.bounds
    hosted.window.frame = screen
    let anchor = UIView()
    hosted.window.addSubview(anchor)
    defer { anchor.removeFromSuperview() }

    let step = ComposerKeyboardStep()
    step.anchor = anchor
    defer { step.stop() }

    let tall = CGRect(x: 0, y: screen.maxY - 347, width: screen.width, height: 347)
    let short = CGRect(x: 0, y: screen.maxY - 320, width: screen.width, height: 320)
    let hidden = CGRect(x: 0, y: screen.maxY, width: screen.width, height: 320)
    func note(from begin: CGRect, to end: CGRect, duration: Double) -> Notification {
      Notification(name: UIResponder.keyboardWillChangeFrameNotification, userInfo: [
        UIResponder.keyboardFrameBeginUserInfoKey: begin,
        UIResponder.keyboardFrameEndUserInfoKey: end,
        UIResponder.keyboardAnimationDurationUserInfoKey: duration,
      ])
    }

    step.keyboardChanged(note(from: short, to: tall, duration: 0))
    #expect(step.hold == -27)
    step.keyboardChanged(note(from: tall, to: short, duration: 0.25))
    #expect(step.hold == 0)

    step.keyboardChanged(note(from: short, to: tall, duration: 0))
    #expect(step.hold == -27)
    step.keyboardChanged(note(from: tall, to: hidden, duration: 0))
    #expect(step.hold == 0)
  }
}
