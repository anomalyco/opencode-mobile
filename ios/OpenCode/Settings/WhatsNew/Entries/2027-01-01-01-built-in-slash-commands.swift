nonisolated extension WhatsNewShipped {
  static let builtInSlashCommands: WhatsNewEntry = .feature(
    id: "built-in-slash-commands",
    day: "2027-01-01",
    title: "Commands in the Message Box",
    symbol: "text.bubble",
    tint: .blue,
    summary: "Type a slash command in the message box and send it: /new, /compact, /model, /btw, /feedback and /rename work without leaving the composer.",
    details: [
      "Type / to pick a command beside your server’s own commands.",
      "/rename plans changes the session title, and /btw asks a side question without adding to the session.",
      "Commands work in both a new session and the one you have open.",
    ],
    example: "Type /rename My Session in the message box and send it",
    tryIt: nil
  )
}
