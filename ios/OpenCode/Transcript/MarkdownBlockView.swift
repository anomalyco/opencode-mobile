import Sharing
import SwiftUI

/// One rendered Markdown block, shared by assistant replies, compaction
/// summaries, and Markdown files in the viewer.
struct MarkdownBlockView: View {
  let block: OpenCodeMarkdownBlock
  let server: OpenCodeServer
  /// Relative images and file links resolve against this folder.
  let directory: String?
  var onPreviewImage: (TranscriptImagePreview) -> Void = { _ in }
  var onOpenFile: (AgentFileReference) -> Void = { _ in }
  /// Streamed text that just arrived, which fades in.
  var arrivals: [TranscriptTextReveal.Arrival] = []
  var knownLength: Int?
  /// Text that streamed in on screen keeps its lines as it grows (`ArrivingText.holdsLines`).
  var holdsLines = false
  /// Keeps `ArrivingText.lineHold` active on a streamed prose block after a subsequent
  /// block starts while this block's tail fade is still finishing.
  var holdsLinesWhileFading = false
  var isGrowingTail = false
  /// Planned once across the message, with its shared cap and URL deduplication.
  var imageLinks: [URL] = []
  @Environment(\.imagePreviews) private var imagePreviews
  @Environment(\.transcriptLayoutTuning.linkStyle) private var linkStyle
  @Environment(\.linkPreviewStore) private var linkStore
  @Environment(\.linkPreviewRevision) private var linkRevision
  @Environment(\.linkPreviewRow) private var linkRow
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.appTheme) private var appTheme
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.displayScale) private var displayScale
  @Environment(\.quoteText) private var quoteText
  @Environment(\.sessionLinks) private var sessionLinks
  private var style: MarkdownStyle {
    MarkdownStyle(contrast: contrast, dynamicTypeSize: dynamicTypeSize)
  }

  var body: some View {
    let _ = appTheme
#if DEBUG
    let _ = Self.bodiesForTesting[block.id, default: 0] += 1
#endif
    let whole = arrivals.first { $0.offset == 0 }
    ArrivalFade(arriving: whole != nil, at: whole?.time ?? 0, duration: whole?.duration ?? TranscriptTextReveal.duration) {
      VStack(alignment: .leading, spacing: 0) {
        content
        BlockImageLinks(block: block, urls: imageLinks, onPreview: onPreviewImage)
      }
    }
      .environment(\.transcriptDragContext, TranscriptDragContext(server: server, directory: directory))
      .tint(ThemePalette.link)
      .quoteSelectionSource(for: block.kind, handler: quoteText)
  }

  private var grown: [TranscriptTextReveal.Arrival] { arrivals.filter { $0.offset > 0 } }

#if DEBUG
  /// Bodies evaluated per block ID, for tests.
  static var bodiesForTesting: [Int: Int] = [:]
