nonisolated extension WhatsNewShipped {
  static let agentSelection: WhatsNewEntry = .feature(
    id: "agent-selection",
    day: "2026-12-27",
    title: "Choose Your Agent",
    symbol: "person.crop.circle",
    tint: .blue,
    summary: "Turn on Agent Selection in Settings › Sessions to switch between Build, Plan and your own agents in the message box.",
    details: [
      "The model follows your agent: each one starts on the model it’s set up with.",
      "Switch back to an agent and the model you used with it comes back.",
      "While it’s off, new sessions use your computer’s default agent.",
    ],
    example: "Turn on Agent Selection, start a new session, then tap Build and choose Plan",
    tryIt: .open(.sessions)
  )
}
