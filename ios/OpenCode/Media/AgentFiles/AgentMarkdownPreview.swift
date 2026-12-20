import SwiftUI

extension OpenCodeMarkdownBlock {
  /// Per-parse, never shared with the streaming parser. Preflights total
  /// bytes, lines, single-line length, and backtick density in one
  /// zero-allocation UTF-8 pass, then enforces exact table column and cell caps
  /// inside the parser right after `splitTableCells` and before inline cell
  /// attribution so non-table pipes in prose, regexes, and code fences never
  /// trigger false fallbacks and ragged/Unicode tables cannot bypass the cap.
  nonisolated final class FilePreviewBudget {
    static let maxBlockBytes = 16 * 1024
    static let maxTableColumns = 32
    static let maxTableCells = 12_288

    private(set) var exceeded = false
    private var tableCells = 0

    init?(_ source: String) {
      guard source.utf8.count <= 768 * 1024 else { return nil }
      var lines = 1, lineBytes = 0, ticks = 0
      var prev2: UInt8 = 0, prev1: UInt8 = 0
      for byte in source.utf8 {
        if byte == 10 {
          lines += 1
          guard lines <= 4_096, !Task.isCancelled else { return nil }
          lineBytes = 0
          prev2 = 0
          prev1 = 0
          continue
        }
        lineBytes += 1
        guard lineBytes <= Self.maxBlockBytes else { return nil }
        // Count both ASCII backtick (0x60) and U+1FEF GREEK VARIA (0xE1 0xBF 0xAF),
        // which is canonically equivalent to "`" in Swift String.
        if byte == 96 || (prev2 == 0xE1 && prev1 == 0xBF && byte == 0xAF) {
          ticks += 1
          guard ticks <= 12_288 else { return nil }
        }
        prev2 = prev1
        prev1 = byte
      }
    }

    /// Only the parser knows where a multiline paragraph, quote, formula or
    /// fence ends. Check it before inline parsing, highlighting or warming.
    func allowsBlock(_ text: String) -> Bool {
      if text.utf8.count > Self.maxBlockBytes { exceeded = true }
      return !exceeded
    }

    /// Enforced per parsed GFM table row (header and every body row) right
    /// after `splitTableCells` and before any cell's inline Markdown runs.
    func allowsTableRow(columnCount: Int) -> Bool {
      guard columnCount <= Self.maxTableColumns else {
        exceeded = true
        return false
      }
      tableCells += columnCount
      if tableCells > Self.maxTableCells {
        exceeded = true
        return false
      }
      return true
    }
  }
}

/// Immutable per download. Reducer comparisons never walk the text or thousands of cells.
nonisolated final class AgentMarkdownDocument: Equatable, Sendable {
  let blocks: [OpenCodeMarkdownBlock]
  let tables: [Int: Table]
  let items: [Item]

  struct Item: Sendable {
    let blockIndex: Int
    /// Header is row zero. Non-tables have no range.
    let rows: Range<Int>?
  }

  static func == (lhs: AgentMarkdownDocument, rhs: AgentMarkdownDocument) -> Bool { lhs === rhs }

  init?(source: String) {
    // The transcript's shared inline cache is for repeated streaming prefixes.
    // A one-shot report would evict them, and must be interruptible between rows.
    guard let budget = OpenCodeMarkdownBlock.FilePreviewBudget(source) else { return nil }
    let parsed = OpenCodeMarkdownBlock.blocks(
      from: source, inlineCache: nil, filePreview: budget, isCancelled: { Task.isCancelled }
    )
    guard !Task.isCancelled, !budget.exceeded else { return nil }
    var blocks: [OpenCodeMarkdownBlock] = []
    for block in parsed {
      guard !Task.isCancelled else { return nil }
      switch block.kind {
      case let .files(files):
        // The shared card strip is eager. Give each small group its own lazy item.
        for start in stride(from: 0, to: files.count, by: 4) {
          blocks.append(.init(id: blocks.count, kind: .files(Array(files[start...].prefix(4)))))
        }
      case let .image(alt, source) where URL(string: source).map(OpenCodePairingLink.shouldHandleOpenURL) == true:
        // MarkdownImage loads on mount, without going through openURL.
        blocks.append(.init(id: blocks.count, kind: .paragraph(AttributedString(alt.isEmpty ? "Image" : alt))))
      default:
        blocks.append(.init(id: blocks.count, kind: block.kind))
      }
    }
    self.blocks = blocks
    var tables: [Int: Table] = [:]
    var items: [Item] = []
    for (index, block) in blocks.enumerated() {
      guard !Task.isCancelled else { return nil }
      if case let .table(header, rows) = block.kind {
        guard let table = Table(header: header, rows: rows) else { return nil }
        tables[block.id] = table
        let count = rows.count + 1
        for start in stride(from: 0, to: count, by: 4) {
          items.append(Item(blockIndex: index, rows: start..<min(start + 4, count)))
        }
      } else {
        items.append(Item(blockIndex: index, rows: nil))
      }
    }
    self.tables = tables
    self.items = items
  }

  struct Table: Sendable {
    let header: [AttributedString]
    let rows: [[AttributedString]]
    private let lengths: [Int]

    init?(header: [AttributedString], rows: [[AttributedString]]) {
      self.header = header
      self.rows = rows
      // Estimate a readable measure once, not Text layout for every cell.
      // Count only up to the largest useful width, including ragged final rows.
      var lengths: [Int] = []
      for index in 0...rows.count {
        guard !Task.isCancelled else { return nil }
        let row = index == 0 ? header : rows[index - 1]
        guard row.count <= OpenCodeMarkdownBlock.FilePreviewBudget.maxTableColumns else { return nil }
        for (column, cell) in row.enumerated() {
          if column == lengths.count { lengths.append(0) }
          if lengths[column] < 50 {
            lengths[column] = max(lengths[column], cell.characters.prefix(50).count)
          }
        }
      }
      self.lengths = lengths
    }

    func widths(available: CGFloat, scale: CGFloat) -> [CGFloat] {
      let cap = min(440, max(220, available * 0.52))
      return lengths.map { (min(cap, max(56, CGFloat($0) * 9 + 8)) * scale).rounded(.up) }
    }
  }

  enum Link: Equatable {
    case file(AgentFileReference), external, discard

    init(_ url: URL) {
      if OpenCodePairingLink.shouldHandleOpenURL(url) {
        self = .discard
      } else if let file = AgentFileReference(linkURL: url), url.host == "open" {
        self = .file(file)
      } else if let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                url.host?.isEmpty == false, url.user == nil, url.password == nil {
        self = .external
      } else if url.scheme?.lowercased() == "mailto" {
        self = .external
      } else {
        self = .discard
      }
    }
  }
}

