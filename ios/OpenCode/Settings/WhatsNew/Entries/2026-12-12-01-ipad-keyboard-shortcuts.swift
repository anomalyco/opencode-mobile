nonisolated extension WhatsNewShipped {
  static let ipadKeyboardShortcuts: WhatsNewEntry = .feature(
    id: "ipad-keyboard-shortcuts",
    day: "2026-12-12",
    title: "Session Keyboard Shortcuts",
    symbol: "command",
    tint: .blue,
    summary: "Jump between sessions, search the sidebar, and start a new session from a hardware keyboard on iPad.",
    details: [
      "Press ⌘1 through ⌘9 to open the top nine sessions in your sidebar’s order.",
      "Press ⌥⌘↑ and ⌥⌘↓ to step to the previous or next session.",
      "Press ⌘F to open and focus sidebar search, and ⇧⌘N to start a new session.",
      "Hold ⌘ on iPad to see every shortcut for the focused window.",
    ],
    example: "Hold ⌘ on iPad to view the Sessions menu, or press ⌘1 to jump to your top session"
  )
}