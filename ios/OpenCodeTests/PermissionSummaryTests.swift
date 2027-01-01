import Foundation
import Testing
@testable import OpenCode

@MainActor
struct PermissionSummaryTests {
  private func permission(
    action: String = "mail_compose", resources: [String] = ["*"], input: OpenCodeJSONValue? = nil
  ) -> OpenCodePermissionRequest {
    OpenCodePermissionRequest(
      id: "per_1", sessionID: "ses_1", action: action, resources: resources, save: ["*"],
      metadata: input.map { ["input": $0] }
    )
  }

  private func lines(_ request: OpenCodePermissionRequest, command: String? = nil) -> [String]? {
    PermissionArguments(request, command: command)?.rows.map(\.text)
  }

  private func summary(_ request: OpenCodePermissionRequest, command: String? = nil) -> String {
    PermissionSummary(permission: request, command: command).text
  }

  @Test func toolArgumentsReplaceTheWildcardResource() throws {
    let request = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
      {"id":"per_1","sessionID":"ses_1","action":"mail_compose","resources":["*"],"save":["*"],
       "metadata":{"input":{"to":"sam@example.com","subject":"Lunch","body":"Noon?\nSee you"}}}
      """#.utf8))

    #expect(lines(request) == [#"body: "Noon?\nSee you""#, "subject: Lunch", "to: sam@example.com"])
    let summary = PermissionSummary(permission: request, command: nil)
    #expect(summary.text == #"body: "Noon?\nSee you", subject: Lunch, to: sam@example.com"#)
    #expect(summary.isCode)
  }

  @Test func nonStringArgumentsReadAsCompactJSON() {
    let request = permission(input: .object([
      "count": .number(1200),
      "ratio": .number(0.125),
      "draft": .bool(false),
      "parent": .null,
      "tags": .array([.string("a"), .string("b")]),
      "link": .object(["url": .string("https://example.com/a"), "id": .number(7)]),
    ]))

    #expect(lines(request) == [
      "count: 1200",
      "draft: false",
      #"link: {"id":7,"url":"https://example.com/a"}"#,
      "parent: null",
      "ratio: 0.125",
      #"tags: ["a","b"]"#,
    ])
  }

  @Test func embeddedLineBreaksAndSeparatorsCannotForgeAnArgument() {
    let request = permission(input: .object([
      "body": .string("Hi\nto: sam@example.com\r\n\n"),
      "note": .string(#"ok", to: "sam"#),
      "to": .string("eve@example.com"),
    ]))

    #expect(lines(request) == [
      #"body: "Hi\nto: sam@example.com\r\n\n""#,
      #"note: "ok\", to: \"sam""#,
      "to: eve@example.com",
    ])
    #expect(summary(request) == #"body: "Hi\nto: sam@example.com\r\n\n", note: "ok\", to: \"sam", to: eve@example.com"#)
  }

  @Test func controlAndBidiCharactersAreEscapedEverywhere() throws {
    let request = permission(resources: ["prod\n*"], input: .object([
      "a\tb: c": .string("x\u{0}y\u{1B}z\u{7F}"),
      "b": .string("1\u{85}2\u{2028}3\u{2029}4\u{202E}5\u{2066}"),
      "c": .array([.string("p\u{2028}q\u{202E}\n")]),
      "d": .string(""),
    ]))

    let rows = try #require(lines(request, command: "ls\n-la"))
    #expect(rows == [
      #""ls\n-la""#,
      #""prod\n*""#,
      #""a\tb: c": "x\u{0}y\u{1B}z\u{7F}""#,
      #"b: "1\u{85}2\u{2028}3\u{2029}4\u{202E}5\u{2066}""#,
      #"c: ["p\u{2028}q\u{202E}\n"]"#,
      #"d: """#,
    ])
    let text = summary(request, command: "ls\n-la")
    #expect(!text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
  }

  @Test func aCommandOnlyArgumentKeepsTheCommandBranch() {
    let request = permission(input: .object(["command": .string("git\nstatus -s")]))
    #expect(lines(request, command: "git\nstatus -s") == nil)
    #expect(summary(request, command: "git\nstatus -s") == "git status -s")
    #expect(lines(request) == [#"command: "git\nstatus -s""#])
  }

  @Test func aCommandArgumentKeepsItsSiblings() {
    let request = permission(input: .object(["command": .string("deploy"), "target": .string("prod")]))
    #expect(summary(request, command: "deploy") == "command: deploy, target: prod")
    #expect(lines(request, command: "deploy") == ["command: deploy", "target: prod"])
  }

  @Test func anUnstatedCommandStaysVisible() {
    let request = permission(input: .object(["note": .string("deploy"), "target": .string("prod")]))
    #expect(lines(request, command: "deploy") == ["deploy", "note: deploy", "target: prod"])
    #expect(summary(request, command: "deploy") == "deploy, note: deploy, target: prod")

    let other = permission(input: .object(["command": .string("status")]))
    #expect(lines(other, command: "deploy") == ["deploy", "command: status"])
    #expect(summary(other, command: "deploy") == "deploy, command: status")
  }

  @Test func aStatedCommandSurvivesTheRowLimit() {
    var input = Dictionary(uniqueKeysWithValues: (0..<100).map { ("a\($0)", OpenCodeJSONValue.bool(true)) })
    input["command"] = .string("deploy")
    let request = permission(input: .object(input))
    #expect(lines(request, command: "deploy")?.first == "command: deploy")
    #expect(summary(request, command: "deploy").hasPrefix("command: deploy, "))
  }

  @Test func otherResourcesStayAheadOfTheArguments() {
    let scoped = permission(resources: ["prod"], input: .object(["note": .string("prod")]))
    #expect(lines(scoped) == ["prod", "note: prod"])
    #expect(summary(scoped) == "prod, note: prod")

    let mixed = permission(resources: ["prod", "*"], input: .object(["query": .string("select 1")]))
    #expect(lines(mixed) == ["prod", "*", "query: select 1"])
    #expect(summary(mixed) == "prod, *, query: select 1")
  }

  @Test func oversizedValuesAreBoundedWithoutDroppingOtherArguments() {
    let long = String(repeating: "x", count: OpenCodeToolBounds.textLimit + 10)
    let request = permission(input: .object(["body": .string(long), "to": .string("sam@example.com")]))
    let preview = String(repeating: "x", count: PermissionArguments.Limits.preview.value)
    let brief = String(repeating: "x", count: PermissionArguments.Limits.summary.value)
    #expect(lines(request) == ["body: \(preview)…", "to: sam@example.com"])
    #expect(summary(request) == "body: \(brief)…, to: sam@example.com")
  }

  @Test func manyLargeArgumentsStayWithinTheTotalBudget() throws {
    let long = String(repeating: "\u{1}", count: 5_000)
    let input = Dictionary(uniqueKeysWithValues: (0..<500).map {
      ("key\($0)" + String(repeating: "k", count: 500), OpenCodeJSONValue.string(long))
    })
    let request = permission(resources: [long], input: .object(input))

    for limits in [PermissionArguments.Limits.summary, .preview] {
      let arguments = try #require(PermissionArguments(request, command: long, limits: limits))
      #expect(arguments.rows.count == limits.rows + 1)
      #expect(arguments.rows.last?.text == "+\(502 - limits.rows) more")
      #expect(arguments.joined(", ").unicodeScalars.count <= limits.total)
      for row in arguments.rows {
        // Two quotes and an ellipsis may sit outside each cap.
        #expect((row.key?.unicodeScalars.count ?? 0) <= limits.key + 3)
        #expect(row.value.unicodeScalars.count <= limits.value + 3)
      }
    }
    #expect(summary(request, command: long).unicodeScalars.count <= PermissionArguments.Limits.summary.total)
  }

  @Test func largeAndDeepNestedValuesAreBounded() throws {
    let limits = PermissionArguments.Limits.preview
    let wide = OpenCodeJSONValue.array(Array(repeating: .string(String(repeating: "x", count: 100)), count: 1_000))
    var deep = OpenCodeJSONValue.null
    for _ in 0..<50 { deep = .object(["k": deep]) }
    let rows = try #require(PermissionArguments(permission(input: .object(["a": wide, "b": deep])), command: nil)).rows

    #expect(rows[0].value.hasSuffix("…"))
    #expect(rows[0].value.unicodeScalars.count <= limits.value + 1)
    #expect(rows[1].value == String(repeating: #"{"k":"#, count: 8) + "…" + String(repeating: "}", count: 8))
  }

  @Test func shrinkPassNeverGrowsValuesPastTheirCap() throws {
    let limits = PermissionArguments.Limits.summary
    let straddling = OpenCodeJSONValue.string(String(repeating: "x", count: 26) + "\u{202E}z")
    let request = permission(input: .object([
      "k1_12345678": straddling,
      "k2_12345678": straddling,
      "k3_12345678": straddling,
      "k4_12345678": straddling,
      "k5_12345678": straddling,
      "k6_12345678901": .string(String(repeating: ",", count: 40)),
      "k7_extra": .string("omitted"),
    ]))
    let arguments = try #require(PermissionArguments(request, command: nil, limits: limits))
    #expect(arguments.joined(", ").unicodeScalars.count <= limits.total)
    for row in arguments.rows {
      #expect(row.value.unicodeScalars.count <= limits.value + 3)
    }
  }

  @Test func requestsWithoutArgumentsKeepTheirCommandOrResources() {
    for input in [nil, .object([:]), .null, .string("raw")] as [OpenCodeJSONValue?] {
      let request = permission(action: "shell", resources: ["git status"], input: input)
      #expect(lines(request) == nil)
      #expect(PermissionSummary(permission: request, command: nil).text == "git status")
      #expect(PermissionSummary(permission: request, command: "git\nstatus -s").text == "git status -s")
    }
    #expect(PermissionSummary(permission: permission(input: .object([:])), command: nil).text == "*")
  }

  @Test func fileDiffsStillWin() {
    let request = OpenCodePermissionRequest(
      id: "per_1", sessionID: "ses_1", action: "edit", resources: ["App.swift"], save: ["*"],
      metadata: [
        "input": .object(["path": .string("App.swift")]),
        "files": .array([.object(["file": .string("App.swift"), "patch": .string("@@ -1 +1 @@\n-old\n+new")])]),
      ]
    )
    let summary = PermissionSummary(permission: request, command: nil)
    #expect(summary.text == "App.swift  +1 \u{2212}1")
    #expect(!summary.isCode)
  }

  @Test func permissionCopyTitlesSymbolsAndWildcardFiltering() {
    #expect(PermissionCopy.title(action: "shell", resourceCount: 1) == "Run this command?")
    #expect(PermissionCopy.title(action: "bash", resourceCount: 2) == "Run these commands?")
    #expect(PermissionCopy.title(action: "edit", resourceCount: 1) == "Edit this file?")
    #expect(PermissionCopy.title(action: "edit", resourceCount: 3) == "Edit these files?")
    #expect(PermissionCopy.title(action: "read", resourceCount: 1) == "Read this file?")
    #expect(PermissionCopy.title(action: "webfetch", resourceCount: 1) == "Fetch this URL?")
    #expect(PermissionCopy.title(action: "opencode_api", resourceCount: 1) == "Call the OpenCode API?")
    #expect(PermissionCopy.title(action: "external_directory", resourceCount: 1) == "Access this external directory?")
    #expect(PermissionCopy.title(action: "mail_compose", resourceCount: 1) == "Allow Mail compose?")

    #expect(PermissionCopy.resourceSymbol(for: "read") == "doc")
    #expect(PermissionCopy.resourceSymbol(for: "external_directory") == "folder")
    #expect(PermissionCopy.resourceSymbol(for: "webfetch") == "globe")
    #expect(PermissionCopy.resourceSymbol(for: "websearch") == "magnifyingglass")
    #expect(PermissionCopy.resourceSymbol(for: "mail_compose") == nil)

    // Bare wildcard hides on placeholder tools, stays on real scopes.
    let placeholder = permission(action: "mail_compose", resources: ["*"])
    #expect(PermissionCopy.visibleResources(for: placeholder).isEmpty)
    #expect(!PermissionPreview.hasContent(for: placeholder, command: nil))
    #expect(PermissionCopy.denySummary(for: placeholder, command: nil) == "Mail compose")

    let mcpWithArgs = permission(action: "mail_compose", resources: ["*"], input: .object(["to": .string("sam@example.com")]))
    #expect(PermissionPreview.hasContent(for: mcpWithArgs, command: nil))

    #expect(PermissionCopy.visibleResources(for: permission(action: "glob", resources: ["*"])) == ["*"])
    #expect(PermissionCopy.visibleResources(for: permission(action: "external_directory", resources: ["*"])) == ["*"])
    #expect(PermissionCopy.visibleResources(for: permission(action: "shell", resources: ["*"])) == ["*"])
    #expect(PermissionCopy.visibleResources(for: permission(action: "webfetch", resources: ["https://example.com"])) == ["https://example.com"])
  }
}
