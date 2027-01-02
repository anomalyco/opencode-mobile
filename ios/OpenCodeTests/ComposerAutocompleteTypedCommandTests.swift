import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// `/name` typed without choosing its chip, and how many rows list.
extension ComposerAutocompleteTests {
  private var knownCommands: [OpenCodeAutocompleteCommand] {
    ["review", "goal", "team/deploy"].map { OpenCodeAutocompleteCommand(name: $0) }
  }

  private func typedContext(server commands: [OpenCodeAutocompleteCommand]? = nil, loaded: Bool = true) -> SlashCommandResolver.Context {
    SlashCommandResolver.Context(
      catalog: SlashCommandCatalog(serverCommands: commands ?? knownCommands),
      catalogLoaded: loaded,
      availability: Dictionary(uniqueKeysWithValues: BuiltinSlashCommand.allCases.map { ($0, .available) }),
      sessionTitle: "Composer Autocomplete",
      isShared: false,
      hasUnsupportedContent: false,
      commandsAllowed: true,
      acceptsEmptySideQuestion: false
    )
  }

  @Test
  func typedCommandsResolveFromTheParsedName() {
    let cases = [
      ("/review", "review", ""),
      ("/review check main", "review", "check main"),
      ("  /review   check main  ", "review", "check main"),
      ("/goal\nship it", "goal", "ship it"),
      ("/team/deploy now", "team/deploy", "now"),
    ]
    for (draft, name, arguments) in cases {
      let decision = SlashCommandResolver.resolve(.send(text: draft, chips: []), in: typedContext())
      guard case let .executeServer(request) = decision else {
        Issue.record("Expected server command for \(draft), got \(decision)")
        continue
      }
      #expect(request.name == name)
      #expect(request.arguments == arguments)
      #expect(request.isPicked == false)
    }
  }

  @Test(arguments: [
    "/srv/foo", "/etc/hosts is missing", "/review/notes.md", "/reviewer", "/rev", "/review, please",
    "/unknown words", "/", "/ review", "//review", "please /review", "review",
  ])
  func pathsAndUnknownWordsStayMessages(draft: String) {
    #expect(SlashCommandResolver.resolve(.send(text: draft, chips: []), in: typedContext()) == .prompt)
  }

