nonisolated extension WhatsNewShipped {
  static let desktopSidebar: WhatsNewEntry = .feature(
    id: "desktop-sidebar",
    day: "2026-12-30",
    title: "Sidebar list options",
    symbol: "slider.horizontal.3",
    tint: .gray,
    summary: "Sort, group, and customize the session drawer to match OpenCode Desktop, with collapsible sections, custom groups, Home, and timed hiding.",
    details: [
      "Tap the sliders button on the first main section header (Recent, Unread, Running, Sessions, or Projects) to switch between Recent and Manual sort, group by Status or Project, and toggle Time, Project, Server, Session count, and row actions.",
      "Tap any section or project header to fold it, or hold a row to move it into a custom section or hide it for 1 hour, 4 hours, 1 day, 1 week, until reply, or forever.",
      "Open Home at the top of the drawer to browse projects and recent sessions grouped by day."
    ],
    example: "Hidden sessions stay tucked into a collapsed Hidden section at the bottom and return automatically when their timer ends or a reply arrives."
  )
}