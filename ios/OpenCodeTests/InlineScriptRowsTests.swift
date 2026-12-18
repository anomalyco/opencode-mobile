import Foundation
import Testing
@testable import OpenCode

/// One call in an `execute` call's `metadata.toolCalls`, as the server sends it.
private func inner(
  _ tool: String,
  _ input: [String: OpenCodeJSONValue] = [:],
  status: String = "completed"
) -> OpenCodeJSONValue {
  .object(["tool": .string(tool), "status": .string(status), "input": .object(input)])
}

private func shell(_ command: String, status: String = "completed") -> OpenCodeJSONValue {
  inner("shell", ["command": .string(command)], status: status)
}

private func readFile(_ path: String, status: String = "completed") -> OpenCodeJSONValue {
  inner("read", ["path": .string(path)], status: status)
}

/// A Code Mode `execute` call. `calls` nil is a server that reports none.
private func execute(
  _ calls: [OpenCodeJSONValue]?,
  code: String = "for (const step of steps) await tools.shell({ command: step })",
  status: OpenCodeToolCall.Status = .completed,
  threw: Bool = false,
  output: [String] = [],
  error: String? = nil
) -> OpenCodeToolCall {
  var metadata: [String: OpenCodeJSONValue] = [:]
  if let calls { metadata["toolCalls"] = .array(calls) }
  if threw { metadata["error"] = .bool(true) }
  return OpenCodeToolCall(
    callID: UUID().uuidString, name: "execute", status: status, input: .object(["code": .string(code)]),
    output: output, error: error, metadata: metadata
  )
}

private func tool(_ id: String, _ call: OpenCodeToolCall) -> OpenCodeTranscriptItem {
  .tool(id: id, call: call)
}

private func band(_ calls: OpenCodeToolCall...) -> [InlineToolRow] {
  InlineToolRow.rows(calls.enumerated().map { tool("e\($0.offset + 1)", $0.element) })
}

/// A row as it reads: “Shell cargo test ×3”.
private func text(_ row: InlineToolRow) -> String {
  [row.name, row.detail, row.repeatCount.map { "×\($0)" }].compactMap { $0 }.joined(separator: " ")
}

/// The `execute` calls a row opens to.
private func scripts(_ row: InlineToolRow) -> [OpenCodeToolCall] {
  if case let .script(_, scripts) = row.kind { scripts } else { [] }
}

struct InlineScriptRowsTests {
  // MARK: A script's calls are rows

  @Test func aSingleShellCallShowsItsCommand() {
    let script = execute([shell("#!/bin/zsh\nset -euo pipefail\ncd /Users/kit/code/app && cargo test --locked\necho done")])
    let rows = band(script)
    #expect(rows.map(text) == ["Shell cargo test --locked"], "Never “Execute shell”")
    #expect(rows[0].detailIsCommand, "A command stays mono")
    #expect(rows[0].id == "e1" && rows[0].memberIDs == ["e1"])
    #expect(rows[0].repeatCount == nil && !rows[0].isFailed && !rows[0].isRunning)
    #expect(scripts(rows[0]) == [script], "The row opens the script and its output")
  }

  @Test func aScriptOpensIntoTheCallsItMade() {
    let script = execute([
      readFile("Sources/App/main.swift"),
      inner("edit", ["filePath": .string("Sources/App/main.swift"), "oldString": .string("a"), "newString": .string("b")]),
      shell("swift build"),
    ])
    let rows = band(script)
    #expect(rows.map(text) == ["Read main.swift", "Edit main.swift", "Shell swift build"])
    #expect(rows.map(\.id) == ["e1", "e1#1", "e1#2"], "Each row keys its own disclosure")
    #expect(rows.map(\.detailIsCommand) == [false, false, true])
    #expect(rows.allSatisfy { scripts($0) == [script] && $0.memberIDs == ["e1"] }, "Every row opens the one script")
  }

  @Test func aLoopOfOneCallIsOneCountedRow() {
    let rows = band(execute(Array(repeating: shell("cargo test"), count: 25)))
    #expect(rows.map(text) == ["Shell cargo test ×25"])
    #expect(rows[0].repeatCount == 25)
  }