#endif

  /// Image previews in the transcript; file cards on other Markdown surfaces.
  @ViewBuilder
  private func fileCards(_ files: [AgentFileReference]) -> some View {
    if imagePreviews, files.contains(where: { $0.kind == .image }) {
      AgentImageGallery(files: files, server: server, directory: directory, onPreviewImage: onPreviewImage, onOpenFile: onOpenFile)
    } else {
      AgentFileCards(files: files, server: server, directory: directory, onOpen: onOpenFile)
    }
  }

  @ViewBuilder
  private var content: some View {
    switch block.kind {
    case let .numberedItem(marker, attributed):
      listItem(marker: marker, level: 0, attributed)
    case let .listItem(marker, level, attributed):
      listItem(marker: marker, level: level, attributed)
    case let .blockquote(attributed):
      blockquote(attributed)
    case let .paragraph(attributed):
      arrivingBodyText(style.styled(attributed), foreground: style.bodyColor)
    case .divider:
      // Runs the screen's full width, like the code and table bands, with
      // the block gap on each side.
      HairlineRule()
        .padding(.horizontal, -TranscriptMetrics.contentGutter)
        .accessibilityHidden(true)
    case let .pullRequest(title, url):
      Link(destination: url) {
        HStack(spacing: 10) {
          Image(systemName: "arrow.triangle.pull").font(.subheadline.weight(.semibold)).foregroundStyle(.purple)
          Text(title).font(.subheadline.weight(.medium)).foregroundStyle(ThemePalette.text).lineLimit(1)
          Spacer()
          Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, TranscriptMetrics.standard)
        .background(ThemePalette.userBubble, in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
      }
      .buttonStyle(.plain)
      .transcriptDragSource(.url(url), cornerRadius: TranscriptMetrics.cardCornerRadius)
    case let .files(files):
      fileCards(files)
    case let .image(alt, source):
      MarkdownImage(
        source: source, alt: alt, server: server, directory: directory, onPreview: onPreviewImage, onOpenFile: onOpenFile
      )
    case let .heading(level, attributed):
      heading(level, attributed)
    case let .code(code):
      let codeLeading = style.codeLineSpacing
      MarkdownBand {
        ArrivingText(text: code.text, arrivals: grown, knownLength: knownLength, lineSpacing: codeLeading, hasSessionChips: false) {
          $0.font(TranscriptMetrics.codeFont).lineSpacing(codeLeading).foregroundStyle(ThemePalette.text)
        }
      }
      .transcriptDragSource(
        .code(source: code.source, language: code.language),
        cornerRadius: 10,
        surface: .band
      )
    case let .table(header, rows):
      MarkdownTable(header: header, rows: rows)
    case let .math(math):
      MathDisplayView(math: math)
    case let .mermaid(source), let .streamingMermaid(source):
      MermaidBlockView(
        blockID: block.id,
        source: source,
        isOpenFence: block.kind.isStreamingMermaid,
        isStreaming: isGrowingTail && block.kind.isStreamingMermaid,
        onPreview: onPreviewImage
      )
    }
  }

  /// Session IDs as their titles, then Link Icons (`PresentedMarkdownText`).
  private func present(_ styled: AttributedString, font: UIFont) -> PresentedMarkdownText {
    .make(styled, sessionLinks: sessionLinks.targets, arrivals: grown, knownLength: knownLength) { linkIcons($0, font: font) }
  }

  /// Link Icons: the text's web links with their icon slots, in the
  /// transcript only (its rows reload when an icon arrives). Nil at Today.
  private func linkIcons(_ text: AttributedString, font: UIFont) -> InlineLinkPresentation? {
    guard let linkStore,
          let decorated = PresentedMarkdownText.decorateLinks(text, style: linkStyle, isGrowing: isGrowingTail)
    else { return nil }
    // Read so an icon's arrival, which reloads the row, redraws it.
    let _ = linkRevision
    let metrics = InlineLinkIconMetrics(font: font)
    let scale = displayScale, dark = colorScheme == .dark
    return InlineLinkPresentation(
      decorated: decorated,
      renderer: InlineLinkIconRenderer(
        image: { slot in
          InlineLinkIconImages.image(InlineLinkIconImages.mark(for: slot, store: linkStore), metrics: metrics, scale: scale, dark: dark)
        },
        spacer: InlineLinkIconImages.image(.clear, metrics: metrics, scale: scale, dark: dark),
        baselineOffset: metrics.baselineOffset
      )
    )
  }

  /// The marker hangs, so wrapped lines align with the text, not under it.
  private func listItem(marker: String, level: Int, _ text: AttributedString) -> some View {
    let done = marker == OpenCodeMarkdownBlock.doneTask
    let active = marker == OpenCodeMarkdownBlock.activeTask
    let isTask = done || active || marker == OpenCodeMarkdownBlock.openTask
    let bodyFont = style.bodyFont
    let listNumberFont = style.listNumberFont
    let foreground = done ? ThemePalette.secondaryText : style.bodyColor
    let styled = style.styled(text, secondary: done)
    let markerColor = active ? ThemePalette.accent : ThemePalette.secondaryText
    return HStack(alignment: .firstTextBaseline, spacing: 10) {
      Group {
        if isTask {
          Image(systemName: done ? "checkmark.square.fill" : active ? "dot.square" : "square")
            .font(bodyFont)
            .accessibilityLabel(done ? "Done" : active ? "In progress" : "Not done")
        } else {
          Text(marker).font(marker == "•" ? bodyFont : listNumberFont)
        }
      }
      .foregroundStyle(markerColor)
      .frame(minWidth: 20, alignment: .trailing)
      arrivingBodyText(styled, foreground: foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.leading, CGFloat(level) * MarkdownStyle.listIndent)
    .textSelectionOutsideReplies().accessibilityElement(children: .combine)
  }

  private func heading(_ level: Int, _ attributed: AttributedString) -> some View {
    arrivingText(
      style.styled(attributed, inHeading: level),
      font: style.headingFont(level),
      uiFont: style.headingUIFont(level),
      mathFontSize: style.headingMathFontSize(level),
      lineSpacing: 0,
      foreground: ThemePalette.strongText
    )
  }

  private func blockquote(_ attributed: AttributedString) -> some View {
    arrivingBodyText(style.styled(attributed, tonesBody: false), foreground: ThemePalette.secondaryText)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, TranscriptMetrics.standard)
      .padding(.vertical, TranscriptMetrics.compact)
      .overlay(alignment: .leading) {
        RoundedRectangle(cornerRadius: 2).fill(ThemePalette.secondaryText.opacity(0.5)).frame(width: 3)
      }
  }

  private func arrivingBodyText(_ styled: AttributedString, foreground: Color) -> some View {
    arrivingText(
      styled,
      font: style.bodyFont,
      uiFont: style.bodyUIFont,
      mathFontSize: style.bodyMathFontSize,
      lineSpacing: style.lineSpacing,
      foreground: foreground
    )
  }

  private func arrivingText(
    _ styled: AttributedString,
    font: Font,
    uiFont: UIFont,
    mathFontSize: CGFloat,
    lineSpacing: CGFloat,
    foreground: Color
  ) -> some View {
    let shown = present(styled, font: uiFont)
    return ArrivingText(
      text: shown.text,
      arrivals: shown.arrivals,
      knownLength: shown.knownLength,
      holdsLines: holdsLines,
      holdsLinesWhileFading: holdsLinesWhileFading,
      mathFontSize: mathFontSize,
      linkFont: uiFont,
      lineSpacing: lineSpacing,
      icons: shown.links?.renderer,
      hasSessionChips: !shown.sessionIDs.isEmpty
    ) {
      $0.font(font).lineSpacing(lineSpacing).foregroundStyle(foreground)
    }
    .inlineLinkIcons(shown.links, style: linkStyle, store: linkStore, row: linkRow)
    .reportsSessionLinks(shown.sessionIDs, to: sessionLinks)
  }
}