struct AgentMarkdownPreview: View {
  let document: AgentMarkdownDocument
  let server: OpenCodeServer
  let directory: String?
  let open: (AgentFileReference) -> Void
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var scrolling = TableScrollGroups()
  @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1

  private var style: MarkdownStyle {
    MarkdownStyle(contrast: contrast, dynamicTypeSize: dynamicTypeSize)
  }

  var body: some View {
    GeometryReader { proxy in
      let available = max(0, proxy.size.width - 2 * TranscriptMetrics.contentGutter)
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(document.items.indices, id: \.self) { itemIndex in
            let item = document.items[itemIndex]
            let index = item.blockIndex
            let block = document.blocks[index]
            let previous = index > 0 ? document.blocks[index - 1].kind : nil
            VStack(alignment: .leading, spacing: 0) {
              if let rows = item.rows, let table = document.tables[block.id] {
                AgentMarkdownTable(
                  table: table, rows: rows, widths: table.widths(available: available, scale: scale),
                  style: style, group: scrolling.group(block.id)
                )
              } else {
                MarkdownBlockView(block: block, server: server, directory: directory, onOpenFile: open)
                  .equatable()
                  .frame(maxWidth: 720, alignment: .leading)
              }
            }
            .padding(.top, (item.rows?.lowerBound ?? 0) > 0 ? 0 : style.gap(after: previous, before: block.kind))
          }
        }
        .padding(.horizontal, TranscriptMetrics.contentGutter)
        .padding(.vertical, TranscriptMetrics.turn)
      }
      .overlay {
        if document.blocks.isEmpty {
          ContentUnavailableView("Empty Document", systemImage: "doc")
        }
      }
      .environment(\.openURL, OpenURLAction { url in
        switch AgentMarkdownDocument.Link(url) {
        case let .file(file):
          open(file)
          return .handled
        case .external: return .systemAction
        case .discard: return .discarded
        }
      })
      .accessibilityIdentifier("agent-file-markdown")
    }
  }
}

