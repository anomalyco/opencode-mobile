nonisolated extension WhatsNewShipped {
  static let sessionGoal: WhatsNewEntry = .feature(
    id: "session-goal",
    day: "2026-12-27",
    title: "Follow a Goal",
    symbol: "target",
    tint: .blue,
    summary: "When a session works towards a goal, a pill above the message box shows whether it’s being followed, paused, or reached.",
    details: [
      "Tap the pill to read the goal and why it was paused or reached.",
      "Pause, resume, or clear the goal from the same panel.",
      "Goals need a server with the goal plugin.",
    ],
    example: "Send /goal with what you want done, then tap Following goal"
  )
}