  @Test func upToTenDistinctCallsAreListedAndMoreAreTallied() {
    func commands(_ count: Int) -> [OpenCodeJSONValue] { (1...count).map { shell("git log -1 -- File\($0).swift") } }
    #expect(band(execute(commands(10))).count == 10)
    let loop = band(execute(commands(25)))
    #expect(loop.map(text) == ["Script Shell ×25"], "One row, never 25")
    #expect(loop[0].id == "e1" && loop[0].repeatCount == nil && !loop[0].detailIsCommand)

    var mixed: [OpenCodeJSONValue] = []
    for index in 1...18 {
      mixed.append(shell("swift test --filter Suite\(index)"))
      if index <= 6 { mixed.append(readFile("Tests/Suite\(index).swift")) }
    }
    mixed.append(inner("search", ["query": .string("post to slack")]))
    mixed.append(inner("llm", ["prompt": .string("Summarize the failures")]))
    mixed.append(inner("anomaly_slack.slack_send_message", ["channel": .string("#mooey")]))
    let summary = band(execute(mixed))
    #expect(summary.map(text) == ["Script 27 calls · Shell ×18, Read ×6, Tool search, +2 more"])
  }

  @Test func aTallyCountsItsFailures() {
    var calls = (1...12).map { shell("make step\($0)") }
    calls[4] = shell("make step5", status: "error")
    let row = band(execute(calls))[0]
    #expect(text(row) == "Script Shell ×12 · 1 failed")
    #expect(row.isFailed)
    let running = band(execute(calls + [readFile("log.txt", status: "running")], status: .running))[0]
    #expect(running.isRunning, "The script is still going")
    #expect(text(running) == "Script 13 calls · Shell ×12, Read · 1 failed")
  }

  // MARK: Failures and running calls

  @Test func aFailedCallIsTheRedRow() {
    let script = execute([readFile("notes/a.md"), shell("swift test", status: "error"), shell("git stash", status: "interrupted")])
    let rows = band(script)
    #expect(rows.map(text) == ["Read a.md", "Shell swift test", "Shell git stash"])
    #expect(rows.map(\.isFailed) == [false, true, false], "Interrupted is not failed")
    let header = InlineToolGroupHeader([tool("e1", script)])
    #expect(header.title == "Used 1 tool")
    #expect(header.failed == 1, "A script whose call failed counts as failed")
    #expect(InlineToolGroupHeader([tool("e1", execute([readFile("a.md")]))]).failed == 0)
  }

  @Test func aRepeatedCallThatFailedOnceStaysRed() {
    let rows = band(execute([shell("cargo test"), shell("cargo test", status: "error"), shell("cargo test")]))
    #expect(rows.map(text) == ["Shell cargo test ×3"])
    #expect(rows[0].isFailed)
    let retrying = band(execute([shell("make", status: "error"), shell("make", status: "running")], status: .running))
    #expect(retrying.map(text) == ["Shell make ×2"])
    #expect(retrying[0].isFailed && retrying[0].isRunning, "Red while it runs again, and after")
  }

  @Test func aScriptThatThrewSaysSoAfterItsCalls() {
    let threw = execute([readFile("a.md")], threw: true, output: ["TypeError: rows is not iterable\n\nRan: read"])
    let rows = band(threw)
    #expect(rows.map(text) == ["Read a.md", "Script TypeError: rows is not iterable"])
    #expect(rows.map(\.isFailed) == [false, true])
    #expect(rows.map(\.id) == ["e1", "e1#1"])
    #expect(InlineToolGroupHeader([tool("e1", threw)]).failed == 1)

    let errored = execute([readFile("a.md")], status: .error, error: "Error: timed out after 120 s")
    #expect(InlineScriptRowsTests.texts(errored) == ["Read a.md", "Script timed out after 120 s"])

    // Its last call failed: that row is the failure, as on desktop.
    let owned = execute([readFile("a.md"), shell("exit 3", status: "error")], threw: true, output: ["exit 3"])
    #expect(InlineScriptRowsTests.texts(owned) == ["Read a.md", "Shell exit 3"])

    // A script that threw before calling anything is a red Execute row.
    let plain = execute([], code: "return rows.map(x => x.id)", threw: true, output: ["ReferenceError: rows is not defined"])
    let row = InlineToolRow.rows([tool("e1", plain)])[0]
    #expect(row.name == "Execute" && row.isFailed)
  }

  private static func texts(_ call: OpenCodeToolCall) -> [String] {
    InlineToolRow.rows([tool("e1", call)]).map(text)
  }