/// Reads the Native Mermaid experiment switch only on Mermaid blocks so prose
/// blocks never open an extra `@Shared` observation, while keeping one stable
/// SwiftUI identity across `.streamingMermaid` → `.mermaid`.
private struct MermaidBlockView: View {
  let blockID: Int
  let source: String
  let isOpenFence: Bool
  let isStreaming: Bool
  let onPreview: (TranscriptImagePreview) -> Void
  @Shared(.experimental(.nativeMermaid)) private var nativeMermaidExperiment

  var body: some View {
    if ExperimentalFeature.nativeMermaid.isActive(nativeMermaidExperiment) {
      NativeMermaidCard(source: source, blockID: blockID, isStreaming: isStreaming, onPreview: onPreview)
    } else if isOpenFence {
      MermaidDiagramCard.codeBand(source: source)
    } else {
      MermaidDiagramCard(source: source, onPreview: onPreview)
    }
  }
}

/// A finished block's inputs stay the same while later text streams in, so
/// it skips its body (styling, link and chip scans, `ArrivingText`) on every
/// delta. The callbacks forward to the list and are left out; environment
/// changes (theme, Dynamic Type, link icons) still redraw it.
extension MarkdownBlockView: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.block == rhs.block
      && lhs.server == rhs.server
      && lhs.directory == rhs.directory
      && lhs.arrivals == rhs.arrivals
      && lhs.knownLength == rhs.knownLength
      && lhs.holdsLines == rhs.holdsLines
      && lhs.holdsLinesWhileFading == rhs.holdsLinesWhileFading
      && lhs.isGrowingTail == rhs.isGrowingTail
      && lhs.imageLinks == rhs.imageLinks
  }
}

/// Spacing and type for long-form Markdown (D-52, Refined Standard): headings
/// open sections with a distinct 18 pt bold H3 step, prose sits at 92% so bold
/// lead-ins pop at 100%, list items sit together, and code stands apart with
/// 3 pt line spacing.
struct MarkdownStyle {
  var contrast: ColorSchemeContrast = .standard
  var dynamicTypeSize: DynamicTypeSize = .large
  var store: TuningStore = .shared

  var bodyFont: Font {
    let size = store.value(of: TranscriptTunables.bodySize)
    return size == 17 ? .body : Self.scaledFont(size: size, relativeTo: .body, dynamicTypeSize: dynamicTypeSize)
  }

  var bodyUIFont: UIFont {
    Self.bodyUIFont(size: store.value(of: TranscriptTunables.bodySize), dynamicTypeSize: dynamicTypeSize)
  }

  static func bodyUIFont(size: CGFloat, dynamicTypeSize: DynamicTypeSize = .large) -> UIFont {
    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    if size == 17 {
      return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
    }
    let scaled = Self.scaledPointSize(size, relativeTo: .body, dynamicTypeSize: dynamicTypeSize)
    return UIFont.systemFont(ofSize: scaled, weight: .regular)
  }

