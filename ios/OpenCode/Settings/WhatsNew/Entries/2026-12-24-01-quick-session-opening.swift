nonisolated extension WhatsNewShipped {
  static let quickSessionOpening: WhatsNewEntry = .smaller(
    id: "quick-session-opening",
    day: "2026-12-24",
    title: "Quick Session Opening",
    symbol: "hare",
    summary: "Turn on Quick Session Opening in Settings › Experimental › Drawer and the drawer starts closing the moment you tap a session, with its name in the header and its messages right behind.",
    tryIt: .open(.experiment("quick-session-opening"))
  )
}
