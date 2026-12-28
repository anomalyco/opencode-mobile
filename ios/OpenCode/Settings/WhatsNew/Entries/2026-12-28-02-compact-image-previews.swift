nonisolated extension WhatsNewShipped {
  static let compactImagePreviews: WhatsNewEntry = .smaller(
    id: "compact-image-previews",
    day: "2026-12-28",
    title: "Compact Image Previews",
    symbol: "photo.badge.arrow.down",
    summary: "Turn on Compact Image Previews in Settings › Experimental › Transcript and servers that support it send images sized for the screen, after the text. On a slow connection or in Low Data Mode, tap an image to load it; the original still opens full screen.",
    tryIt: .open(.experiment("compact-image-previews"))
  )
}
