import Foundation
import Testing
import WebKit
@testable import OpenCode

extension MermaidRepairTests {
  @Test func preservesQuotedFlowchartEdgeLabelsContainingPipeAndArrow() {
    let single = """
      flowchart TD
        A -->|"x | y --> z"| B
      """
    #expect(MermaidRepair.repair(single) == single)

    let chained = """
      flowchart TD
        A -->|"x | y --> z"| B -->|"p | q --> r"| C
      """
    #expect(MermaidRepair.repair(chained) == chained)

    let unclosedInnerQuotes = """
      flowchart TD
        A -->|5" bolt| B -->|6" nut| C
      """
    #expect(MermaidRepair.repair(unclosedInnerQuotes) == """
      flowchart TD
        A -->|"5#quot; bolt"| B -->|"6#quot; nut"| C
      """)
  }

  @Test func splitsSequenceSemicolonsWhileIgnoringCommentsAndHeaders() {
    let source = """
      sequenceDiagram; participant A; participant B
        A->>B: first; B->>A: second
        participant C %% comment; not a split
        loop Every 5s %% 100%; retry
          A->>B: ok; still prose
        end
      """
    let repaired = MermaidRepair.repair(source)
    #expect(repaired == """
      sequenceDiagram
        participant A
        participant B
        A->>B: first
        B->>A: second
        participant C %% comment; not a split
        loop Every 5s %% 100%#59; retry
          A->>B: ok#59; still prose
        end
      """)
  }
}

@MainActor
struct P3MermaidRendererTests {
  private func uniqueDiagram() -> String {
    "flowchart TD\n  A\(UUID().uuidString.prefix(8)) --> B"
  }

  @Test(.timeLimit(.minutes(1))) func missingNavigationOrCleanupCallbackDoesNotBlockSubsequentRender() async throws {
    @MainActor final class NavProbe {
      var loads = 0
    }
    let navRenderer = MermaidRenderer()
    defer { navRenderer.purge() }
    let defaultNavLoad = navRenderer.startLoad
    let navProbe = NavProbe()
    navRenderer.startLoad = { webView in
      navProbe.loads += 1
      guard navProbe.loads > 1 else { return }
      defaultNavLoad(webView)
    }
    navRenderer.renderTimeout = .milliseconds(150)
    let navFirstSource = uniqueDiagram()
    let navSecondSource = uniqueDiagram()
    let navFirst = Task { try await navRenderer.diagram(source: navFirstSource, theme: .light) }
    #expect(await eventually(wallClock: true) { navProbe.loads == 1 })
    navRenderer.renderTimeout = .seconds(15)
    let navSecond = Task { try await navRenderer.diagram(source: navSecondSource, theme: .light) }

    await #expect(throws: MermaidRenderError.interrupted) {
      _ = try await navFirst.value
    }
    let navSecondDiagram = try await navSecond.value
    #expect(navSecondDiagram.size.width > 0 && navSecondDiagram.size.height > 0)
    #expect(navProbe.loads == 2)
    #expect(!navRenderer.cachedFailure(source: navFirstSource, theme: .light))

    @MainActor final class TidyProbe {
      var calls = 0
      // Retain both instances across the assertion so ARC cannot free the stalled
      // WKWebView and reuse its address for the replacement before comparing.
      var stalledWebView: WKWebView?
      var recoveredWebView: WKWebView?
      var lateFinish: (@MainActor (Result<Void, Error>) -> Void)?
    }
    let tidyRenderer = MermaidRenderer()
    defer { tidyRenderer.purge() }
    _ = try await tidyRenderer.diagram(source: uniqueDiagram(), theme: .light)
    #expect(tidyRenderer.hasWebView)

    let defaultClear = tidyRenderer.clearDiagram
    let tidyProbe = TidyProbe()
    defer {
      tidyProbe.stalledWebView = nil
      tidyProbe.recoveredWebView = nil
    }
    tidyRenderer.clearDiagram = { webView, finish in
      tidyProbe.calls += 1
      if tidyProbe.calls == 1 {
        tidyProbe.stalledWebView = webView
        tidyProbe.lateFinish = finish
        return
      }
      tidyProbe.recoveredWebView = webView
      defaultClear(webView, finish)
    }
    tidyRenderer.renderTimeout = .seconds(1)
    let tidyFirstSource = uniqueDiagram()
    let tidySecondSource = uniqueDiagram()
    let tidyFirst = Task { try await tidyRenderer.diagram(source: tidyFirstSource, theme: .light) }
    #expect(await eventually(wallClock: true) { tidyProbe.calls == 1 })
    tidyRenderer.renderTimeout = .seconds(15)
    let tidySecond = Task { try await tidyRenderer.diagram(source: tidySecondSource, theme: .light) }

    let tidyFirstDiagram = try await tidyFirst.value
    #expect(tidyFirstDiagram.size.width > 0 && tidyFirstDiagram.size.height > 0)
    let tidySecondDiagram = try await tidySecond.value
    #expect(tidySecondDiagram.size.width > 0 && tidySecondDiagram.size.height > 0)
    #expect(tidyProbe.calls == 2)
    #expect(tidyProbe.stalledWebView != nil && tidyProbe.recoveredWebView != nil && tidyProbe.stalledWebView !== tidyProbe.recoveredWebView)
    tidyProbe.lateFinish?(.success(()))
  }
}