  var bodyMathFontSize: CGFloat {
    InlineMath.fontSize(pointSize: bodyUIFont.pointSize)
  }

  var lineSpacing: CGFloat {
    Self.scaledMetric(store.value(of: TranscriptTunables.bodyLeading), relativeTo: .body, dynamicTypeSize: dynamicTypeSize)
  }

  var codeLineSpacing: CGFloat {
    Self.scaledMetric(store.value(of: TranscriptTunables.codeLeading), relativeTo: .subheadline, dynamicTypeSize: dynamicTypeSize)
  }

  /// Explicit sentinel (`0`) for `paragraphGap` to inherit `flowHalf * 2`. Any
  /// positive value is used directly, whether tuned live or baked into `default:`.
  nonisolated static let inheritedParagraphGap: CGFloat = 0

  static var paragraphGap: CGFloat {
    resolvedParagraphGap(
      paragraphGap: TranscriptTunables.paragraphGap.value,
      flowHalf: TranscriptMetrics.flowHalf
    )
  }

  var paragraphGap: CGFloat {
    Self.resolvedParagraphGap(
      paragraphGap: store.value(of: TranscriptTunables.paragraphGap),
      flowHalf: store.value(of: TranscriptTunables.flowHalf)
    )
  }

  nonisolated static func resolvedParagraphGap(
    paragraphGap: CGFloat?,
    flowHalf: CGFloat = TranscriptTunables.flowHalf.defaultValue
  ) -> CGFloat {
    guard let paragraphGap, paragraphGap > inheritedParagraphGap else {
      return flowHalf * 2
    }
    return paragraphGap
  }

  static let listGap: CGFloat = TranscriptMetrics.clustered
  let headingAbove: CGFloat = 24
  let headingBelow: CGFloat = TranscriptMetrics.clustered
  /// Code, tables, images, cards, and dividers stand apart from prose.
  static let blockGap: CGFloat = TranscriptMetrics.turn
  /// Each nesting level of a list steps in this far.
  static let listIndent: CGFloat = 20

  /// Prose sits at 92% primary so bold pops at 100%, returning to full
  /// primary under Increase Contrast.
  var bodyColor: Color {
    guard contrast != .increased else { return ThemePalette.strongText }
    return ThemePalette.bodyText(tone: store.value(of: TranscriptTunables.bodyTone))
  }

  var listNumberFont: Font {
    let size = store.value(of: TranscriptTunables.listNumSize)
    let base: Font = switch size {
    case 13: .footnote
    case 15: .subheadline
    case 16: .callout
    case 17: .body
    default: Self.scaledFont(size: size, relativeTo: .footnote, dynamicTypeSize: dynamicTypeSize)
    }
    return base.monospacedDigit()
  }

  private struct HeadingSpec {
    var size: CGFloat
    var standardSize: CGFloat
    var uiStyle: UIFont.TextStyle
    var swiftStyle: Font.TextStyle
    var baseFont: Font?
    var weight: DrawerFontWeight
    var usesPreferredHeadline = false
  }

  private func headingSpec(_ level: Int) -> HeadingSpec {
    switch level {
    case 1:
      return HeadingSpec(size: store.value(of: TranscriptTunables.h1Size), standardSize: 22, uiStyle: .title2, swiftStyle: .title2, baseFont: .title2, weight: .bold)
    case 2:
      return HeadingSpec(size: store.value(of: TranscriptTunables.h2Size), standardSize: 20, uiStyle: .title3, swiftStyle: .title3, baseFont: .title3, weight: .semibold)
    case 3:
      let size = store.value(of: TranscriptTunables.h3Size)
      let weight = store.value(of: TranscriptTunables.h3Weight)
      return HeadingSpec(size: size, standardSize: 17, uiStyle: .headline, swiftStyle: .headline, weight: weight, usesPreferredHeadline: size == 17 && weight == .semibold)
    default:
      return HeadingSpec(size: 17, standardSize: 17, uiStyle: .headline, swiftStyle: .headline, weight: .semibold, usesPreferredHeadline: true)
    }
  }

  func headingPointSize(_ level: Int) -> CGFloat {
    let spec = headingSpec(level)
    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    return spec.size == spec.standardSize
      ? UIFont.preferredFont(forTextStyle: spec.uiStyle, compatibleWith: traits).pointSize
      : Self.scaledPointSize(spec.size, relativeTo: spec.uiStyle, dynamicTypeSize: dynamicTypeSize)
  }

  func headingMathFontSize(_ level: Int) -> CGFloat {
    InlineMath.fontSize(pointSize: headingPointSize(level))
  }