  @Test func onlyALiveScriptsRunningCallPulses() {
    let calls = [shell("swift build"), shell("swift test", status: "running")]
    #expect(band(execute(calls, status: .running)).map(\.isRunning) == [false, true])
    #expect(band(execute(calls)).map(\.isRunning) == [false, false], "A settled script has nothing running")
    #expect(band(execute(calls, status: .running)).map(\.id) == ["e1", "e1#1"], "Rows keep their place as calls arrive")
  }

  // MARK: Names and details

  @Test func catalogSearchesSayWhatTheyLoaded() {
    let rows = band(execute([
      inner("search", ["namespace": .string("browse")]),
      inner("search", ["namespace": .string("slack"), "query": .string("reply in thread")]),
      inner("search", ["query": .string("send a slack message")]),
    ]))
    #expect(rows.map(\.name) == ["Loaded browse tools", "Loaded slack tools", "Searched tools"])
    #expect(rows.map(\.detail) == [nil, nil, "send a slack message"])
  }

  @Test func agentAndModelCallsNameTheirWork() {
    let rows = band(execute([
      inner("agent", ["label": .string("Review the diff"), "prompt": .string("You are a careful reviewer…")]),
      inner("agent", ["prompt": .string("\nAudit the retry policy\nThen report back.")]),
      inner("llm", ["label": .string("classify"), "prompt": .string("Is this a bug?")]),
      inner("llm", ["model": .string("opencode/haiku"), "prompt": .string("Summarize")]),
      inner("llm", ["prompt": .string("Summarize this thread in one line")]),
    ]))
    #expect(rows.map(text) == [
      "Subagent Review the diff",
      "Subagent Audit the retry policy",
      "Model classify",
      "Model opencode/haiku",
      "Model Summarize this thread in one line",
    ])
  }

  @Test func scriptBuiltinsReadAsTheToolsTheyStandFor() {
    let rows = band(execute([
      inner("Bun", ["method": .string("file"), "path": .string("/work/app/README.md")]),
      inner("Bun", ["method": .string("write"), "path": .string("/work/app/out/report.json")]),
      inner("Bun", ["method": .string("Glob"), "path": .string("**/*.swift")]),
      inner("bash", ["command": .string("ls -la")]),
      inner("fetch", ["url": .string("https://www.example.com/docs/api/?page=2#top"), "method": .string("GET")]),
      inner("grep", ["pattern": .string("TODO\\("), "path": .string("Sources")]),
      inner("task", ["description": .string("Find the header")]),
    ]))
    #expect(rows.map(text) == [
      "Read README.md",
      "Write report.json",
      "Glob **/*.swift",
      "Shell ls -la",
      "Webfetch example.com/docs/api",
      "Grep TODO\\(",
      "Subagent Find the header",
    ])
    #expect(rows.map(\.detailIsCommand) == [false, false, false, true, false, false, false])
  }

  @Test func mcpToolsReadInPlainWordsWithTheirKeyArgument() {
    let rows = band(execute([
      inner("browse.click", ["tab": .number(3), "ref": .string("e12")]),
      inner("browse.navigate", ["url": .string("https://github.com/anomalyco/opencode/pulls?q=is%3Aopen")]),
      inner("anomaly_slack.slack_send_message", ["channel": .string("#mooey"), "text": .string("Shipped the build")]),
      inner("notion.notion-search", ["query": .string("Q1 roadmap")]),
      inner("opencode.session.move", ["directory": .string("~/code/app")]),
      inner("vault.unlock", ["password": .string("hunter2"), "api-key": .string("sk-demo"), "accessToken": .string("abc")]),
      inner("opencode_image_edit", ["prompt": .string("Make the sky pink\nKeep the trees")]),
    ]))
    #expect(rows.map(text) == [
      "Browse click e12",
      "Browse navigate github.com/anomalyco/opencode/pulls",
      "Anomaly slack send message #mooey",
      "Notion search Q1 roadmap",
      "Opencode session move ~/code/app",
      "Vault unlock",
      "Image edit Make the sky pink",
    ])
  }

  @Test func commandsSkipTheirPreamble() {
    #expect(OpenCodeScriptCalls.commandLine("\n  # build first\n  set -e; make build\n") == "make build")
    #expect(OpenCodeScriptCalls.commandLine("cd \"My Project\" && ls | wc -l") == "ls | wc -l")
    #expect(OpenCodeScriptCalls.commandLine("cd Sources") == "cd Sources", "A lone cd is the command")
    #expect(OpenCodeScriptCalls.commandLine("cd Sources\nset -x\n") == "cd Sources")
    #expect(OpenCodeScriptCalls.commandLine("git log   --oneline |\thead -5") == "git log --oneline | head -5")
    #expect(OpenCodeScriptCalls.commandLine("set -o | grep pipefail") == "set -o | grep pipefail")
    #expect(OpenCodeScriptCalls.commandLine("# only a comment") == nil)
    let long = OpenCodeScriptCalls.commandLine("echo " + String(repeating: "a", count: 400))
    #expect(long?.count == OpenCodeScriptCalls.detailLimit && long?.hasSuffix("…") == true)
    #expect(OpenCodeScriptCalls.line("\n  \n  Review   this\tdiff  \nand more") == "Review this diff")
    #expect(OpenCodeScriptCalls.line("   \n") == "")
  }

  // MARK: Merging across scripts

  @Test func backToBackScriptsThatReadTheSameShareARow() {
    let first = execute([shell("git status")])
    let second = execute([shell("git status")])
    let third = execute([shell("git status"), shell("git diff --stat")])
    let rows = band(first, second, third)
    #expect(rows.map(text) == ["Shell git status ×3", "Shell git diff --stat"])
    #expect(rows[0].id == "e1" && rows[0].memberIDs == ["e1", "e2", "e3"])
    #expect(scripts(rows[0]) == [first, second, third], "The row opens every script behind it")
    #expect(rows[1].id == "e3#1")
    #expect(Set(rows.map(\.id)).count == rows.count)
  }

  @Test func aFailedOrRunningCallKeepsItsOwnRow() {
    let rows = band(
      execute([shell("git status")]),
      execute([shell("git status", status: "error")]),
      execute([shell("git status")]),
      execute([shell("git status", status: "running")], status: .running)
    )
    #expect(rows.map(text) == ["Shell git status", "Shell git status", "Shell git status", "Shell git status"])
    #expect(rows.map(\.isFailed) == [false, true, false, false])
    #expect(rows.map(\.isRunning) == [false, false, false, true])
  }

  @Test func aScriptsReadsJoinLikeAnyReads() {
    let rows = band(
      execute([readFile("docs/a.md"), readFile("docs/b.md"), readFile("docs/a.md")]),
      execute([readFile("docs/c.md"), shell("wc -l docs/*.md")])
    )
    #expect(rows.map(text) == ["Read a.md, b.md, c.md", "Shell wc -l docs/*.md"])
    #expect(rows[0].memberIDs == ["e1", "e2"])
    #expect(rows[1].id == "e2#1")
  }

  // MARK: Servers that report no calls

  @Test func withoutReportedCallsExecuteNamesTheToolsItsCodeMentions() {
    let code = "return await tools.slack.send({ channel: '#people-ops', text })"
    for script in [execute(nil, code: code), execute([], code: code)] {
      let rows = band(script)
      #expect(rows.map(text) == ["Execute slack.send"])
      #expect(rows[0].kind == .tool(script), "The row is the plain tool row it always was")
    }
    #expect(execute(nil).scriptCalls == nil)
    var notScript = execute([shell("ls")])
    notScript.name = "shell"
    #expect(notScript.scriptCalls == nil, "Only execute reports a script's calls")
  }

  @Test func twentyFiveIdenticalExecuteRowsAreOne() {
    let scripts = (1...25).map { _ in execute(nil, code: "await tools.shell({ command })") }
    let running = execute(nil, code: "await tools.shell({ command })", status: .running)
    let items = (scripts + [running]).enumerated().map { tool("e\($0.offset + 1)", $0.element) }
    let rows = InlineToolRow.rows(items)
    #expect(rows.map(text) == ["Execute shell ×25", "Execute shell"])
    #expect(rows[0].id == "e1" && rows[0].memberIDs.count == 25)
    #expect(InlineScriptRowsTests.scriptsBehind(rows[0]) == scripts)
    #expect(rows[1].isRunning && rows[1].kind == .tool(running))
    #expect(InlineToolGroupHeader(items).title == "Used 26 tools")
  }

  private static func scriptsBehind(_ row: InlineToolRow) -> [OpenCodeToolCall] { scripts(row) }

  @Test func differentExecuteRowsStayApart() {
    let rows = band(
      execute(nil, code: "await tools.shell({ command })"),
      execute(nil, code: "await tools.slack.send({})"),
      execute(nil, code: "return 1 + 1"),
      execute(nil, code: "return 2 + 2")
    )
    #expect(rows.map(text) == ["Execute shell", "Execute slack.send", "Execute ×2"])
  }

  // MARK: What a collapsed group costs

  /// The Used N header asks every script whether a call failed each time a
  /// collapsed group is drawn, so it scans the list rather than building it.
  @Test func theHeaderFindsAFailedCallWithoutBuildingTheList() {
    func entry(_ fields: [String: OpenCodeJSONValue]) -> OpenCodeJSONValue {
      .object(fields.merging(["tool": .string("shell")]) { old, _ in old })
    }
    let lists: [[OpenCodeJSONValue]] = [
      [],
      [shell("ls")],
      [shell("ls"), shell("make", status: "error")],
      [shell("ls", status: "interrupted"), readFile("a.md", status: "running")],
      [entry(["status": .string("error"), "count": .number(3), "failed": .number(0)])],
      [entry(["count": .number(3), "failed": .number(2)])],
      [entry(["failed": .number(0.5)])],
      [entry(["status": .string("error"), "failed": .number(.nan)])],
      [entry(["failed": .number(-1)])],
      [entry(["status": .string("error"), "failed": .number(1e30)])],
      [entry(["tool": .string(""), "status": .string("error")]), .object(["status": .string("error")]), .string("error")],
      (1...25).map { shell("make step\($0)", status: $0 == 20 ? "error" : "completed") },
    ]
    for (index, list) in lists.enumerated() {
      let value = OpenCodeJSONValue.array(list)
      let failed = (OpenCodeScriptCalls(value)?.failed ?? 0) > 0
      #expect(OpenCodeScriptCalls.reportsFailure(value) == failed, "List \(index)")
      let kept = OpenCodeToolBounds.metadata(["toolCalls": value])["toolCalls"]
      #expect(OpenCodeScriptCalls.reportsFailure(kept) == failed, "List \(index), as the transcript keeps it")
      #expect(execute(list).countsAsFailed == failed, "List \(index)")
    }
    let expected = [false, false, true, false, false, true, false, true, false, true, false, true]
    #expect(lists.map { OpenCodeScriptCalls.reportsFailure(.array($0)) } == expected)
    #expect(!OpenCodeScriptCalls.reportsFailure(nil) && !OpenCodeScriptCalls.reportsFailure(.string("error")))
    var notScript = execute([shell("make", status: "error")])
    notScript.name = "shell"
    #expect(!notScript.countsAsFailed, "Only execute reports a script's calls")
  }

  @Test func pastTheLimitCallsAreOnlyCounted() throws {
    let listed = (1...10).map { shell("make step\($0)") }
    let ten = try #require(OpenCodeScriptCalls(.array(listed + [shell("make step10")])))
    #expect(!ten.isTally && ten.calls.count == 10 && ten.calls.last?.count == 2, "A repeat of the tenth call is still the tenth")

    let more = [
      readFile("a.md"),
      inner("write", ["path": .string("b.md"), "content": .string(String(repeating: "x", count: 50_000))], status: "error"),
      inner("Bun", ["method": .string("file"), "path": .string("c.md")]),
      shell("make step1"),
    ]
    let tally = try #require(OpenCodeScriptCalls(.array(listed + more)))
    #expect(tally.isTally)
    #expect(tally.calls.map(\.tool) == ["shell", "read", "write"], "A builtin is still named for what it stands for")
    #expect(tally.calls.map(\.count) == [11, 2, 1] && tally.failed == 1)
    #expect(tally.calls.allSatisfy { $0.detail == nil && $0.namespace == nil })
    #expect(OpenCodeScriptCalls(tally.compact) == tally)
  }

  @Test func plainExecuteRowsOnlyJoinTheRowDirectlyAbove() {
    func plain() -> OpenCodeToolCall { execute(nil, code: "await tools.shell({ command })") }
    let read = OpenCodeToolCall(
      callID: "r1", name: "read", status: .completed, input: .object(["path": .string("a.md")]),
      output: [], error: nil, metadata: [:]
    )
    let rows = InlineToolRow.rows([
      tool("e1", plain()), tool("e2", plain()),
      .notice(id: "n1", text: "Shell finished", kind: .init(source: .shell, outcome: .finished)),
      tool("e3", plain()),
      tool("r1", read),
      tool("e4", plain()), tool("e5", execute([shell("ls")])), tool("e6", plain()), tool("e7", plain()),
    ])
    #expect(rows.map(\.id) == ["e1", "n1", "e3", "r1", "e4", "e5", "e6"])
    #expect(rows.map(\.repeatCount) == [2, nil, nil, nil, nil, nil, 2])
    #expect(rows[0].memberIDs == ["e1", "e2"] && rows[6].memberIDs == ["e6", "e7"])
    #expect(rows[4].name == "Execute" && rows[4].detail == "shell" && rows[5].name == "Shell")
  }
  // MARK: What the transcript keeps

  @Test func boundingKeepsALineForEachCallWhateverItsInputWeighs() {
    let body = String(repeating: "x", count: 200_000)
    let calls = [
      inner("write", ["path": .string("out/report.md"), "content": .string(body)]),
      inner("agent", ["prompt": .string("Review this\n" + body)]),
      shell("wc -c out/report.md"),
    ]
    let diffs = OpenCodeJSONValue.array((1...50).map { _ in .object(["patch": .string(String(repeating: "+", count: 5_000))]) })
    let raw: [String: OpenCodeJSONValue] = ["files": diffs, "toolCalls": .array(calls), "error": .bool(true)]
    let kept = OpenCodeToolBounds.metadata(raw)
    #expect(kept["error"] == .bool(true))
    #expect((kept["toolCalls"]?.compactText.utf8.count ?? .max) < 1_000, "A few short strings per call")
    let script = OpenCodeScriptCalls(kept["toolCalls"])
    #expect(script == OpenCodeScriptCalls(.array(calls)), "Changed files can't crowd a script's calls out")
    #expect(script?.calls.map(\.detail) == ["report.md", "Review this", "wc -c out/report.md"])
    #expect(OpenCodeToolBounds.metadata(kept)["toolCalls"] == kept["toolCalls"], "Bounding again changes nothing")
  }

  @Test func boundingKeepsExactCountsForAHugeLoop() throws {
    var calls: [OpenCodeJSONValue] = []
    for index in 1...300 {
      calls.append(readFile("Sources/File\(index).swift"))
      calls.append(shell("swiftlint lint Sources/File\(index).swift", status: index == 7 ? "error" : "completed"))
    }
    let kept = OpenCodeToolBounds.metadata(["toolCalls": .array(calls)])
    let script = try #require(OpenCodeScriptCalls(kept["toolCalls"]))
    #expect(script.isTally && script.total == 600 && script.failed == 1)
    #expect(script.calls.map(\.tool) == ["read", "shell"])
    #expect(script.calls.map(\.count) == [300, 300])
    var bounded = execute(nil)
    bounded.metadata = kept
    #expect(band(bounded).map(text) == ["Script 600 calls · Read ×300, Shell ×300 · 1 failed"])
    var raw = bounded
    raw.metadata = ["toolCalls": .array(calls)]
    #expect(band(raw).map(text) == band(bounded).map(text), "Bounded or not, the row reads the same")
  }

  @Test func theCompactListReadsBackUnchanged() throws {
    let listed = try #require(OpenCodeScriptCalls(.array([
      shell("cargo test"), shell("cargo test", status: "error"),
      inner("search", ["namespace": .string("browse")]),
      inner("browse.click", ["ref": .string("e12")], status: "running"),
    ])))
    #expect(!listed.isTally && listed.calls.map(\.count) == [2, 1, 1] && listed.failed == 1)
    #expect(OpenCodeScriptCalls(listed.compact) == listed)

    let tallied = try #require(OpenCodeScriptCalls(.array((1...11).map { shell("echo \($0)") })))
    #expect(tallied.isTally && tallied.calls.count == 1)
    #expect(OpenCodeScriptCalls(tallied.compact) == tallied, "A one-tool tally is still a tally")

    // Counts read from JSON stay sane, and a script that reached a great many
    // tools still adds up.
    let absurd = OpenCodeJSONValue.array([.object(["tool": .string("shell"), "count": .number(1e30), "failed": .number(.infinity)])])
    #expect(OpenCodeScriptCalls(absurd)?.total == 1)
    let sprawl = try #require(OpenCodeScriptCalls(.array((1...100).map { inner("mcp.tool\($0)", status: $0 == 100 ? "error" : "completed") })))
    #expect(sprawl.calls.count == OpenCodeScriptCalls.tallyLimit && sprawl.total == 100 && sprawl.failed == 1)
    #expect(sprawl.calls.last?.tool == "other" && sprawl.calls.last?.count == 69)
    #expect(OpenCodeScriptCalls(sprawl.compact) == sprawl)

    #expect(OpenCodeScriptCalls(.array([])) == nil)
    #expect(OpenCodeScriptCalls(.array([.string("shell"), .object(["status": .string("completed")])])) == nil)
    #expect(OpenCodeScriptCalls(nil) == nil)
  }

  @Test func aLargeDiffCannotHideThatAScriptThrew() {
    let blob = OpenCodeJSONValue.string(String(repeating: "+", count: 19_000))
    let kept = OpenCodeToolBounds.metadata([
      "context": blob, "diff": blob, "error": .bool(true), "toolCalls": .array([shell("make")]),
    ])
    #expect(kept["error"] == .bool(true), "Kept ahead of whatever fills the budget")
    #expect(OpenCodeScriptCalls(kept["toolCalls"])?.calls.map(\.detail) == ["make"])
    var threw = execute(nil)
    threw.metadata = kept
    #expect(threw.scriptFailed && threw.countsAsFailed)
    #expect(band(threw).map(\.isFailed) == [false, true])
  }

  @Test func aCompactDetailIsStillOneBoundedLine() throws {
    let long = "\n  make   build " + String(repeating: "x", count: 400) + "\nsecond line"
    let script = try #require(OpenCodeScriptCalls(.array([.object([
      "tool": .string("shell"), "detail": .string(long), "namespace": .string(String(repeating: "n", count: 200)),
    ])])))
    let detail = try #require(script.calls[0].detail)
    #expect(detail.count == OpenCodeScriptCalls.detailLimit && detail.hasPrefix("make build x") && detail.hasSuffix("…"))
    #expect(script.calls[0].namespace?.count == OpenCodeScriptCalls.namespaceLimit)
    #expect(OpenCodeScriptCalls(script.compact) == script, "Already one line: it reads back unchanged")
  }
}