/// A bounded slice, directly under the document's vertical LazyVStack.
/// Nesting another LazyVStack inside a horizontal scroll measures *all* its
/// rows on iOS. Fixed shared column widths let each slice self-size instead.
private struct AgentMarkdownTable: View {
  let table: AgentMarkdownDocument.Table
  let rows: Range<Int>
  let widths: [CGFloat]
  let style: MarkdownStyle
  let group: AgentTableScrollGroup
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    VStack(spacing: 0) {
      if rows.lowerBound == 0 { HairlineRule() }
      ScrollView(.horizontal) {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(rows, id: \.self) { index in
            if index != 0 { HairlineRule() }
            row(index == 0 ? table.header : table.rows[index - 1], header: index == 0)
              .padding(.vertical, TranscriptMetrics.bubbleVertical)
          }
        }
        .frame(width: widths.reduce(0, +) + TranscriptMetrics.turn * CGFloat(max(0, widths.count - 1)), alignment: .leading)
        .padding(.horizontal, TranscriptMetrics.contentGutter)
        .background { TableScrollMember(group: group) }
      }
      .scrollIndicators(.hidden)
      .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
      .horizontalOverflowFade(width: reduceTransparency || style.contrast == .increased ? 0 : 32)
      .background(TranscriptBandStyle.fill(scheme))
      if rows.upperBound == table.rows.count + 1 { HairlineRule() }
    }
    .padding(.horizontal, -TranscriptMetrics.contentGutter)
    .tint(ThemePalette.link)
  }

  private func row(_ cells: [AttributedString], header: Bool) -> some View {
    HStack(alignment: .top, spacing: TranscriptMetrics.turn) {
      ForEach(cells.indices, id: \.self) { column in
        let cell = cells[column]
        let text = style.styled(cell, tonesBody: false)
        Group {
          if InlineMath.contains(cell) {
            InlineMath.text(text, fontSize: InlineMath.fontSize(.subheadline, style.dynamicTypeSize))
              .accessibilityLabel(InlineMath.spoken(cell))
          } else {
            Text(text)
          }
        }
        .font(MarkdownTable.cellFont(isHeader: header))
        .foregroundStyle(header && style.contrast != .increased ? ThemePalette.secondaryText : ThemePalette.text)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: widths[column], alignment: .leading)
        .textSelection(.enabled)
        .accessibilityAddTraits(header ? .isHeader : [])
      }
    }
  }
}

/// One group per table. Only mounted bands participate, and the offset
/// survives scrolling every band offscreen. Keep motion entirely in UIKit.
@MainActor
private final class AgentTableScrollGroup {
  private let views = NSHashTable<UIScrollView>.weakObjects()
  private var offset: CGFloat = 0
  private var applying = false

  func attach(_ view: UIScrollView) {
    views.add(view)
    restore(view)
  }

  func detach(_ view: UIScrollView) {
    views.remove(view)
  }

  func restore(_ view: UIScrollView) {
    guard !applying, view.contentSize.width > 0, view.bounds.width > 0 else { return }
    let x = min(offset, max(0, view.contentSize.width - view.bounds.width))
    guard x != view.contentOffset.x else { return }
    applying = true
    view.contentOffset.x = x
    applying = false
  }

  func moved(_ view: UIScrollView) {
    guard !applying, view.contentSize.width > 0, view.bounds.width > 0 else { return }
    applying = true
    offset = view.contentOffset.x
    for peer in views.allObjects where peer !== view && peer.contentOffset.x != offset {
      peer.contentOffset.x = offset
    }
    applying = false
  }
}

private final class TableScrollGroups {
  private var groups: [Int: AgentTableScrollGroup] = [:]

  func group(_ id: Int) -> AgentTableScrollGroup {
    if let group = groups[id] { return group }
    let group = AgentTableScrollGroup()
    groups[id] = group
    return group
  }
}

/// Observe the native horizontal scroller without replacing SwiftUI's
/// delegate or adding another recognizer over links and text selection.
private struct TableScrollMember: UIViewRepresentable {
  let group: AgentTableScrollGroup

  func makeUIView(context: Context) -> Marker {
    let view = Marker()
    view.isUserInteractionEnabled = false
    return view
  }

  func updateUIView(_ view: Marker, context: Context) {
    if view.group !== group { view.connect(group) }
  }

  final class Marker: UIView {
    var group: AgentTableScrollGroup?
    private weak var scroll: UIScrollView?
    private var offsetObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      connect(group)
    }

    func connect(_ group: AgentTableScrollGroup?) {
      if let scroll { self.group?.detach(scroll) }
      offsetObservation?.invalidate()
      sizeObservation?.invalidate()
      self.group = group
      guard window != nil, let group else { return }
      var parent = superview
      while let view = parent, !(view is UIScrollView) { parent = view.superview }
      guard let scroll = parent as? UIScrollView else { return }
      self.scroll = scroll
      group.attach(scroll)
      offsetObservation = scroll.observe(\.contentOffset) { view, _ in
        MainActor.assumeIsolated { group.moved(view) }
      }
      sizeObservation = scroll.observe(\.contentSize) { view, _ in
        MainActor.assumeIsolated { group.restore(view) }
      }
    }
  }
}