  func headingUIFont(_ level: Int) -> UIFont {
    let spec = headingSpec(level)
    if spec.usesPreferredHeadline {
      let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
      return UIFont.preferredFont(forTextStyle: spec.uiStyle, compatibleWith: traits)
    }
    return UIFont.systemFont(ofSize: headingPointSize(level), weight: spec.weight.uiWeight)
  }

  /// Inline code inside a heading uses the heading's size, monospaced and semibold.
  func headingCodeFont(_ level: Int) -> Font {
    let spec = headingSpec(level)
    return spec.size == spec.standardSize
      ? .system(spec.swiftStyle, design: .monospaced).weight(.semibold)
      : Self.scaledFont(size: spec.size, weight: .semibold, design: .monospaced, relativeTo: spec.uiStyle, dynamicTypeSize: dynamicTypeSize)
  }

  func headingFont(_ level: Int) -> Font {
    let spec = headingSpec(level)
    if spec.usesPreferredHeadline { return .headline }
    if let base = spec.baseFont, spec.size == spec.standardSize { return base.weight(spec.weight.weight) }
    return Self.scaledFont(size: spec.size, weight: spec.weight.weight, relativeTo: spec.uiStyle, dynamicTypeSize: dynamicTypeSize)
  }

  static func scaledPointSize(
    _ size: CGFloat,
    relativeTo textStyle: UIFont.TextStyle,
    dynamicTypeSize: DynamicTypeSize = .large
  ) -> CGFloat {
    guard dynamicTypeSize != .large else { return size }
    return UIFontMetrics(forTextStyle: textStyle).scaledValue(
      for: size,
      compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    )
  }

  static func scaledMetric(
    _ value: CGFloat,
    relativeTo textStyle: UIFont.TextStyle,
    dynamicTypeSize: DynamicTypeSize = .large
  ) -> CGFloat {
    guard value != 0, dynamicTypeSize != .large else { return value }
    return UIFontMetrics(forTextStyle: textStyle).scaledValue(
      for: value,
      compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    )
  }

  static func scaledFont(
    size: CGFloat,
    weight: Font.Weight = .regular,
    design: Font.Design = .default,
    relativeTo textStyle: UIFont.TextStyle,
    dynamicTypeSize: DynamicTypeSize = .large
  ) -> Font {
    let scaled = scaledPointSize(size, relativeTo: textStyle, dynamicTypeSize: dynamicTypeSize)
    return .system(size: scaled, weight: weight, design: design)
  }

  func gap(after previous: OpenCodeMarkdownBlock.Kind?, before block: OpenCodeMarkdownBlock.Kind) -> CGFloat {
    guard let previous else { return 0 }
    if case .heading = previous { return headingBelow }
    if case .heading = block { return headingAbove }
    if Self.isListItem(previous), Self.isListItem(block) { return Self.listGap }
    if Self.standsApart(previous) || Self.standsApart(block) { return Self.blockGap }
    return paragraphGap
  }

  private static func isListItem(_ kind: OpenCodeMarkdownBlock.Kind) -> Bool {
    switch kind {
    case .numberedItem, .listItem: true
    // Bullets cached before list items had their own block.
    case let .paragraph(text): text.characters.first == "•"
    default: false
    }
  }

  private static func standsApart(_ kind: OpenCodeMarkdownBlock.Kind) -> Bool {
    switch kind {
    case .code, .table, .image, .pullRequest, .files, .divider, .math, .mermaid, .streamingMermaid: true
    default: false
    }
  }

  /// Inline code at full strength on a faint fill, instead of dimmed;
  /// `secondary` text (a done task) dims its code too. When body prose is
  /// softened (`tonesBody`, `bodyTone < 1`), bold spans stay at full primary so
  /// they stand out by contrast as well as weight; quotes and tables keep their
  /// own hierarchical colour policy (`tonesBody: false`).
  func styled(
    _ text: AttributedString,
    secondary: Bool = false,
    inHeading headingLevel: Int? = nil,
    tonesBody: Bool = true
  ) -> AttributedString {
    var text = text
    var code: [Range<AttributedString.Index>] = []
    var strong: [Range<AttributedString.Index>] = []
    for run in text.runs {
      if run.inlinePresentationIntent?.contains(.code) == true {
        code.append(run.range)
      } else if run.link == nil, run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
        strong.append(run.range)
      }
    }
    let codeFont = headingLevel.map(headingCodeFont)
    for range in code {
      if text[range].link == nil {
        text[range].foregroundColor = secondary ? ThemePalette.secondaryText : ThemePalette.strongText
      }
      text[range].backgroundColor = ThemePalette.inlineCodeFill
      if let codeFont {
        text[range].font = codeFont
      }
    }
    if tonesBody, !secondary, headingLevel == nil, contrast != .increased, store.value(of: TranscriptTunables.bodyTone) < 0.999 {
      for range in strong {
        text[range].foregroundColor = ThemePalette.strongText
      }
    }
    return text
  }
}

