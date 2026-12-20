import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct AgentMarkdownPreviewTests {
  private let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")

  private func load(_ source: String, as reference: AgentFileReference) async throws -> ViewerFile.Content {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data(source.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let result = await ViewerFile.loadTextContent(at: url, fileName: reference.name, focusLine: reference.line)
    return try #require(result)
  }

  @Test(arguments: ["notes.md", "notes.MD", "notes.MarkDoWn", "notes.markdown", "notes.md#L42", "notes.MARKDOWN:42"])
  func toggleKeepsOriginalSourceAndLine(_ path: String) async throws {
    let reference = try #require(AgentFileReference.fromLink(path))
    let anchored = path.hasSuffix("42")
    #expect(reference.line == (anchored ? 42 : nil))
    let text = (1...50).map { "## Check \($0)" }.joined(separator: "\r\n")
    let content = try await load(text, as: reference)
    guard case let .markdown(preview, source) = content else {
      Issue.record("Expected switchable Markdown")
      return
    }
    #expect(preview.blocks.count == 50)
    #expect(source.focusLine == reference.line)
    #expect(String(source.lines[41].characters) == "## Check 42")

    let page = TranscriptImagePreview(file: reference, server: server, directory: "/fixtures")
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: page)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }
    let ready = ViewerFile.Phase.ready(content, localURL: nil)
    await store.send(.fileUpdated(page.id, ready, export: false)) { $0.selectedPage?.phase = ready }
    #expect(store.state.selectedPage?.showsSource == anchored)
    await store.send(.toggleSource) { $0.selectedPage?.showsSource = !anchored }
    #expect(store.state.selectedPage?.phase == ready)
    let refreshed = try await load(text + "\n## Updated", as: reference)
    let update = ViewerFile.Phase.ready(refreshed, localURL: nil)
    await store.send(.fileUpdated(page.id, update, export: false)) { $0.selectedPage?.phase = update }
    #expect(store.state.selectedPage?.showsSource == !anchored)
    await store.send(.toggleSource) { $0.selectedPage?.showsSource = anchored }
    #expect(store.state.selectedPage?.phase == update)
  }

  @Test(arguments: ["sample.swift", "sample.txt", "sample.diff", "sample.patch"])
  func plainFilesHaveOnlySource(_ path: String) async throws {
    let file = AgentFileReference(path: path)
    let content = try await load("# Plain", as: file)
    guard case .text = content else { Issue.record("Expected source"); return }
    var page = TranscriptImagePreview.Page(file: file, directory: nil)
    page.phase = .ready(content, localURL: nil)
    #expect(page.showsSource)
    let preview = TranscriptImagePreview(id: page.id, pages: [page], server: server)
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) { FullscreenViewerFeature() }
    await store.send(.toggleSource)
  }

  @Test func richBlocksAndLinkPolicy() throws {
    let markdown = """
    # Service health

    - Readiness

    > Healthy

    ```swift
    let ready = true
    ```

    [Details](checks.md#L42) and [status](https://status.example.org)
    """
    let document = try #require(AgentMarkdownDocument(source: markdown))
    try #require(document.blocks.count == 5)
    guard case .heading(level: 1, _) = document.blocks[0].kind,
          case .listItem = document.blocks[1].kind,
          case .blockquote = document.blocks[2].kind,
          case let .code(code) = document.blocks[3].kind,
          case let .paragraph(text) = document.blocks[4].kind else {
      Issue.record("Expected native Markdown blocks")
      return
    }
    #expect(code.source == "let ready = true")
    let destinations = text.runs.compactMap(\.link).map(AgentMarkdownDocument.Link.init)
    #expect(destinations == [.file(AgentFileReference(path: "checks.md", line: 42)), .external])
    for path in ["javascript:alert(1)", "data:text/plain,test", "itms-services:install", "https://user@example.org", "file:///unknown", "opencode-file://open"] {
      let url = try #require(URL(string: path))
      #expect(AgentMarkdownDocument.Link(url) == .discard)
    }
  }

  @Test func emptyMalformedAndRaggedDocuments() throws {
    let empty = try #require(AgentMarkdownDocument(source: "  \n"))
    #expect(empty.blocks.isEmpty)
    let unfinished = try #require(AgentMarkdownDocument(source: "```swift\nlet status = 1"))
    guard case .code = unfinished.blocks.first?.kind else { Issue.record("Lost unfinished fence"); return }
    let document = try #require(AgentMarkdownDocument(source: "| A | B |\n|---|---|\n| a |\n| b | c | additional |"))
    let table = try #require(document.tables[0])
    #expect(table.rows.map(\.count) == [1, 3])
    #expect(table.widths(available: 320, scale: 1).count == 3)
  }

  @Test(arguments: [
    "https://example.org/auth/connect/abc", "http://example.org/auth/connect",
    "https://example.org/auth/connect/bad!code?x=1", "https://opencode.ai/pair#invalid",
  ])
  func pairingDestinationsCannotOpenOrMountImages(_ destination: String) throws {
    let document = try #require(AgentMarkdownDocument(source: """
    [Connect](\(destination))

    ![Pairing](\(destination))

    ![Chart](https://example.org/chart.png)
    """))
    try #require(document.blocks.count == 3)
    guard case let .paragraph(link) = document.blocks[0].kind,
          case let .paragraph(alt) = document.blocks[1].kind,
          case .image = document.blocks[2].kind else {
      Issue.record("Only the regular image should mount")
      return
    }
    #expect(link.runs.compactMap(\.link).map(AgentMarkdownDocument.Link.init) == [.discard])
    #expect(String(alt.characters) == "Pairing")
    #expect(alt.runs.allSatisfy { $0.link == nil })
  }

  @Test func optionalPipesRequireMatchingDelimiters() throws {
    let header = #"Service \| alias | `Status | health`"#
    let valid = try #require(AgentMarkdownDocument(source: "\(header)\n| :--- | ---: |\na | b\n| c | d"))
    #expect(valid.tables[0]?.rows.map(\.count) == [2, 2])
    for delimiter in ["--- | --- | ---", "--- | :", "--- | --:--", "--- | - -"] {
      let invalid = try #require(AgentMarkdownDocument(source: "\(header)\n\(delimiter)\na | b"))
      #expect(invalid.tables.isEmpty)
    }
    let transcript = OpenCodeMarkdownBlock.blocks(from: "Service | Status\n--- | ---\na | b")
    guard case .paragraph = transcript.first?.kind else { Issue.record("Changed streaming grammar"); return }
  }

  @Test func derivedCardStripsAreBoundedWithoutLosingLinks() throws {
    let paths = (1...301).map { "check-\($0).pdf" }
    let rows = paths.map { "OK | [Check](\($0))" }.joined(separator: "\n")
    let document = try #require(AgentMarkdownDocument(source: "Status | PDF\n--- | ---\n" + rows))
    let strips = document.blocks.compactMap { block -> [AgentFileReference]? in
      if case let .files(files) = block.kind { return files }
      return nil
    }
    #expect(strips.allSatisfy { $0.count <= 4 })
    #expect(strips.flatMap { $0.map(\.path) } == paths)
  }

  @Test func unwrappedLongParagraphsAndCodeSpanPipesRenderInPreview() async throws {
    // A 5.5 KiB unwrapped Markdown paragraph (over AgentTextDocument.maxParagraphBytes
    // but well within FilePreviewBudget.maxBlockBytes) renders in Preview.
    let longParagraph = String(
      repeating: "Review [audit report](audit/report.md) and `check --strict` carefully. ",
      count: 85
    )
    #expect(longParagraph.utf8.count > AgentTextDocument.maxParagraphBytes)
    #expect(longParagraph.utf8.count < OpenCodeMarkdownBlock.FilePreviewBudget.maxBlockBytes)

    // Inline regexes and fenced code pipelines with 32+ pipes do not trip the
    // table column cap because pipes inside closed backtick spans and fences are code.
    let regexAlternation = (1...36).map { "mod\($0)" }.joined(separator: "|")
    let fencedPipes = (1...40).map { "stage_\($0)" }.joined(separator: " | ")
    let source = """
    # Launch Checklist

    \(longParagraph)

    - Denylist: `^std\\.(\(regexAlternation))\\.` and `(\(regexAlternation))`

    ```sh
    \(fencedPipes)
    ```
    """
    let content = try await load(source, as: AgentFileReference(path: "checklist.md"))
    guard case let .markdown(document, fallbackSource) = content else {
      Issue.record("Expected Markdown preview for unwrapped prose and code-span pipes")
      return
    }
    #expect(document.blocks.count >= 4)
    #expect(document.tables.isEmpty)
    #expect(fallbackSource.usesLazyTextView)

    // A 32-column GFM table with outer pipes (33 pipe characters) fits within maxTableColumns.
    let header32 = "| " + (1...32).map { "c\($0)" }.joined(separator: " | ") + " |"
    let sep32 = "| " + (1...32).map { _ in "---" }.joined(separator: " | ") + " |"
    let row32 = "| " + (1...32).map { "v\($0)" }.joined(separator: " | ") + " |"
    let table32 = try #require(AgentMarkdownDocument(source: "\(header32)\n\(sep32)\n\(row32)"))
    #expect(table32.tables[0]?.header.count == 32)
  }

  @Test func complexFilesFallBackToCompleteSource() async throws {
    let paragraph = String(repeating: String(repeating: "x", count: 512) + "\n", count: 40)
    let denseRow = String(repeating: "a|", count: 16) + "\n"
    let wide = String(repeating: "| x ", count: 80)
    let wide33 = (1...33).map { "c\($0)" }.joined(separator: " | ")
    let raggedWide = "| " + String(repeating: "a | ", count: 40)
    for body in [
      paragraph, "```swift\n\(paragraph)```", String(repeating: "> \(paragraph.prefix(512))\n", count: 40),
      "A|B\n---|---\n" + String(repeating: "a|b\n", count: 5_000),
      denseRow + denseRow.replacingOccurrences(of: "a", with: "---") + String(repeating: denseRow, count: 900),
      wide + "\n" + wide.replacingOccurrences(of: "x", with: "---"),
      "| " + wide33 + " |\n| " + (1...33).map { _ in "---" }.joined(separator: " | ") + " |",
      wide33 + "\n" + (1...33).map { _ in "---" }.joined(separator: " | "),
      // Combining accent / U+1FEF / escaped backtick / inline-math backtick cannot bypass table row caps.
      "```\u{301}\n" + wide + "\n" + wide.replacingOccurrences(of: "x", with: "---"),
      "\u{1FEF}\u{1FEF}\u{1FEF}\n```\n" + wide + "\n" + wide.replacingOccurrences(of: "x", with: "---"),
      "A | B\n--- | ---\n\\` " + raggedWide + "`",
      "A | B\n--- | ---\n$x`$ " + raggedWide + "`",
      String(repeating: String(repeating: "\u{1FEF}", count: 200) + "\n", count: 62),
    ] {
      let source = body + "\n\nEnd"
      let content = try await load(source, as: AgentFileReference(path: "dense.md", line: 2))
      guard case let .text(document) = content else { Issue.record("Expected Source fallback"); continue }
      #expect(document.focusLine == 2)
      #expect(document.lines.map { String($0.characters) }.joined(separator: "\n") == source)
    }

    let oversizedLine = String(repeating: "x", count: OpenCodeMarkdownBlock.FilePreviewBudget.maxBlockBytes + 1) + "\nEnd"
    let oversizedContent = try await load(oversizedLine, as: AgentFileReference(path: "dense.md", line: 2))
    guard case let .text(oversizedDoc) = oversizedContent else {
      Issue.record("Expected Source fallback for >16 KiB single line")
      return
    }
    #expect(oversizedDoc.focusLine == 2)
    #expect(oversizedDoc.usesLazyTextView)
  }

  /// Sample this operation, since the process high-water mark also includes
  /// every earlier suite and can hide even a large temporary allocation.
  nonisolated private final class PeakFootprint {
    private let initial = LabMarks.physicalFootprintKB()
    private let peak = LockIsolated(0)
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

    init() {
      timer.setEventHandler { [peak] in
        let current = LabMarks.physicalFootprintKB()
        peak.withValue { $0 = max($0, current) }
      }
      timer.schedule(deadline: .now(), repeating: .milliseconds(2))
      timer.resume()
    }

    func growthKB() -> Int {
      timer.cancel()
      return max(peak.value, LabMarks.physicalFootprintKB()) - initial
    }

    deinit { timer.cancel() }
  }

  @Test func multiMillionCellFileStaysInLazySource() async throws {
    let source = "|A|B|\n|---|---|\n" + String(repeating: "|a|b|\n", count: 1_400_000) + "End"
    let memory = PeakFootprint()
    let content = try await load(source, as: AgentFileReference(path: "dense.md"))
    let growth = memory.growthKB()
    print("Markdown dense source: \(source.utf8.count) bytes, peak footprint growth \(growth) KB")
    #expect(growth < 64 * 1024)
    guard case let .text(document) = content else { Issue.record("Expected lazy Source"); return }
    #expect(document.usesLazyTextView)
    #expect(document.text == source)
  }

  private static func report(outerPipes: Bool = true) -> String {
    let header = "# Service health\n\n| Service | Status | Latency | Details | Region |\n|---|---|---|---|---|\n"
    let notes = String(repeating: "All endpoint checks passed within budget. ", count: 11)
    let rows = (1...637).map { "| service-\($0) | **OK** | \($0) ms | \(notes) | region-\($0) |" }
    let report = header + rows.joined(separator: "\n") + "\n\n## End of report"
    return outerPipes ? report : report.replacingOccurrences(of: "\n|", with: "\n").replacingOccurrences(of: "|\n", with: "\n")
  }

  @Test func cancellationStopsInsideATable() {
    var checks = 0
    let blocks = OpenCodeMarkdownBlock.blocks(from: Self.report(), inlineCache: nil, isCancelled: {
      checks += 1
      return checks >= 12
    })
    #expect(checks == 12)
    #expect(blocks.isEmpty)
  }

  @Test func deepAnchorSkipsSoftFoldsAndTheHighlightBudget() throws {
    let prefix = String(repeating: String(repeating: "é", count: 4_500) + "\n", count: 41)
    let source = AgentTextDocument(source: prefix + "Target\nNext", fileName: "health.md", focusLine: 42)
    let range = try #require(source.scrollFocusRange)
    let text = try #require(source.attributedText)
    #expect(source.lineCount == 43)
    #expect(source.focusLine == 42)
    #expect(range.location > AgentTextDocument.maxHighlightedCharacters)
    #expect(text.attributedSubstring(from: range).string == "Target")
    #expect(text.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil)
  }

  @Test(arguments: [true, false])
  func largeReportLoadsAndLaysOutWithinBudget(outerPipes: Bool) async throws {
    let report = Self.report(outerPipes: outerPipes)
    #expect((320_000...345_000).contains(report.utf8.count))
    let clock = ContinuousClock()
    let memory = PeakFootprint()
    let start = clock.now
    let content = try await load(report, as: AgentFileReference(path: "health.md"))
    let parse = start.duration(to: clock.now)
    guard case let .markdown(document, source) = content else {
      Issue.record("Preview fell back to source")
      return
    }
    #expect(parse < .seconds(1))
    #expect(document.blocks.count == 3)
    #expect(source.lines.count == 643)
    #expect(source.lines.last.map { String($0.characters) } == "## End of report")
    let table = try #require(document.tables[1])
    let chunks = document.items.compactMap(\.rows)
    #expect(chunks.allSatisfy { $0.count <= 4 })
    #expect(chunks.flatMap { $0 } == Array(0...637))
    try #require(table.rows.count == 637)
    #expect(String(table.rows[636][0].characters) == "service-637")
    let phone = table.widths(available: 358, scale: 1)
    let pad = table.widths(available: 992, scale: 1)
    try #require(phone.count == table.header.count)
    #expect(table.rows.allSatisfy { $0.count == phone.count })
    #expect(phone.reduce(0, +) > 358)
    #expect(pad[3] > phone[3])
    #expect(pad[3] <= 440)
    #expect(table.widths(available: 358, scale: 2)[3] > phone[3])

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer {
      window.rootViewController = nil
      window.isHidden = true
    }
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let preview = AgentMarkdownPreview(document: document, server: server, directory: "/fixtures", open: { _ in })
    let layout = clock.measure {
      let host = UIHostingController(rootView: preview)
      window.rootViewController = host
      window.isHidden = false
      window.layoutIfNeeded()
      host.view.layoutIfNeeded()
      _ = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
    }
    let growth = memory.growthKB()
    print("Markdown report: \(report.utf8.count) bytes, \(table.rows.count) rows, load + parse \(parse), first layout + draw \(layout), peak footprint growth \(growth) KB")
    #expect(growth < 96 * 1024)
    #expect(layout < .milliseconds(250))
  }

  private func scrollers(_ view: UIView) -> [UIScrollView] {
    let children = view.subviews.flatMap { scrollers($0) }
    if let scroll = view as? UIScrollView { return [scroll] + children }
    return children
  }

  @Test func hostedSourceRefocusesOnRefreshAndCancelsOnSwitch() async throws {
    let reference = AgentFileReference(path: "report.md", line: 42)
    let row = "## " + String(repeating: "x", count: 500) + "\n"
    let cached = try await load(String(repeating: row, count: 20), as: reference)
    let refreshed = try await load(String(repeating: row, count: 100), as: reference)
    func viewer(_ content: ViewerFile.Content, source: Bool) -> FileContent {
      FileContent(
        file: ViewerFile(reference: reference, directory: nil), server: server,
        phase: .ready(content, localURL: nil), showsSource: source, wrapsLines: false,
        retry: {}, confirm: {}, open: { _ in }, onZoomChange: { _ in }
      )
    }
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer {
      window.rootViewController = nil
      window.isHidden = true
    }
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
    let host = UIHostingController(rootView: viewer(cached, source: true))
    window.rootViewController = host
    window.isHidden = false
    func scroll() -> UIScrollView? {
      host.view.layoutIfNeeded()
      return scrollers(host.view).first
    }
    try #require(await eventually { scroll()?.contentSize.width ?? 0 > 1_000 })
    let original = try #require(scroll())
    #expect(original.contentOffset.y <= 0)
    host.rootView = viewer(refreshed, source: true)
    try #require(await eventually {
      guard let view = scroll(), view.contentSize.height > view.bounds.height else { return false }
      let rowHeight = (view.contentSize.height - 2 * TranscriptMetrics.standard) / 100
      let target = TranscriptMetrics.standard + 41.5 * rowHeight
      return abs(view.bounds.midY - target) < rowHeight && abs(view.contentOffset.x) < 1
    })
    #expect(scroll() === original)

    for source in [false, true, false] {
      host.rootView = viewer(refreshed, source: source)
      host.view.layoutIfNeeded()
    }
    await Task.yield()
    try #require(await eventually {
      guard let view = scroll() else { return false }
      return view.contentSize.width <= view.bounds.width && view.contentOffset.y <= 0
    })
  }

  @Test func mountedBandsScrollTogetherAndNewBandsInheritTheOffset() throws {
    let header = "| Service | Region | Healthy | Notes |\n|---|---|---|---|\n"
    let rows = (1...120).map { "| service-\($0) | region-\($0) | true | All systems operational in this region |" }
    let document = try #require(AgentMarkdownDocument(source: header + rows.joined(separator: "\n")))
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer {
      window.rootViewController = nil
      window.isHidden = true
    }
    let preview = AgentMarkdownPreview(document: document, server: server, directory: nil, open: { _ in })
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = UIHostingController(rootView: preview)
    window.isHidden = false

    func visibleBands() -> [UIScrollView] {
      window.layoutIfNeeded()
      _ = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      return scrollers(window).filter {
        $0.contentSize.width > $0.bounds.width && $0.convert($0.bounds, to: window).intersects(window.bounds)
      }
    }
    let initial = visibleBands()
    try #require(initial.count >= 2)
    initial[1].contentOffset.x = 65
    #expect(initial.allSatisfy { $0.contentOffset.x == 65 })
    let vertical = try #require(scrollers(window).first { $0.contentSize.height > 2 * window.bounds.height })
    vertical.contentOffset.y = 2 * window.bounds.height
    let next = visibleBands()
    #expect(next.contains { !initial.contains($0) })
    #expect(next.allSatisfy { $0.contentOffset.x == 65 })
  }
}
