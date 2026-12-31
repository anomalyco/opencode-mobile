import Foundation
import Testing
@testable import OpenCode

/// What a permission request says beyond its action and resources, parsed
/// once as it decodes.
struct PermissionDetailTests {
  private typealias Preview = OpenCodePermissionRequest.FilePreview
  private typealias Publish = OpenCodePermissionDetail.ArtifactPublish
  private typealias Automation = OpenCodePermissionAutomation

  private func permission(_ action: String, _ extra: String = "", resources: String = #"["*"]"#) throws -> OpenCodePermissionRequest {
    let json = #"{"id":"per_1","sessionID":"ses_1","action":"\#(action)","resources":\#(resources)\#(extra)}"#
    return try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(json.utf8))
  }

  private func permission(_ action: String, metadata: String, resources: String = #"["*"]"#) throws -> OpenCodePermissionRequest {
    try permission(action, #","metadata":\#(metadata)"#, resources: resources)
  }

  // MARK: Messages

  @Test func messagesDecodeTrimmed() throws {
    #expect(try permission("shell", #","message":"  Needs review\n""#).message == "Needs review")
    #expect(try permission("shell").message == nil)
  }

  @Test(arguments: [#""   ""#, #""""#, "null", "7", "true", "{}"])
  func blankOrUnreadableMessagesAreDropped(raw: String) throws {
    let request = try permission("shell", #","message":\#(raw)"#)
    #expect(request.message == nil)
    #expect(request.id == "per_1")
  }

  @Test func handoffRequestsKeepTheirOwnMessageBesideThePolicyMessage() throws {
    let handoff = try permission("handoff", #","message":"Ask first","metadata":{"message":" Fix the build\n","required":true}"#)
    #expect(handoff.message == "Ask first")
    #expect(handoff.handoffMessage == "Fix the build")
    #expect(try permission("handoff", metadata: #"{"message":"  "}"#).handoffMessage == nil)
    #expect(try permission("handoff", metadata: #"{"message":true}"#).handoffMessage == nil)
    #expect(try permission("shell", metadata: #"{"message":"Fix the build"}"#).handoffMessage == nil)
  }

  // MARK: File previews

  @Test func everyEditedFileDecodes() throws {
    let files = #"[{"file":"a.ts","patch":"+a"},{"file":"empty.ts","patch":""},"bad",{"file":"b.ts","patch":"+b"},{"file":"c.ts","patch":"+c"}]"#
    let request = try permission("edit", metadata: #"{"files":\#(files)}"#, resources: #"["a.ts","empty.ts","b.ts","c.ts"]"#)
    #expect(request.filePreviews == [
      Preview(file: "a.ts", patch: "+a"),
      Preview(file: "b.ts", patch: "+b"),
      Preview(file: "c.ts", patch: "+c"),
    ])
    #expect(request.filePreview?.file == "a.ts")
    #expect(request.filePreview?.patch == "+a")

    let later = try permission("edit", metadata: #"{"files":[{"file":"empty.ts","patch":""},{"file":"b.ts","patch":"+b"}]}"#)
    #expect(later.filePreview?.file == "b.ts")

    #expect(try permission("edit").filePreviews.isEmpty)
    #expect(try permission("edit", metadata: #"{"files":{}}"#).filePreview == nil)
  }

  private func names(_ files: String, _ resources: String) throws -> [String] {
    try permission("edit", metadata: #"{"files":\#(files)}"#, resources: resources).filePreviews.map(\.file)
  }

  @Test func unnamedEditsBorrowAResourceOnlyWhenItIsUnambiguous() throws {
    let one = #"[{"patch":"+a"}]"#
    let two = #"[{"patch":"+a"},{"patch":"+b"}]"#
    #expect(try names(one, #"["a.ts"]"#) == ["a.ts"])
    #expect(try names(#"[{"file":"","patch":"+a"}]"#, #"["a.ts"]"#) == ["a.ts"])
    #expect(try names(#"[{"file":"  ","patch":"+a"}]"#, #"["a.ts"]"#) == ["a.ts"])
    #expect(try names(#"[{"file":"b.ts","patch":"+b"},{"patch":"+a"}]"#, #"["a.ts","b.ts"]"#) == ["b.ts", "a.ts"])

    #expect(try names(one, #"["*"]"#) == [""])
    #expect(try names(one, #"["src/*"]"#) == [""])
    #expect(try names(one, "[]") == [""])
    #expect(try names(one, #"["a.ts","b.ts"]"#) == [""])
    #expect(try names(two, #"["a.ts"]"#) == ["", ""])
    #expect(try names(two, #"["a.ts","b.ts"]"#) == ["", ""])
    #expect(try names(#"[{"file":"other.ts","patch":"+o"},{"patch":"+a"}]"#, #"["a.ts"]"#) == ["other.ts", ""])
  }

  // MARK: Automation

  private func automation(_ fields: String, action: String = "shell") throws -> Automation {
    let request = try permission(action, metadata: #"{"automation":"nightly","unattended":true\#(fields)}"#)
    return try #require(request.automation)
  }

  @Test func unattendedAutomationGrantsDecodeTheirTriggerAndWork() throws {
    let shell = try automation(#","trigger":{"type":"every","every":"1 hour","tz":"UTC"},"command":"git status""#)
    #expect(shell == Automation(name: "nightly", trigger: .every("1 hour", timeZone: "UTC"), work: .shell("git status")))

    let code = try automation(
      #","trigger":{"type":"cron","cron":"0 9 * * *"},"code":"return 1","tools":["acme.demo","","  ",7]"#,
      action: "external_directory"
    )
    #expect(code == Automation(name: "nightly", trigger: .cron("0 9 * * *"), work: .code("return 1", tools: ["acme.demo"])))

    #expect(try automation(#","trigger":{"type":"at","at":"2026-10-27T09:00"}"#).trigger == .at("2026-10-27T09:00"))
    let event = try automation(#","trigger":{"type":"event","server":"acme","event":"demo.done","args":{"id":"1"}}"#)
    #expect(event.trigger == .event(server: "acme", event: "demo.done", args: ["id": .string("1")]))
    #expect(try automation(#","trigger":{"type":"event","server":"acme"}"#).trigger == nil)
    #expect(try automation(#","trigger":{"type":"later"}"#) == Automation(name: "nightly"))

    #expect(try permission("shell", metadata: #"{"automation":"nightly","unattended":false,"command":"ls"}"#).automation == nil)
    #expect(try permission("shell", metadata: #"{"automation":"nightly","unattended":"true"}"#).automation == nil)
    #expect(try permission("opencode_watch_mcp_event", metadata: #"{"automation":"watch"}"#).automation == nil)
  }

  @Test func unattendedGrantsKeepTheirActionsDetail() throws {
    let grant = #"{"automation":"nightly","unattended":true,"title":"Plan","provider":"acme","destination":"acme:plan","visibility":"public"}"#
    let outside = try permission("external_directory", metadata: grant)
    #expect(outside.automation?.name == "nightly")
    #expect(outside.detail == .externalDirectory(.anywhere))

    let publish = try permission("artifact_publish", metadata: grant)
    #expect(publish.automation?.name == "nightly")
    #expect(publish.detail == .artifactPublish(Publish(title: "Plan", provider: "acme", destination: "acme:plan", visibility: .public)))
  }

  @Test(arguments: ["", #""automation":null,"#, #""automation":7,"#, #""automation":"","#, #""automation":"   ","#])
  func unattendedGrantsWithoutANameStayUnattended(name: String) throws {
    let rest = #""unattended":true,"trigger":{"type":"every","every":"1 hour"},"command":"git status""#
    let request = try permission("shell", metadata: "{\(name)\(rest)}")
    #expect(request.automation == Automation(name: nil, trigger: .every("1 hour"), work: .shell("git status")))
  }

  @Test func automationNamesAreTrimmed() throws {
    #expect(try permission("shell", metadata: #"{"automation":" nightly ","unattended":true}"#).automation?.name == "nightly")
  }

  // MARK: Detail

  private func publish(_ visibility: String) throws -> OpenCodePermissionDetail? {
    try permission(
      "artifact_publish",
      metadata: #"{"title":"Plan","provider":"acme","destination":"acme:plan","visibility":"\#(visibility)"}"#
    ).detail
  }

  @Test func artifactPublishRequestsDecodeWhereTheyPublish() throws {
    let cases: [(String, Publish.Visibility)] = [("local", .local), ("private", .private), ("public", .public), ("team", .unknown("team"))]
    for (raw, visibility) in cases {
      #expect(try publish(raw) == .artifactPublish(Publish(title: "Plan", provider: "acme", destination: "acme:plan", visibility: visibility)))
    }
  }

  @Test func artifactPublishRequestsKeepWhicheverFieldsTheyHave() throws {
    let partial = try permission("artifact_publish", metadata: #"{"title":"  ","destination":"acme:plan","visibility":"public"}"#)
    #expect(partial.detail == .artifactPublish(Publish(destination: "acme:plan", visibility: .public)))
    let titled = try permission("artifact_publish", metadata: #"{"title":"Plan","visibility":""}"#)
    #expect(titled.detail == .artifactPublish(Publish(title: "Plan")))
    #expect(try permission("artifact_publish", metadata: #"{"title":" "}"#).detail == nil)
    #expect(try permission("artifact_publish").detail == nil)
  }

  @Test(arguments: [#"["*"]"#, #"["/opt/a/*","*"]"#, #"["*","/opt/a/*"]"#, #"["*","*"]"#])
  func anyWildcardReachesAnywhereOutsideTheProject(resources: String) throws {
    #expect(try permission("external_directory", resources: resources).detail == .externalDirectory(.anywhere))
  }

  @Test func externalDirectoryRequestsDecodeTheirScope() throws {
    let scoped = try permission("external_directory", resources: #"["/opt/a/*","/opt/b/*"]"#)
    #expect(scoped.detail == .externalDirectory(.within(["/opt/a/*", "/opt/b/*"])))
    #expect(try permission("external_directory", resources: "[]").detail == nil)
    #expect(try permission("shell").detail == nil)
  }
}