struct ScriptCallsModelTests {
  @Test func scriptCallsAreParsedWithTheModelAndFollowItsChanges() throws {
    var call = execute([shell("swift test")])
    let first = try #require(call.scriptCalls)
    #expect(first.total == 1)
    #expect(call.scriptCalls == first, "Reads the stored typed value, not a lazy cache")

    call.metadata["toolCalls"] = .array([shell("swift test"), shell("swift test")])
    let updated = try #require(call.scriptCalls)
    #expect(updated.calls.count == 1)
    #expect(updated.calls.first?.count == 2, "A metadata write updates the stored calls with the model")

    let encoded = try JSONEncoder().encode(call)
    let decoded = try JSONDecoder().decode(OpenCodeToolCall.self, from: encoded)
    #expect(decoded == call)
    #expect(decoded.scriptCalls == updated, "Decoding derives the calls once at model construction")

    var notExecute = call
    notExecute.name = "shell"
    #expect(notExecute.scriptCalls == nil, "Only execute calls have script calls")
  }

  @Test func decodingTranscriptParsesScriptCallsOnceIntoTheModel() throws {
    let payload: [String: Any] = ["data": [[
      "id": "msg_script", "type": "assistant", "content": [[
        "type": "tool", "id": "call_exec", "name": "execute", "state": [
          "status": "completed",
          "input": ["code": "await tools.shell({ command: 'swift test' })"],
          "metadata": ["toolCalls": [[
            "tool": "shell", "status": "completed", "input": ["command": "swift test"],
          ] as [String: Any]]],
        ],
      ]],
    ]]]
    let items = try OpenCodeClient.decodeTranscript(JSONSerialization.data(withJSONObject: payload))
    let call = try #require(items.compactMap { item -> OpenCodeToolCall? in
      guard case let .tool(_, call) = item else { return nil }
      return call
    }.first)
    let script = try #require(call.scriptCalls)
    #expect(script.calls.map(\.tool) == ["shell"])
    #expect(script.calls.first?.detail == "swift test")
  }

  @Test func liveToolEventsCarryParsedScriptCallsIntoTheReducerModel() throws {
    func live(_ type: String) throws -> OpenCodeLiveContentEvent {
      let payload: [String: Any] = [
        "type": type,
        "data": [
          "sessionID": "ses_script", "assistantMessageID": "msg_script", "id": "call_exec",
          "content": [["type": "text", "text": "done"]],
          "metadata": ["toolCalls": [[
            "tool": "shell", "status": "completed", "input": ["command": "swift test"],
          ] as [String: Any]]],
        ],
      ]
      let frame = try JSONSerialization.data(withJSONObject: payload)
      guard case let .contentBatch(_, events)? = try OpenCodeClient.decodeStreamFrame(frame, decoder: JSONDecoder()),
            let event = events.first else {
        throw NSError(domain: "test", code: 1)
      }
      return event
    }
    let expected = try #require(OpenCodeScriptCalls(.array([shell("swift test")])))
    guard case let .toolProgress(_, _, progressMetadata, progressCalls) = try live("session.tool.progress"),
          case let .toolSucceeded(_, _, _, successMetadata, successCalls) = try live("session.tool.success") else {
      Issue.record("Expected live progress and success events")
      return
    }
    #expect(progressCalls == expected)
    #expect(successCalls == expected)
    #expect(progressMetadata == successMetadata)
    var call = execute(nil)
    call.installMetadata(successMetadata, resolvedScriptCalls: successCalls)
    #expect(call.scriptCalls == expected, "Installing a live event's calls does not reparse metadata")
    let decoded = try JSONDecoder().decode(OpenCodeToolCall.self, from: JSONEncoder().encode(call))
    #expect(decoded.scriptCalls == expected)
  }

  @Test func missingToolPartIDsDecodeToDistinctItemsAndRows() throws {
    let payload: [String: Any] = ["data": [[
      "id": "msg_dup", "type": "assistant", "content": [
        ["type": "tool", "name": "shell", "state": ["status": "completed", "input": ["command": "ls"], "metadata": [:]]],
        ["type": "tool", "name": "shell", "state": ["status": "completed", "input": ["command": "pwd"], "metadata": [:]]],
      ],
    ]]]
    let items = try OpenCodeClient.decodeTranscript(JSONSerialization.data(withJSONObject: payload))
    let ids = items.compactMap { item -> String? in
      if case let .tool(id, _) = item { return id }
      return nil
    }
    #expect(ids.count == 2 && Set(ids).count == 2, "Missing part ids still get unique item identities")
    let rowIDs = InlineToolRow.rows(items).map(\.id)
    #expect(rowIDs.count == 2 && Set(rowIDs).count == 2, "Duplicate tool parts never collapse into one row id")
  }

  @Test func hugeToolNamesStayOneBoundedLine() throws {
    let long = inner(String(repeating: "t", count: 5_000), ["command": .string("make")])
    let script = try #require(OpenCodeScriptCalls(.array([long])))
    #expect(script.calls[0].tool.count == OpenCodeScriptCalls.toolLimit + 1)
    #expect(OpenCodeScriptCalls(script.compact) == script)
    #expect(OpenCodeScriptCalls(script.compact)?.compact == script.compact)
  }

  @Test func crowdedMetadataKeepsTypedScriptCallsConsistentWithStoredCalls() throws {
    let calls: [OpenCodeJSONValue] = [shell("swift test"), readFile("a.md")]
    let blob = String(repeating: "a", count: 5_000)
    let raw: [String: OpenCodeJSONValue] = [
      "answers": .array((0..<30).map { _ in .string(blob) }),
      "files": .array((0..<50).map { _ in .object(["patch": .string(blob)]) }),
      "toolCalls": .array(calls),
    ]
    let bounded = OpenCodeToolBounds.boundedMetadata(raw)
    let keptCalls = try #require(OpenCodeScriptCalls(bounded.metadata["toolCalls"]))
    #expect(bounded.scriptCalls == keptCalls)
    #expect(keptCalls.calls.map(\.tool) == ["shell", "read"], "Crowded metadata keeps the compact calls whole")
    let call = OpenCodeToolCall(
      callID: "c", name: "execute", status: .completed, input: .null, output: [], error: nil,
      metadata: bounded.metadata, resolvedScriptCalls: bounded.scriptCalls
    )
    let decoded = try JSONDecoder().decode(OpenCodeToolCall.self, from: JSONEncoder().encode(call))
    #expect(decoded.scriptCalls == bounded.scriptCalls)
    #expect(decoded.metadata == call.metadata)

    let hugeCalls = OpenCodeJSONValue.array((1...40).map {
      inner(String(repeating: "t", count: 1_000) + "\($0)")
    })
    let truncated = OpenCodeToolBounds.boundedMetadata(["toolCalls": hugeCalls])
    #expect(truncated.scriptCalls == OpenCodeScriptCalls(truncated.metadata["toolCalls"]),
            "If compact calls are ever bounded, the typed value matches what was stored")
  }
}