  @Test
  func aTypedServerCommandWinsItsSpellingAndBuiltinsKeepTheirs() {
    let builtinOnly = typedContext(server: [])
    let btw = SlashCommandResolver.resolve(.send(text: "/btw Why?", chips: []), in: builtinOnly)
    #expect(btw == .askSideQuestion(leadingQuote: "", question: "Why?"))
    let parsed = ParsedSlashCommand.parse("/btw Why?", chips: [])
    #expect(parsed?.spelling == "btw")
    #expect(parsed?.arguments == "Why?")
    #expect(parsed?.argumentsUTF16Offset == 5)

    let serverOwnsBtw = typedContext(server: [OpenCodeAutocompleteCommand(name: "btw")])
    let decision = SlashCommandResolver.resolve(.send(text: "/btw Why?", chips: []), in: serverOwnsBtw)
    guard case let .executeServer(request) = decision else {
      Issue.record("Expected the server's btw")
      return
    }
    #expect(request.name == "btw")
    #expect(request.arguments == "Why?")
    #expect(
      SlashCommandResolver.resolve(.send(text: "/side Why?", chips: []), in: serverOwnsBtw)
        == .askSideQuestion(leadingQuote: "", question: "Why?")
    )
  }

  @Test
  func aTypedCommandCarriesTheMentionsAfterIt() {
    let skill = OpenCodeAutocompleteSkill(id: "tidy", name: "tidy")
    let draft = " /review  use @tidy now"
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let chips = [chip(1, .skill(skill))]
    let decision = SlashCommandResolver.resolve(.send(text: draft, chips: chips), in: typedContext())
    guard case let .executeServer(request) = decision else {
      Issue.record("Expected server command")
      return
    }
    let execution = ComposerAutocompleteDraftResolution.commandExecution(
      name: request.name,
      arguments: request.arguments,
      argumentsUTF16Offset: request.argumentsUTF16Offset,
      draft: trimmed,
      chips: chips
    )
    let mentions = OpenCodeAutocompleteMentions(
      skills: [OpenCodeSkillMention(id: "tidy", mention: OpenCodeMention(text: "@tidy", start: 4, end: 9))]
    )
    #expect(execution == .init(name: "review", argumentsText: "use @tidy now", mentions: mentions))
  }

  @Test
  func aCommandChipRunsWithoutLoadedCommands() {
    let chosen = chip(1, .command(OpenCodeAutocompleteCommand(name: "other")))
    let decision = SlashCommandResolver.resolve(
      .send(text: "/other now", chips: [chosen]),
      in: typedContext(server: [], loaded: false)
    )
    guard case let .executeServer(request) = decision else {
      Issue.record("Expected the picked server command")
      return
    }
    #expect(request.name == "other")
    #expect(request.arguments == "now")
    #expect(request.isPicked)
  }

  private func typedStore(
    _ draft: String,
    calls: LockIsolated<[String]>,
    configure: (inout SessionFeature.State) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let commands = knownCommands
    let directory = session.directory
    let testServer = server
    return makeStore(exhaustive: false, configureState: {
      $0.draft = draft
      $0.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: directory)
      $0.autocomplete.commands = commands
      configure(&$0)
    }, configureDependencies: {
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
    })
  }

  @Test
  func sendingATypedCommandRunsIt() async {
    let calls = LockIsolated<[String]>([])
    let store = typedStore("/goal ship it", calls: calls)
    await store.send(.sendTapped)
    await store.receive(\.autocomplete.commandFinished)
    #expect(calls.value == ["command goal: ship it"])
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(arguments: ["/etc/hosts is missing", "/unknown words"])
  func sendingAnUnknownSlashWordSendsAMessage(draft: String) async {
    let calls = LockIsolated<[String]>([])
    let store = typedStore(draft, calls: calls)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt \(draft)"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aTypedCommandWithAnAttachmentKeepsTheAttachment() async {
    let calls = LockIsolated<[String]>([])
    let store = typedStore("/review this", calls: calls) {
      $0.pendingAttachments = [OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")]
    }
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt /review this"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aSideQuestionNamingACommandStaysASideQuestion() async {
    let calls = LockIsolated<[String]>([])
    let skill = OpenCodeAutocompleteSkill(id: "tidy", name: "tidy")
    let store = typedStore("/btw /review @tidy", calls: calls) {
      $0.autocomplete.chips = [chip(1, .skill(skill))]
    }
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == ["/review @tidy"])
    #expect(calls.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: - Row limits

  private func manyFiles(_ count: Int) -> [OpenCodeAutocompleteFile] {
    (0..<count).map {
      OpenCodeAutocompleteFile(relativePath: "src/file\($0).txt", absolutePath: "/work/src/file\($0).txt", directory: "/work")
    }
  }

  @Test
  func everyMatchingCommandLists() {
    let commands = (0..<30).map { OpenCodeAutocompleteCommand(name: "task\($0)") }
    let all = AutocompleteFuzzy.displayRows(mode: .command, query: "", skills: [], agents: [], files: [], commands: commands)
    #expect(all.map(\.title) == commands.map { "/\($0.name)" } + builtinSlashTitles)
    let matching = AutocompleteFuzzy.displayRows(mode: .command, query: "task", skills: [], agents: [], files: [], commands: commands)
    #expect(Set(matching.map(\.id)) == Set(commands.map { "server-command:\($0.name)" }))
  }

  @Test(arguments: ["", "file"])
  func upToFiftyFilesList(query: String) {
    let skills = (0..<12).map { OpenCodeAutocompleteSkill(id: "file-skill\($0)", name: "file-skill\($0)") }
    let rows = AutocompleteFuzzy.displayRows(
      mode: .mention, query: query, skills: skills, agents: [], files: manyFiles(60), commands: []
    )
    #expect(rows.filter { $0.kind == .skill }.count == 12)
    #expect(rows.filter { $0.kind == .file }.count == 50)
  }

  @Test
  func filesPastTheLimitAreRankedBeforeTheCut() {
    let best = OpenCodeAutocompleteFile(relativePath: "file", absolutePath: "/work/file", directory: "/work")
    let rows = AutocompleteFuzzy.displayRows(
      mode: .mention, query: "file", skills: [], agents: [], files: manyFiles(60) + [best], commands: []
    )
    #expect(rows.count == 50)
    #expect(rows.first?.id == "file:file")

    let late = OpenCodeAutocompleteFile(relativePath: "zebra.md", absolutePath: "/work/zebra.md", directory: "/work")
    let found = AutocompleteFuzzy.displayRows(
      mode: .mention, query: "zebra", skills: [], agents: [], files: manyFiles(60) + [late], commands: []
    )
    #expect(found.count == 50, "Files only the server matched fill the rest")
    #expect(found.first?.id == "file:zebra.md")
  }

  @Test(arguments: ["btw", "/btw"])
  func aServerCommandOwnsTheBtwSpelling(name: String) {
    let commands = [OpenCodeAutocompleteCommand(name: name), OpenCodeAutocompleteCommand(name: "review")]
    let rows = AutocompleteFuzzy.displayRows(
      mode: .command, query: "", skills: [], agents: [], files: [], commands: commands, builtins: [.sideQuestion]
    )
    #expect(rows.map(\.id) == ["server-command:btw", "server-command:review", "builtin-command:btw"])
    #expect(rows.first?.title == "/btw")
    #expect(rows.last?.title == "/side")
    #expect(rows.last?.payload == .builtin(.sideQuestion))
  }

  @Test
  func fileSearchAsksForFiftyFiles() async {
    let limits = LockIsolated<[Int]>([])
    let found = manyFiles(50)
    let store = makeStore(exhaustive: false, configureDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.findFiles = { _, _, _, limit in
        limits.withValue { $0.append(limit) }
        return found
      }
    })
    await store.send(\.binding.draft, "@")
    await store.receive(.autocomplete(.filesLoaded(generation: 1, directory: session.directory, query: "", files: found)))
    #expect(limits.value == [50])
    #expect(store.state.autocomplete.rows.count == 50)
    await store.skipInFlightEffects(strict: false)
  }
}
