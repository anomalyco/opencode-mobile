import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct SessionSettlementContextTests {
  private let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")

  private func session(_ id: String = "ses_sheet", title: String = "Sheet") -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title, projectID: "prj", directory: "/work/app",
      updatedAt: Date(timeIntervalSince1970: 100)
    )
  }

  @Test func settledOlderThanLastItemFallsBackToNewestWindowRead() async {
    let session = session()
    let modelJSON = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    let messageJSON = #"{"data":{"id":"msg_reply","type":"assistant",\#(modelJSON),"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":3000,"write":10}},"content":[{"type":"text","text":"Done"}]}}"#
    let windowJSON = #"{"data":[{"id":"msg_znewer","type":"assistant",\#(modelJSON),"tokens":{"input":6000,"output":800,"reasoning":200,"cache":{"read":500,"write":0}},"content":[{"type":"text","text":"Newer"}]}]}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_sheet/message/msg_reply":
        return .json(status: 200, body: messageJSON)
      case "GET /api/session/ses_sheet/message":
        return .json(status: 200, body: windowJSON)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let items: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done")),
      .assistantMarkdown(id: "msg_znewer-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Newer")),
    ]
    let store = TestStore(initialState: SessionFeature.State(server: fixture.server, session: session, cachedItems: items)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient = .liveValue
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .stepEnded(messageID: "msg_reply"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(store.state.contextUsage == .init(tokens: 7_500, model: self.model))
    #expect(store.state.contextNeedsRead == false)
    let messageReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message/msg_reply" }
    let windowReads = fixture.requests.filter {
      $0.path == "/api/session/ses_sheet/message" && $0.query?.contains("limit=8") == true
    }
    #expect(messageReads.count == 1)
    #expect(windowReads.count == 1)
    await store.skipReceivedActions()
  }

  @Test func settledZeroUsageClearsContextWithoutWindowRead() async {
    let session = session()
    let modelJSON = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    let messageJSON = #"{"data":{"id":"msg_reply","type":"assistant",\#(modelJSON),"tokens":{"input":0,"output":0,"reasoning":0,"cache":{"read":0,"write":0}},"content":[{"type":"text","text":"Done"}]}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_sheet/message/msg_reply":
        return .json(status: 200, body: messageJSON)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let reply: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done")),
    ]
    var initial = SessionFeature.State(server: fixture.server, session: session, cachedItems: reply)
    initial.contextUsage = .init(tokens: 9_000, model: model)
    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient = .liveValue
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Done"),
      .stepEnded(messageID: "msg_reply"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(store.state.contextUsage == nil)
    #expect(store.state.contextNeedsRead == false)
    let messageReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message/msg_reply" }
    let windowReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message" }
    #expect(messageReads.count == 1)
    #expect(windowReads.isEmpty)
    await store.skipReceivedActions()
  }

  @Test func settledAssistantWithoutModelFallsBackToNewestWindowRead() async {
    let session = session()
    let modelJSON = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    let messageJSON = #"{"data":{"id":"msg_reply","type":"assistant","tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":3000,"write":10}},"content":[{"type":"text","text":"Done"}]}}"#
    let windowJSON = #"{"data":[{"id":"msg_reply","type":"assistant",\#(modelJSON),"tokens":{"input":6000,"output":800,"reasoning":200,"cache":{"read":500,"write":0}},"content":[{"type":"text","text":"Done"}]}]}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_sheet/message/msg_reply":
        return .json(status: 200, body: messageJSON)
      case "GET /api/session/ses_sheet/message":
        return .json(status: 200, body: windowJSON)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let reply: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done")),
    ]
    let store = TestStore(initialState: SessionFeature.State(server: fixture.server, session: session, cachedItems: reply)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient = .liveValue
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Done"),
      .stepEnded(messageID: "msg_reply"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(store.state.contextUsage == .init(tokens: 7_500, model: self.model))
    let messageReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message/msg_reply" }
    let windowReads = fixture.requests.filter {
      $0.path == "/api/session/ses_sheet/message" && $0.query?.contains("limit=8") == true
    }
    #expect(messageReads.count == 1)
    #expect(windowReads.count == 1)
    await store.skipReceivedActions()
  }

  @Test func newerSettledStepDuringCoalescingStillReadsContext() async {
    let clock = TestClock()
    let session = session()
    let modelJSON = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    let firstJSON = #"{"data":{"id":"msg_m1","type":"assistant",\#(modelJSON),"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":3000,"write":10}},"content":[{"type":"text","text":"First"}]}}"#
    let secondJSON = #"{"data":{"id":"msg_m2","type":"assistant",\#(modelJSON),"tokens":{"input":6000,"output":800,"reasoning":200,"cache":{"read":500,"write":0}},"content":[{"type":"text","text":"Second"}]}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_sheet/message/msg_m1":
        return .json(status: 200, body: firstJSON)
      case "GET /api/session/ses_sheet/message/msg_m2":
        return .json(status: 200, body: secondJSON)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let first: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_m1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First")),
    ]
    let store = TestStore(initialState: SessionFeature.State(server: fixture.server, session: session, cachedItems: first)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient = .liveValue
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_m1", ordinal: 0, text: "First"),
      .stepEnded(messageID: "msg_m1"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_m1")))
    await clock.advance(by: .milliseconds(100))
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_m2", ordinal: 0, text: "Second"),
      .stepEnded(messageID: "msg_m2"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_m2")))
    await clock.advance(by: .milliseconds(100))
    await store.receive(\.refreshResponse)
    await store.receive(.refreshRequested(.settlement(messageID: "msg_m2")))
    await clock.advance(by: .milliseconds(200))
    await store.receive(\.refreshResponse)
    #expect(store.state.contextUsage == .init(tokens: 7_500, model: self.model))
    #expect(store.state.contextNeedsRead == false)
    let messageReads = fixture.requests.filter { $0.path.hasPrefix("/api/session/ses_sheet/message/") }
    let windowReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message" }
    #expect(messageReads.count == 2)
    #expect(windowReads.isEmpty)
    await store.skipReceivedActions()
  }
}