/// A run of blocks with the transcript's spacing between them.
struct MarkdownBlocksView: View {
  let blocks: [OpenCodeMarkdownBlock]
  let server: OpenCodeServer
  let directory: String?
  var onPreviewImage: (TranscriptImagePreview) -> Void = { _ in }
  var onOpenFile: (AgentFileReference) -> Void = { _ in }
  /// A streamed reply's item: text that arrives fades in.
  var revealItem: String?
  /// Whether the reply can still grow (its session is running). Once it
  /// can't, text that streamed in lets go of its line hold and settles.
  var isGrowing = false
  /// The reply these blocks belong to, for image previews, when they're only
  /// part of it (a Messages bubble): full screen swipes through the reply.
  var imageScope: AgentImageScope?
  /// The transcript row these blocks are, whose text the list selects as
  /// part of its reply (`TranscriptReplySelectionView`); nil elsewhere.
  var selectionItemID: String?
  @Environment(\.transcriptTextReveal) private var reveal
  @Environment(\.imagePreviews) private var imagePreviews
  @Environment(\.agentImageRowGrowth) private var imageGrowth
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var media = MarkdownMediaHeights()
  private var style: MarkdownStyle {
    MarkdownStyle(contrast: contrast, dynamicTypeSize: dynamicTypeSize)
  }

  var body: some View {
    let kinds = blocks.map(\.kind)
    let imageLinks = imagePreviews ? ImageLinkPolicy.plan(blocks, growing: isGrowing) : [:]
    let now = reveal?.now() ?? AnimationTimeScale.shared.referenceNow()
    let arrivals = revealItem.flatMap { item in
      reveal?.arrivals(item: item, blocks: blocks, now: now)
    } ?? [:]
    let _ = revealItem.map { item in if !isGrowing { reveal?.settle(item: item) } }
    MarkdownFlow(kinds: kinds, style: style) {
      ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
        let hidesWhenEmpty = MarkdownFlow.hidesWhenEmpty(block.kind)
        let blockArrivals = arrivals[block.id] ?? []
        MarkdownBlockView(
          block: block, server: server, directory: directory, onPreviewImage: onPreviewImage, onOpenFile: onOpenFile,
          arrivals: blockArrivals,
          knownLength: revealItem.flatMap { reveal?.length(item: $0, blockID: block.id) },
          holdsLines: isGrowing && index == blocks.count - 1
            && revealItem.map { reveal?.streamed(item: $0, blockID: block.id) ?? false } ?? false,
          holdsLinesWhileFading: isGrowing && blockArrivals.contains { $0.offset > 0 },
          isGrowingTail: isGrowing && index == blocks.count - 1,
          imageLinks: imageLinks[block.id] ?? []
        )
        .equatable()
        .environment(\.transcriptSelectionBlock, selectionItemID.map { TranscriptSelectionBlockScope(itemID: $0, blockID: block.id) })
        .environment(\.agentImageBlock, imagePreviews ? block.id : nil)
        .environment(\.agentImageGathering, isGrowing && index == blocks.count - 1)
        .environment(\.mediaBlockGap, hidesWhenEmpty ? media.gapAround(index, blocks: blocks, style: style) : 0)
        // Reports its own growth (from nothing too, with the gaps that brings),
        // so the text below holds still while the row eases.
        .onGeometryChange(for: CGFloat.self, of: { hidesWhenEmpty ? $0.size.height : 0 }) { height in
          guard hidesWhenEmpty,
                let delta = media.laidOut(index, height: height, blocks: blocks, style: style, scope: scope) else { return }
          imageGrowth?.add(block: block.id, delta: delta)
        }
        .layoutValue(key: MarkdownFlow.BlockIndex.self, value: index)
        // Only with Image Previews, whose rows can grow at an image.
        .modifier(AgentImageGrowthHoldModifier(
          lift: imageGrowth?.lift(before: block.id) ?? 0,
          cut: imageGrowth?.cut(in: [block.id]) ?? 0,
          applies: imagePreviews,
          clips: Self.holdsImages(block, imageLinks: imageLinks[block.id] ?? []),
          // At the row's end, the row's own soft edge is the gallery's.
          softEdge: index < blocks.count - 1
        ))
      }
    }
    .environment(\.agentImageSiblings, imagePreviews ? imageScope?.siblings ?? Self.namedImages(in: blocks) : [])
    .environment(\.agentImageOccurrence, scope)
  }

  /// Whose blocks these are: a cell used again shows another reply's.
  private var scope: String { imageScope?.occurrence ?? revealItem ?? "blocks" }

  /// Whether `blocks` may come to nothing at all: every one is media, which
  /// takes no room until it's known to be there. Their height says whether they
  /// have (zero while nothing shows).
  static func mayBeEmpty(_ blocks: [OpenCodeMarkdownBlock]) -> Bool {
    blocks.allSatisfy { MarkdownFlow.hidesWhenEmpty($0.kind) }
  }

  /// The images the blocks name, in reading order.
  static func namedImages(in blocks: [OpenCodeMarkdownBlock]) -> [AgentFileReference] {
    blocks.flatMap { block -> [AgentFileReference] in
      switch block.kind {
      case let .files(files): files.filter { $0.kind == .image }
      case let .image(_, source): OpenCodeMarkdownBlock.imageFile(source).map { [$0] } ?? []
      default: []
      }
    }
  }
}

