nonisolated extension WhatsNewShipped {
  static let openCodeLink: WhatsNewEntry = .feature(
    id: "opencode-link",
    day: "2027-01-01",
    title: "OpenCode Link",
    symbol: "link",
    tint: .blue,
    summary: "Link with your computer from any network using a 22-character code or QR code—no port forwarding or tunnel setup required.",
    details: [
      "Open Settings › Link → Link device on your computer, run opencode link, or type /link in the TUI.",
      "Connections are encrypted and authenticated end to end with your computer’s pinned key.",
      "Existing HTTP servers that support OpenCode Link upgrade quietly in the background, and Direct HTTP remains available under Advanced.",
    ],
    example: "Run opencode link on your computer and scan the QR code",
    tryIt: nil
  )
}