/// Blocks one under another, with the gaps `MarkdownStyle` puts between them.
/// Media that shows nothing (not known to be there yet, or gone) stays mounted
/// at no height, so it can still appear, and leaves no gap: the blocks around
/// it stand as if it weren't there. The gaps follow from the heights in the
/// same pass, so neither is ever seen without the other.
nonisolated struct MarkdownFlow: Layout {
  struct BlockIndex: LayoutValueKey { static let defaultValue: Int? = nil }

  private struct Block {
    var hidesWhenEmpty: Bool
    /// The gap above it under media that shows, and under the last block
    /// before it that isn't media. (All media stands apart alike.)
    var belowMedia: CGFloat
    var belowText: CGFloat
  }

  private let blocks: [Block]

  @MainActor
  init(kinds: [OpenCodeMarkdownBlock.Kind], style: MarkdownStyle) {
    var text: OpenCodeMarkdownBlock.Kind?
    blocks = kinds.map { kind in
      let hides = Self.hidesWhenEmpty(kind)
      defer { if !hides { text = kind } }
      return Block(
        hidesWhenEmpty: hides, belowMedia: style.gap(after: .files([]), before: kind),
        belowText: style.gap(after: text, before: kind)
      )
    }
  }

  /// Blocks that take no room while they have nothing to show.
  static func hidesWhenEmpty(_ kind: OpenCodeMarkdownBlock.Kind) -> Bool {
    switch kind {
    case .image, .files: true
    default: false
    }
  }

  static func isEmpty(_ kind: OpenCodeMarkdownBlock.Kind, height: CGFloat) -> Bool {
    hidesWhenEmpty(kind) && height < 0.5
  }

  /// Where each block of these heights starts, and how tall they stand.
  func arrange(_ heights: [CGFloat]) -> (tops: [CGFloat], height: CGFloat) {
    var tops: [CGFloat] = []
    var y: CGFloat = 0
    var isBelowMedia = false
    for (block, height) in zip(blocks, heights) {
      if block.hidesWhenEmpty, height < 0.5 {
        tops.append(y)
        continue
      }
      y += isBelowMedia ? block.belowMedia : block.belowText
      tops.append(y)
      y += height
      isBelowMedia = block.hidesWhenEmpty
    }
    return (tops, y)
  }

  private func sizes(_ subviews: Subviews, proposal: ProposedViewSize) -> [CGSize] {
    var sizes = [CGSize](repeating: .zero, count: blocks.count)
    for (order, subview) in subviews.enumerated() {
      let index = subview[BlockIndex.self] ?? order
      if sizes.indices.contains(index) { sizes[index] = subview.sizeThatFits(.init(width: proposal.width, height: nil)) }
    }
    return sizes
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = sizes(subviews, proposal: proposal)
    return CGSize(width: sizes.map(\.width).max() ?? 0, height: arrange(sizes.map(\.height)).height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let tops = arrange(sizes(subviews, proposal: proposal).map(\.height)).tops
    for (order, subview) in subviews.enumerated() {
      let index = subview[BlockIndex.self] ?? order
      subview.place(
        at: CGPoint(x: bounds.minX, y: bounds.minY + (tops.indices.contains(index) ? tops[index] : 0)),
        proposal: .init(width: proposal.width, height: nil)
      )
    }
  }
}

/// How tall a reply's media stands, block by block, to say what each change
/// adds to the row, gaps included. Held in `@State`, never observed.
final class MarkdownMediaHeights {
  private var scope: String?
  private var heights: [Int: CGFloat] = [:]
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  private func isEmpty(_ block: OpenCodeMarkdownBlock) -> Bool {
    MarkdownFlow.isEmpty(block.kind, height: heights[block.id] ?? 0)
  }

  /// How much more the blocks around this one stand apart with it between
  /// them than without.
  func gapAround(_ index: Int, blocks: [OpenCodeMarkdownBlock], style: MarkdownStyle) -> CGFloat {
    let kind = blocks[index].kind
    let before = blocks[..<index].last { !isEmpty($0) }?.kind
    let after = blocks[(index + 1)...].first { !isEmpty($0) }?.kind
    let above = style.gap(after: before, before: kind)
    guard let after else { return above }
    return above + style.gap(after: kind, before: after) - style.gap(after: before, before: after)
  }

  /// What the block's new height adds to the row; nil for its first one,
  /// which the row was measured with.
  func laidOut(
    _ index: Int, height: CGFloat, blocks: [OpenCodeMarkdownBlock], style: MarkdownStyle, scope: String
  ) -> CGFloat? {
    if self.scope != scope {
      self.scope = scope
      heights = [:]
    }
    guard blocks.indices.contains(index) else { return nil }
    let id = blocks[index].id
    guard let old = heights.updateValue(height, forKey: id), abs(height - old) > 0.5 else { return nil }
    let wasEmpty = old < 0.5, isEmpty = height < 0.5
    guard wasEmpty != isEmpty else { return height - old }
    let around = gapAround(index, blocks: blocks, style: style)
    return height - old + (isEmpty ? -around : around)
  }
}

/// A whole reply's images, for blocks shown in parts (Messages bubbles).
struct AgentImageScope {
  var occurrence: String
  var siblings: [AgentFileReference]
}

/// While a row grows at its images (`AgentImageRowGrowth`), a block below an
/// image is drawn up by what the images above it still have to grow and an
/// image's block is cut off by its own, so everything below an image holds
/// still on screen while the row's edge eases, as the rows below do. The cut
/// is the transcript's soft edge (`TranscriptHostingCell`'s growth mask: a
/// linear fade `growthSoftEdge` deep, no deeper than what's revealed or still
/// to come, so a pixel only ever brightens), and the tiles emerge through
/// it. A block at the row's end has the row's own edge at the same line, so
/// its cut is hard there. Drawing only: the layout is already final.
struct AgentImageGrowthHoldModifier: ViewModifier {
  let lift: CGFloat
  let cut: CGFloat
  let applies: Bool
  /// Only a block with images is cut; text is only ever drawn up.
  let clips: Bool
  var softEdge = true
  @Shared(.experimental(.mediaCarousel)) private var mediaCarouselExperiment

  func body(content: Content) -> some View {
    if applies, clips {
      let spillsLeading = ExperimentalFeature.mediaCarousel.isActive(mediaCarouselExperiment)
      content
        .mask {
          GeometryReader { proxy in
            AgentImageGrowthEdge(
              height: proxy.size.height,
              cut: cut,
              fade: softEdge ? TranscriptTunables.growthSoftEdge.value : 0,
              spillsLeading: spillsLeading
            )
          }
        }
        .offset(y: -lift)
    } else if applies {
      content.offset(y: -lift)
    } else {
      content
    }
  }
}

/// Opaque down to the fade, clear from `cut` points above the bottom; all
/// opaque with no cut. Spills generously sideways and above, so a shadow or
/// stroke past the block's frame isn't cut.
nonisolated struct AgentImageGrowthEdge: View {
  let height: CGFloat
  let cut: CGFloat
  let fade: CGFloat
  var spillsLeading = false

  /// The fade's depth: no deeper than what's shown or still to come.
  static func depth(height: CGFloat, cut: CGFloat, fade: CGFloat) -> CGFloat {
    guard cut > 0.5 else { return 0 }
    return max(0, min(fade, cut, height - cut))
  }

  var body: some View {
    let far: CGFloat = 4000
    let bottom = cut > 0.5 ? max(0, height - cut) : height + far
    let depth = Self.depth(height: height, cut: cut, fade: fade)
    VStack(spacing: 0) {
      Rectangle().frame(height: far + max(0, bottom - depth))
      LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
        .frame(height: depth)
      Spacer(minLength: 0)
    }
    .frame(width: 10_000, height: far + height + far, alignment: .top)
    .offset(x: spillsLeading ? -far : 0, y: -far)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: spillsLeading ? .topLeading : .top)
  }
}
