import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// The app's own `/` commands, the scoped catalog and the shared resolver.
extension ComposerAutocompleteTests {
  var builtinSlashTitles: [String] {
    ["/new", "/compact", "/model", "/btw", "/feedback", "/rename"]
  }

  private func scope() -> SlashCommandScope {
    SlashCommandScope(server: server, directory: session.directory)
  }

  private func slashRows(
    _ query: String = "",
    server names: [String] = [],
    builtins: [BuiltinSlashCommand] = BuiltinSlashCommand.allCases
  ) -> [AutocompleteItem] {
    AutocompleteFuzzy.displayRows(
      mode: .command, query: query, skills: [], agents: [], files: [],
      commands: names.map { OpenCodeAutocompleteCommand(name: $0) }, builtins: builtins
    )
  }

  private func resolverContext(
    server names: [String] = [],
    loaded: Bool = true,
    sessionTitle: String = "Composer Autocomplete",
    isShared: Bool = false,
    hasUnsupportedContent: Bool = false,
    commandsAllowed: Bool = true,
    availability: [BuiltinSlashCommand: SlashCommandAvailability]? = nil
  ) -> SlashCommandResolver.Context {
    SlashCommandResolver.Context(
      catalog: SlashCommandCatalog(serverCommands: names.map { OpenCodeAutocompleteCommand(name: $0) }),
      catalogLoaded: loaded,
      availability: availability
        ?? Dictionary(uniqueKeysWithValues: BuiltinSlashCommand.allCases.map { ($0, .available) }),
      sessionTitle: sessionTitle,
      isShared: isShared,
      hasUnsupportedContent: hasUnsupportedContent,
      commandsAllowed: commandsAllowed,
      acceptsEmptySideQuestion: false
    )
  }

  private func send(
    _ text: String,
    in context: SlashCommandResolver.Context,
    chips: [ComposerAutocompleteChip] = []
  ) -> SlashCommandDecision {
    SlashCommandResolver.resolve(.send(text: text, chips: chips), in: context)
  }

  private func builtinStore(
    _ draft: String,
    server names: [String] = [],
    loaded: Bool = true,
    calls: LockIsolated<[String]> = LockIsolated([]),
    configure: (inout SessionFeature.State) -> Void = { _ in },
    dependencies: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let directory = session.directory
    let testServer = server
    return makeStore(exhaustive: false, configureState: {
      $0.draft = draft
      if loaded {
        $0.autocomplete.loadedCommandsScope = SlashCommandScope(server: testServer, directory: directory)
        $0.autocomplete.commands = names.map { OpenCodeAutocompleteCommand(name: $0) }
      }
      configure(&$0)
    }, configureDependencies: {
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
      dependencies(&$0)
    })
  }

  // MARK: - Command table, rows and precedence

  @Test
  func theSixCommandsKeepTheirKindsAndAliases() {
    #expect(BuiltinSlashCommand.allCases.map(\.name) == ["new", "compact", "model", "btw", "feedback", "rename"])
    #expect(BuiltinSlashCommand.allCases.filter { $0.kind == .action } == [.newSession, .compact])
    #expect(BuiltinSlashCommand.allCases.filter { $0.kind == .destination } == [.model, .feedback])
    #expect(BuiltinSlashCommand.allCases.filter { $0.kind == .input } == [.sideQuestion, .rename])
    #expect(BuiltinSlashCommand.sideQuestion.aliases == ["side"])
    #expect(BuiltinSlashCommand.allCases.allSatisfy { !$0.title.isEmpty && !$0.description.isEmpty })
  }

  @Test
  func serverCommandsComeFirstAndEmptyServerListStillShowsBuiltins() {
    #expect(slashRows().map(\.title) == builtinSlashTitles)
    let rows = slashRows(server: ["review", "compact"])
    #expect(rows.map(\.title) == ["/review", "/compact", "/new", "/model", "/btw", "/feedback", "/rename"])
    #expect(rows.map(\.id) == [
      "server-command:review", "server-command:compact",
      "builtin-command:new", "builtin-command:model", "builtin-command:btw",
      "builtin-command:feedback", "builtin-command:rename",
    ])
    #expect(rows.first?.payload == .command(OpenCodeAutocompleteCommand(name: "review")))
    #expect(rows.first { $0.payload == .builtin(.sideQuestion) }?.id == "builtin-command:btw")
  }

  @Test
  func anEmptyServerListStillOpensTheSlashList() async {
    let expectedScope = scope()
    let store = makeStore(exhaustive: false, configureDependencies: {
      $0.feedback.isAvailable = { true }
      $0.openCodeClient.commands = { _, _ in [] }
    })
    await store.send(\.binding.draft, "/")
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [])))
    #expect(store.state.autocomplete.isOpen)
    #expect(store.state.autocomplete.rows.map(\.title) == builtinSlashTitles)
  }

  @Test
  func serverPrecedenceIsPerSpellingAndTheSideAliasStaysReachable() {
    let btwServer = slashRows(server: ["btw"])
    #expect(btwServer.map(\.title) == ["/btw", "/new", "/compact", "/model", "/side", "/feedback", "/rename"])
    #expect(btwServer.map(\.id) == [
      "server-command:btw", "builtin-command:new", "builtin-command:compact", "builtin-command:model",
      "builtin-command:btw", "builtin-command:feedback", "builtin-command:rename",
    ])
    #expect(btwServer.first?.payload == .command(OpenCodeAutocompleteCommand(name: "btw")))
    #expect(btwServer.first { $0.id == "builtin-command:btw" }?.title == "/side")

    let btwOwned = resolverContext(server: ["btw"])
    #expect(
      send("/btw Why?", in: btwOwned)
        == .executeServer(.init(name: "btw", arguments: "Why?", argumentsUTF16Offset: 5, isPicked: false))
    )
    #expect(send("/side Why?", in: btwOwned) == .askSideQuestion(leadingQuote: "", question: "Why?"))

    let sideOwned = resolverContext(server: ["side"])
    #expect(
      send("/side Why?", in: sideOwned)
        == .executeServer(.init(name: "side", arguments: "Why?", argumentsUTF16Offset: 6, isPicked: false))
    )
    #expect(send("/btw Why?", in: sideOwned) == .askSideQuestion(leadingQuote: "", question: "Why?"))

    let bothOwned = resolverContext(server: ["btw", "side"])
    #expect(send("/btw Why?", in: bothOwned) == .executeServer(.init(name: "btw", arguments: "Why?", argumentsUTF16Offset: 5, isPicked: false)))
    #expect(send("/side Why?", in: bothOwned) == .executeServer(.init(name: "side", arguments: "Why?", argumentsUTF16Offset: 6, isPicked: false)))
    let bothRows = slashRows(server: ["btw", "side"])
    #expect(!bothRows.contains { $0.payload == .builtin(.sideQuestion) })
  }

  @Test
  func catalogLookupAndRowsShareOneSpellingIndex() {
    let catalog = SlashCommandCatalog(serverCommands: [OpenCodeAutocompleteCommand(name: "btw")])
    #expect(catalog.definition(forSpelling: "btw")?.id == "server-command:btw")
    #expect(catalog.definition(forSpelling: "side")?.id == "builtin-command:btw")
    #expect(catalog.definition(forSpelling: "rename")?.id == "builtin-command:rename")
    #expect(catalog.definition(forSpelling: "unknown") == nil)
    #expect(catalog.definition(forID: "server-command:btw")?.source == .server(OpenCodeAutocompleteCommand(name: "btw")))
    #expect(catalog.definition(forID: "builtin-command:btw")?.spellings == ["side"])
  }

  // MARK: - Parsing and pure resolution

  @Test
  func typedServerCommandsAndPathsResolveFromTheParsedName() {
    let context = resolverContext(server: ["review", "goal", "team/deploy"])
    let cases = [
      ("/review", "review", ""),
      ("/review check main", "review", "check main"),
      ("  /review   check main  ", "review", "check main"),
      ("/goal\nship it", "goal", "ship it"),
      ("/team/deploy now", "team/deploy", "now"),
    ]
    for (draft, name, arguments) in cases {
      let decision = send(draft, in: context)
      guard case let .executeServer(request) = decision else {
        Issue.record("Expected server command for \(draft), got \(decision)")
        continue
      }
      #expect(request.name == name)
      #expect(request.arguments == arguments)
      #expect(request.isPicked == false)
    }

    for draft in [
      "/srv/foo", "/etc/hosts is missing", "/review/notes.md", "/reviewer", "/rev", "/review, please",
      "/unknown words", "/", "/ review", "//review", "please /review", "review",
      "/model now", "/compact now", "/new later", "/feedback please",
    ] {
      #expect(send(draft, in: context) == .prompt, "\(draft) stays a message")
    }

    #expect(send("/model", in: context) == .open(.modelPicker))
    #expect(send("/feedback", in: context) == .open(.feedback))
    #expect(send("/compact", in: context) == .run(.compact))
    #expect(send("/new", in: context) == .run(.newSession))
    #expect(send("/rename Plans", in: context) == .run(.rename(currentTitle: "Composer Autocomplete", title: "Plans")))
    #expect(send("/rename", in: context) == .open(.renamePrompt(currentTitle: "Composer Autocomplete")))
    #expect(send("/btw", in: context) == .keep(reason: "Add a question after /btw"))
    #expect(send("/side", in: context) == .keep(reason: "Add a question after /side"))
  }

  @Test
  func coldCatalogWaitsForTypedNamesButNotForPickedChips() {
    let unloaded = resolverContext(server: [], loaded: false)
    #expect(send("/rename Secret", in: unloaded) == .waitForCatalog)
    #expect(send("  /tmp/foo", in: unloaded) == .waitForCatalog)
    #expect(send("/btw Why?", in: unloaded) == .waitForCatalog)

    let serverChip = chip(21, .command(OpenCodeAutocompleteCommand(name: "review")))
    #expect(
      send("/review check", in: unloaded, chips: [serverChip])
        == .executeServer(.init(name: "review", arguments: "check", argumentsUTF16Offset: 8, isPicked: true))
    )
    let builtinChip = chip(22, .builtin(.sideQuestion))
    #expect(send("/btw Why?", in: unloaded, chips: [builtinChip]) == .askSideQuestion(leadingQuote: "", question: "Why?"))
  }

  @Test
  func pickedChipIdentityOutlivesCatalogChanges() {
    let serverChip = chip(31, .command(OpenCodeAutocompleteCommand(name: "compact")))
    let serverContext = resolverContext(server: [])
    #expect(
      send("/compact now", in: serverContext, chips: [serverChip])
        == .executeServer(.init(name: "compact", arguments: "now", argumentsUTF16Offset: 9, isPicked: true))
    )
    let builtinChip = chip(32, .builtin(.sideQuestion))
    let shadowed = resolverContext(server: ["btw"])
    #expect(send("/btw Why?", in: shadowed, chips: [builtinChip]) == .askSideQuestion(leadingQuote: "", question: "Why?"))
  }

  @Test
  func leadingQuoteOnlyStandsAheadOfSideQuestion() {
    let context = resolverContext(server: ["review"])
    #expect(
      send("> One\n> Two\n\n/btw Why?", in: context)
        == .askSideQuestion(leadingQuote: "> One\n> Two\n\n", question: "Why?")
    )
    #expect(send("> One\n\n/rename Plans", in: context) == .prompt)
    #expect(send("> One\n\n/review now", in: context) == .prompt)
    #expect(send("> One\n\n/compact", in: context) == .prompt)
  }

  @Test
  func shareGuardAndUnsupportedContentSendPrompts() {
    let shared = resolverContext(isShared: true)
    #expect(send("/btw Why?", in: shared) == .prompt)
    #expect(send("/side Why?", in: shared) == .prompt)
    #expect(send("/new", in: shared) == .prompt)
    #expect(send("/rename Plans", in: shared) == .prompt)
    let withContent = resolverContext(server: ["review"], hasUnsupportedContent: true)
    #expect(send("/review now", in: withContent) == .prompt)
    let chip = chip(41, .command(OpenCodeAutocompleteCommand(name: "review")))
    #expect(send("/review now", in: withContent, chips: [chip]) == .prompt)
  }

  @Test
  func pickedRowsRunOnlyWhenDeliberate() {
    let rename = AutocompleteItem(id: "builtin-command:rename", kind: .command, title: "/rename", label: "Rename session", searchText: "", payload: .builtin(.rename))
    let compact = AutocompleteItem.builtin(.compact)
    let context = resolverContext()
    #expect(SlashCommandResolver.resolve(.pick(compact, deliberate: false), in: context) == .fill(.builtin(.compact)))
    #expect(SlashCommandResolver.resolve(.pick(compact, deliberate: true), in: context) == .run(.compact))
    #expect(
      SlashCommandResolver.resolve(.pick(rename, deliberate: true), in: context)
        == .open(.renamePrompt(currentTitle: "Composer Autocomplete"))
    )
    #expect(SlashCommandResolver.resolve(.pick(rename, deliberate: false), in: context) == .fill(.builtin(.rename)))
    let server = AutocompleteItem.command(OpenCodeAutocompleteCommand(name: "review"))
    #expect(
      SlashCommandResolver.resolve(.pick(server, deliberate: true), in: context)
        == .fill(.server(OpenCodeAutocompleteCommand(name: "review")))
    )
    let unavailable = resolverContext(availability: [.compact: .unavailable("Wait for the current session action to finish")])
    #expect(
      SlashCommandResolver.resolve(.pick(compact, deliberate: true), in: unavailable)
        == .keep(reason: "Wait for the current session action to finish")
    )
  }

  // MARK: - Running the six commands

  @Test
  func renameOpensThePromptWhenBareOrPickedAndRenamesDirectlyWithATitle() async {
    let calls = LockIsolated<[String]>([])
    let bare = builtinStore("/rename", calls: calls, dependencies: {
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
    })
    await bare.send(.sendTapped)
    await bare.skipInFlightEffects(strict: false)
    #expect(bare.state.draft.isEmpty)
    #expect(bare.state.sessionSheet?.isRenaming == true)
    #expect(bare.state.sessionSheet?.renameDraft == session.title)
    #expect(bare.state.sessionSheet?.renameOriginalTitle == session.title)
    #expect(calls.value.isEmpty)

    let picked = builtinStore("/r", calls: calls, dependencies: {
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
    })
    await picked.send(.autocomplete(.caretChanged(nil)))
    await picked.send(.autocomplete(.rowChosen("builtin-command:rename")))
    await picked.skipInFlightEffects(strict: false)
    #expect(picked.state.draft.isEmpty)
    #expect(picked.state.sessionSheet?.isRenaming == true)
    #expect(calls.value.isEmpty)

    let direct = builtinStore("/rename  Launch plan ", calls: calls, dependencies: {
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append(title) } }
    })
    await direct.send(.sendTapped)
    await direct.receive(\.familySessionRenamed)
    #expect(calls.value == ["Launch plan"])
    #expect(direct.state.session?.title == "Launch plan")
    #expect(direct.state.sessionSheet?.isRenaming == false)
  }

  @Test
  func compactRunsOnExactSendAndDeliberatePickButNotFuzzyConfirm() async {
    let typedCalls = LockIsolated<[String]>([])
    let typed = builtinStore("/compact", calls: typedCalls, dependencies: {
      $0.openCodeClient.compactSession = { _, _ in typedCalls.withValue { $0.append("compact") } }
    })
    await typed.send(.sendTapped)
    await typed.receive(\.sessionSheet.delegate.compacted)
    #expect(typedCalls.value == ["compact"])
    #expect(typed.state.draft.isEmpty)

    let fuzzyCalls = LockIsolated<[String]>([])
    let fuzzy = builtinStore("/c", calls: fuzzyCalls, dependencies: {
      $0.openCodeClient.compactSession = { _, _ in fuzzyCalls.withValue { $0.append("compact") } }
    })
    await fuzzy.send(.autocomplete(.caretChanged(nil)))
    #expect(fuzzy.state.autocomplete.selectedRowID == "builtin-command:compact")
    await fuzzy.send(.autocomplete(.confirmSelection))
    #expect(fuzzy.state.draft == "/compact ")
    #expect(fuzzy.state.autocomplete.chips.map(\.item.id) == ["builtin-command:compact"])
    #expect(fuzzyCalls.value.isEmpty)
    await fuzzy.send(.sendTapped)
    await fuzzy.receive(\.sessionSheet.delegate.compacted)
    #expect(fuzzyCalls.value == ["compact"])
    await typed.skipInFlightEffects(strict: false)
    await fuzzy.skipInFlightEffects(strict: false)
  }

  @Test
  func fuzzyConfirmOfNewFillsItsChipWithoutOpeningADraft() async {
    let store = builtinStore("/n")
    await store.send(.autocomplete(.caretChanged(nil)))
    #expect(store.state.autocomplete.selectedRowID == "builtin-command:new")
    await store.send(.autocomplete(.confirmSelection))
    #expect(store.state.draft == "/new ")
    #expect(store.state.autocomplete.chips.map(\.item.id) == ["builtin-command:new"])
  }

  @Test
  func modelAndFeedbackOpenTheirExistingDestinations() async {
    let quote = ComposerQuote(id: "q1", text: "One")
    let model = builtinStore("/model", configure: { $0.pendingQuotes = [quote] }, dependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [], defaultModel: nil) }
    })
    await model.send(.sendTapped)
    await model.receive(\.modelsResponse.success)
    #expect(model.state.activePicker == .model)
    #expect(model.state.draft.isEmpty)
    #expect(model.state.pendingQuotes == [quote])

    let feedback = builtinStore("/feedback", dependencies: {
      $0.feedback.isAvailable = { true }
    })
    await feedback.send(.sendTapped)
    await feedback.receive(\.delegate.sendFeedback)
    #expect(feedback.state.draft.isEmpty)
  }

  @Test
  func newAsksHomeForADraftAndHomeKeepsItDuringAnOutage() async {
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    home.sessionDetail?.draft = "/new"
    home.sessionDetail?.autocomplete.loadedCommandsScope = scope()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.sendTapped)))
    await store.receive(\.sessionDetail.presented.delegate.newSession)
    #expect(store.state.sessionDetail?.isDraft == true)
    await store.skipInFlightEffects(strict: false)

    let log = LockIsolated<[String]>([])
    var offline = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    offline.connectionStatus = .disconnected
    offline.sessionDetail = offline.makeDetail(for: session, cachedItems: [])
    offline.sessionDetail?.draft = "/new"
    offline.sessionDetail?.autocomplete.loadedCommandsScope = scope()
    let offlineStore = TestStore(initialState: offline) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.haptics = .recording(log)
    }
    offlineStore.exhaustivity = .off(showSkippedAssertions: false)
    await offlineStore.send(.sessionDetail(.presented(.sendTapped)))
    await offlineStore.receive(\.sessionDetail.presented.delegate.newSession)
    #expect(offlineStore.state.sessionDetail?.session?.id == session.id)
    #expect(offlineStore.state.sessionDetail?.draft == "/new")
    #expect(offlineStore.state.sessionDetail?.dictationError == "You’re offline")
    #expect(log.value == ["error"])
    await offlineStore.skipInFlightEffects(strict: false)
  }

  // MARK: - Server precedence on send

  @Test
  func aServerCommandOwnsItsSpelling() async {
    let calls = LockIsolated<[String]>([])
    let compact = builtinStore("/compact", server: ["compact"], calls: calls, dependencies: {
      $0.openCodeClient.compactSession = { _, _ in Issue.record("The server's command runs") }
    })
    await compact.send(.sendTapped)
    await compact.receive(\.autocomplete.commandFinished)
    #expect(calls.value == ["command compact: "])
    await compact.skipInFlightEffects(strict: false)

    let btw = builtinStore("/btw Why?", server: ["btw"], calls: calls)
    await btw.send(.sendTapped)
    await btw.receive(\.autocomplete.commandFinished)
    #expect(calls.value == ["command compact: ", "command btw: Why?"])
    #expect(btw.state.sideQuestions.isEmpty)
    await btw.skipInFlightEffects(strict: false)

    let side = builtinStore("/side Why?", server: ["btw"], calls: calls)
    await side.send(.sendTapped)
    #expect(side.state.sideQuestions.map(\.question) == ["Why?"])
    #expect(calls.value == ["command compact: ", "command btw: Why?"])
    await side.skipInFlightEffects(strict: false)
  }

  @Test
  func aPickedBuiltinOutlivesAServerCommandOfItsName() async {
    let calls = LockIsolated<[String]>([])
    let renameChip = chip(51, .builtin(.rename))
    let rename = builtinStore("/rename Plans", server: ["rename"], calls: calls, configure: {
      $0.autocomplete.chips = [renameChip]
    }, dependencies: {
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
    })
    await rename.send(.sendTapped)
    await rename.receive(\.familySessionRenamed)
    #expect(calls.value == ["rename Plans"])
    await rename.skipInFlightEffects(strict: false)

    let btwChip = chip(52, .builtin(.sideQuestion))
    let side = builtinStore("/btw Plans", server: ["btw"], calls: calls, configure: {
      $0.autocomplete.chips = [btwChip]
    })
    await side.send(.sendTapped)
    #expect(side.state.sideQuestions.map(\.question) == ["Plans"])
    #expect(calls.value == ["rename Plans"])
    await side.skipInFlightEffects(strict: false)
  }

  // MARK: - Scoped catalog

  @Test
  func pastedCommandWaitsForTheCatalogAndThenRunsTheServersCommand() async {
    let gate = AsyncStream<Void>.makeStream()
    let calls = LockIsolated<[String]>([])
    let expectedScope = scope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "  /rename Secret"
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return [OpenCodeAutocompleteCommand(name: "rename")]
      }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "  /rename Secret")
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    #expect(store.state.autocomplete.loadingCommandsScope == expectedScope)
    #expect(calls.value.isEmpty)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [OpenCodeAutocompleteCommand(name: "rename")])))
    await store.receive(\.autocomplete.commandFinished)
    #expect(calls.value == ["command rename: Secret"])
    #expect(store.state.draft.isEmpty)
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func pastedCommandWithoutServerNameResolvesLocallyAfterTheCatalogLoads() async {
    let gate = AsyncStream<Void>.makeStream()
    let calls = LockIsolated<[String]>([])
    let expectedScope = scope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "  /rename Secret"
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return []
      }
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "  /rename Secret")
    #expect(calls.value.isEmpty)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [])))
    await store.receive(\.familySessionRenamed)
    #expect(calls.value == ["rename Secret"])
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func catalogFailureKeepsTheDraftAndExplains() async {
    let calls = LockIsolated<[String]>([])
    let log = LockIsolated<[String]>([])
    let expectedScope = scope()
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/rename Secret"
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "offline")
      }
      $0.openCodeClient.renameSession = { _, _, title in calls.withValue { $0.append("rename \(title)") } }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
      $0.haptics = .recording(log)
    })
    await store.send(.sendTapped)
    await store.receive(.autocomplete(.commandsFailed(scope: expectedScope)))
    #expect(store.state.draft == "/rename Secret")
    #expect(store.state.dictationError == "Couldn’t check commands")
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(calls.value.isEmpty)
    #expect(log.value == ["error"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func switchingDraftProjectInvalidatesTheCommandCatalog() async {
    let gate = AsyncStream<Void>.makeStream()
    let first = OpenCodeProject(id: "p1", name: "one", directory: "/work/one")
    let second = OpenCodeProject(id: "p2", name: "two", directory: "/work/two")
    var draft = SessionFeature.State(server: server, draftProject: first, projects: [first, second])
    draft.draft = "/"
    draft.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    draft.autocomplete.loadedCommandsScope = SlashCommandScope(server: server, directory: first.directory)
    draft.autocomplete.commands = [OpenCodeAutocompleteCommand(name: "review")]
    draft.recomputeAutocompleteRows()
    #expect(draft.autocomplete.rows.contains { $0.id == "server-command:review" })
    let store = TestStore(initialState: draft) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.feedback.isAvailable = { true }
      $0.openCodeClient.commands = { _, directory in
        if directory == second.directory {
          for await _ in gate.stream { break }
        }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.draftProjectTapped(second))
    #expect(store.state.draftProject?.id == "p2")
    #expect(store.state.autocomplete.commands.isEmpty)
    #expect(store.state.autocomplete.loadedCommandsScope == nil)
    #expect(!store.state.autocomplete.rows.contains { $0.id == "server-command:review" })
    #expect(store.state.autocomplete.rows.map(\.title) == ["/model", "/feedback"])
    gate.continuation.yield()
    gate.continuation.finish()
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func commandUpdatedClearsAndReloadsTheCurrentScopesCatalog() async {
    let gate = AsyncStream<Void>.makeStream()
    let expectedScope = scope()
    var initial = SessionFeature.State(
      server: server, session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initial.draft = "/"
    initial.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/")
    initial.autocomplete.loadedCommandsScope = expectedScope
    initial.autocomplete.commands = [OpenCodeAutocompleteCommand(name: "review")]
    initial.recomputeAutocompleteRows()
    #expect(initial.autocomplete.rows.first?.id == "server-command:review")
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.feedback.isAvailable = { true }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.catalogChanged(.commands))
    #expect(store.state.autocomplete.commands.isEmpty)
    #expect(store.state.autocomplete.loadedCommandsScope == nil)
    #expect(store.state.autocomplete.loadingCommandsScope == expectedScope)
    #expect(store.state.autocomplete.rows.map(\.title) == builtinSlashTitles)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [])))
    #expect(store.state.autocomplete.loadedCommandsScope == expectedScope)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func sessionMoveInvalidatesTheOldFoldersCatalog() async {
    var initial = SessionFeature.State(
      server: server, session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initial.autocomplete.loadedCommandsScope = scope()
    initial.autocomplete.commands = [OpenCodeAutocompleteCommand(name: "review")]
    let store = makeStore(state: initial, exhaustive: false, configureDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
    })
    await store.send(.sessionMoved(sessionID: session.id, directory: "/work/moved"))
    #expect(store.state.session?.directory == "/work/moved")
    #expect(store.state.autocomplete.commands.isEmpty)
    #expect(store.state.autocomplete.loadedCommandsScope == nil)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: - Legacy persisted chips

  @Test
  func legacyPersistedBtwChipMigratesToTheBuiltinAtDecode() async throws {
    let legacyItem = AutocompleteItem(
      id: "command:btw",
      kind: .command,
      title: "/btw",
      label: "Ask a side question",
      searchText: "",
      payload: .command(OpenCodeAutocompleteCommand(name: "btw", description: "Ask a side question"))
    )
    let legacyChip = ComposerAutocompleteChip(id: UUID(1), item: legacyItem)
    let decoded = try JSONDecoder().decode(ComposerAutocompleteChip.self, from: JSONEncoder().encode(legacyChip))
    #expect(decoded.item.payload == .builtin(.sideQuestion))
    #expect(decoded.item.id == "builtin-command:btw")
    #expect(decoded.item.label == "Ask a side question")
    #expect(decoded.token == "/btw")

    let serverItem = AutocompleteItem(
      id: "server-command:btw",
      kind: .command,
      title: "/btw",
      label: "Team btw",
      searchText: "",
      payload: .command(OpenCodeAutocompleteCommand(name: "btw", description: "Team btw"))
    )
    let serverChip = ComposerAutocompleteChip(id: UUID(2), item: serverItem)
    let decodedServer = try JSONDecoder().decode(ComposerAutocompleteChip.self, from: JSONEncoder().encode(serverChip))
    #expect(decodedServer.item.payload == .command(OpenCodeAutocompleteCommand(name: "btw", description: "Team btw")))

    var persisted = PersistedComposerState()
    persisted.drafts = [
      .init(
        serverID: server.persistenceID, sessionID: session.id, text: "/btw Why?",
        attachments: [], chips: [legacyChip], updatedAt: Date(timeIntervalSince1970: 10)
      ),
    ]
    let decodedState = try JSONDecoder().decode(PersistedComposerState.self, from: JSONEncoder().encode(persisted))
    #expect(decodedState.drafts.first?.chips.first?.item.payload == .builtin(.sideQuestion))

    let calls = LockIsolated<[String]>([])
    let store = builtinStore("/btw Why?", server: ["btw"], calls: calls, configure: {
      $0.autocomplete.chips = [decoded]
    })
    await store.send(.sendTapped)
    #expect(store.state.sideQuestions.map(\.question) == ["Why?"])
    #expect(calls.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: - Attachments and shares

  @Test
  func pickedServerCommandWithAttachmentSendsTheAttachmentAsAMessage() async {
    let calls = LockIsolated<[String]>([])
    let attachment = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let commandChip = chip(61, .command(OpenCodeAutocompleteCommand(name: "review")))
    let skillChip = chip(62, .skill(sampleSkills[0]))
    let store = builtinStore("/review check @kit-motion", server: ["review"], calls: calls, configure: {
      $0.autocomplete.chips = [commandChip, skillChip]
      $0.pendingAttachments = [attachment]
    }, dependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, attachments, _, _, _ in
        calls.withValue { $0.append("prompt \(text) attach \(attachments.count)") }
      }
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in
        calls.withValue { $0.append("command \(name)") }
      }
    })
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt /review check @kit-motion attach 1"])
    #expect(store.state.pendingAttachments.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func pickedServerCommandWithQuoteOrLocationSendsAsAMessage() async {
    let calls = LockIsolated<[String]>([])
    let commandChip = chip(71, .command(OpenCodeAutocompleteCommand(name: "review")))
    let quote = ComposerQuote(id: "q1", text: "One")
    let quoted = builtinStore("/review check", server: ["review"], calls: calls, configure: {
      $0.autocomplete.chips = [commandChip]
      $0.pendingQuotes = [quote]
    }, dependencies: {
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in calls.withValue { $0.append("command \(name)") } }
    })
    await quoted.send(.sendTapped)
    await quoted.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt /review check"])
    #expect(quoted.state.pendingQuotes.isEmpty)
    await quoted.skipInFlightEffects(strict: false)

    let location = SharedLocation(
      latitude: 37.7749, longitude: -122.4194, accuracy: 10, place: "San Francisco", address: "Market St",
      capturedAt: Date(timeIntervalSince1970: 1_500)
    )
    let located = builtinStore("/review check", server: ["review"], calls: calls, configure: {
      $0.autocomplete.chips = [commandChip]
      $0.pendingLocation = location
    }, dependencies: {
      $0.openCodeClient.sendCommand = { _, _, name, _, _, _ in calls.withValue { $0.append("command \(name)") } }
    })
    await located.send(.sendTapped)
    await located.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt /review check", "prompt \(location.prompt(with: "/review check"))"])
    #expect(located.state.pendingLocation == nil)
    await located.skipInFlightEffects(strict: false)
  }

  @Test(arguments: ["/side Why?", "/btw Why?"])
  func sendLaterShareStartingWithASideQuestionStaysTheOriginalMessage(draft: String) async {
    let calls = LockIsolated<[String]>([])
    let store = builtinStore(draft, server: ["side", "btw"], configure: {
      $0.isSharedPrompt = true
      $0.sharedSend = .init(messageID: "msg_share", sessionID: nil)
    }, dependencies: {
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, messageID, _ in
        calls.withValue { $0.append("prompt \(text) \(messageID)") }
      }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name) \(text)") } }
      $0.openCodeClient.generate = { _, _, _ in
        Issue.record("A share must not become a side question")
        return ""
      }
    })
    await store.send(.sharedSendRequested)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt \(draft) msg_share"])
    #expect(store.state.sideQuestions.isEmpty)
    #expect(store.state.draft.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: - Unavailable commands

  @Test
  func unavailableRenameKeepsTheDraftAndExplains() async {
    let calls = LockIsolated<[String]>([])
    let log = LockIsolated<[String]>([])
    let renameChip = chip(81, .builtin(.rename))
    let store = builtinStore("/rename Plans", server: ["rename"], calls: calls, configure: {
      $0.autocomplete.chips = [renameChip]
      _ = $0.ensureSessionSheet()
      $0.sessionSheet?.operation = .forking
    }, dependencies: {
      $0.haptics = .recording(log)
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/rename Plans")
    #expect(store.state.autocomplete.chips == [renameChip])
    #expect(store.state.dictationError == "Wait for the current session action to finish")
    #expect(!store.state.isAwaitingReply)
    #expect(calls.value.isEmpty)
    #expect(log.value == ["error"])
  }

  @Test
  func btwInADraftKeepsTheDraftAndExplains() async {
    let calls = LockIsolated<[String]>([])
    let log = LockIsolated<[String]>([])
    let project = OpenCodeProject(id: "proj_1", name: "app", directory: "/work/app")
    let store = makeStore(
      state: SessionFeature.State(server: server, draftProject: project, projects: [project]),
      exhaustive: false,
      configureState: {
        $0.draft = "/btw Why?"
        $0.autocomplete.loadedCommandsScope = SlashCommandScope(server: self.server, directory: project.directory)
        $0.autocomplete.commands = []
      },
      configureDependencies: {
        $0.haptics = .recording(log)
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in calls.withValue { $0.append("prompt \(text)") } }
        $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in calls.withValue { $0.append("command \(name): \(text)") } }
        $0.openCodeClient.generate = { _, _, _ in
          Issue.record("A draft cannot ask a side question")
          return ""
        }
      }
    )
    await store.send(.sendTapped)
    #expect(store.state.draft == "/btw Why?")
    #expect(store.state.dictationError == "Side questions need an open session")
    #expect(!store.state.isAwaitingReply)
    #expect(calls.value.isEmpty)
    #expect(log.value == ["error"])
  }

  @Test
  func unavailableCompactKeepsTheDraftAndExplains() async {
    let calls = LockIsolated<[String]>([])
    let log = LockIsolated<[String]>([])
    let store = builtinStore("/compact", calls: calls, configure: {
      _ = $0.ensureSessionSheet()
      $0.sessionSheet?.operation = .forking
    }, dependencies: {
      $0.haptics = .recording(log)
      $0.openCodeClient.compactSession = { _, _ in calls.withValue { $0.append("compact") } }
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/compact")
    #expect(store.state.dictationError == "Wait for the current session action to finish")
    #expect(calls.value.isEmpty)
    #expect(log.value == ["error"])
  }

  @Test
  func feedbackUnavailableKeepsTheDraftAndExplains() async {
    let calls = LockIsolated<[String]>([])
    let log = LockIsolated<[String]>([])
    let store = builtinStore("/feedback", calls: calls, dependencies: {
      $0.feedback.isAvailable = { false }
      $0.haptics = .recording(log)
    })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/feedback")
    #expect(store.state.dictationError == "Feedback isn’t available in this build")
    #expect(calls.value.isEmpty)
    #expect(log.value == ["error"])
  }

  @Test
  func bareBtwKeepsTheDraftAndExplains() async {
    let log = LockIsolated<[String]>([])
    let store = builtinStore("/btw ", dependencies: { $0.haptics = .recording(log) })
    await store.send(.sendTapped)
    #expect(store.state.draft == "/btw ")
    #expect(store.state.dictationError == "Add a question after /btw")
    #expect(store.state.sideQuestions.isEmpty)
    #expect(log.value == ["error"])
  }

  @Test
  func pickingAnUnavailableRowKeepsTheDraftAndExplains() async {
    let log = LockIsolated<[String]>([])
    let store = builtinStore("/compact", configure: {
      $0.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/compact")
      $0.recomputeAutocompleteRows()
      _ = $0.ensureSessionSheet()
      $0.sessionSheet?.operation = .forking
    }, dependencies: { $0.haptics = .recording(log) })
    await store.send(.autocomplete(.rowChosen("builtin-command:compact")))
    #expect(store.state.draft == "/compact")
    #expect(store.state.dictationError == "Wait for the current session action to finish")
    #expect(store.state.autocomplete.rows.contains { $0.id == "builtin-command:compact" } == false)
    #expect(log.value == ["error"])
  }

  // MARK: - Review regressions: catalog waits, requests, precedence, duplicates

  @Test
  func duplicateServerSpellingsKeepOneRow() {
    let first = OpenCodeAutocompleteCommand(name: "review")
    let duplicate = OpenCodeAutocompleteCommand(name: "/review")
    let catalog = SlashCommandCatalog(serverCommands: [first, duplicate])
    #expect(catalog.definitions.filter { $0.id.hasPrefix("server-command:") }.map(\.id) == ["server-command:review"])
    #expect(catalog.definition(forID: "server-command:review")?.source == .server(first))
    #expect(catalog.definition(forSpelling: "review")?.source == .server(first))
    let rows = slashRows(server: ["review", "/review"])
    #expect(rows.filter { $0.id == "server-command:review" }.count == 1)
    #expect(Set(rows.map(\.id)).count == rows.count)
  }

  @Test
  func normalizedServerSpellingsDispatchTheSelectedCommandsRawName() async {
    let first = OpenCodeAutocompleteCommand(name: "/deploy", description: "First deploy")
    let second = OpenCodeAutocompleteCommand(name: "deploy", description: "Second deploy")
    let catalog = SlashCommandCatalog(serverCommands: [first, second])
    #expect(
      catalog.definitions.filter { $0.id.hasPrefix("server-command:") }.map(\.id)
        == ["server-command:deploy"]
    )
    #expect(catalog.definition(forSpelling: "deploy")?.source == .server(first))
    let rows = catalog.rows(availableBuiltins: Set(BuiltinSlashCommand.allCases))
    let row = rows.first { $0.id == "server-command:deploy" }
    #expect(rows.filter { $0.id == "server-command:deploy" }.count == 1)
    #expect(Set(rows.map(\.id)).count == rows.count)
    #expect(row?.title == "/deploy")
    #expect(row?.label == "First deploy")
    #expect(row?.payload == .command(first))

    let context = SlashCommandResolver.Context(
      catalog: catalog,
      catalogLoaded: true,
      availability: Dictionary(uniqueKeysWithValues: BuiltinSlashCommand.allCases.map { ($0, .available) }),
      sessionTitle: "Composer Autocomplete",
      isShared: false,
      hasUnsupportedContent: false,
      commandsAllowed: true,
      acceptsEmptySideQuestion: false
    )
    #expect(
      SlashCommandResolver.resolve(.send(text: "/deploy now", chips: []), in: context)
        == .executeServer(.init(name: "/deploy", arguments: "now", argumentsUTF16Offset: 8, isPicked: false))
    )
    let pickedChip = chip(81, .command(first))
    #expect(
      SlashCommandResolver.resolve(.send(text: "/deploy now", chips: [pickedChip]), in: context)
        == .executeServer(.init(name: "/deploy", arguments: "now", argumentsUTF16Offset: 8, isPicked: true))
    )

    let calls = LockIsolated<[String]>([])
    let store = builtinStore("/deploy now", server: ["/deploy", "deploy"], calls: calls, configure: {
      $0.autocomplete.chips = [pickedChip]
    }, dependencies: {
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in
        calls.withValue { $0.append("command \(name): \(text)") }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
    })
    await store.send(.sendTapped)
    #expect(calls.value == ["command /deploy: now"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aRequestTakingTheComposerDropsAHeldSlashSend() async {
    let gate = AsyncStream<Void>.makeStream()
    let expectedScope = scope()
    let cancelled = LockIsolated(0)
    let sent = LockIsolated<[String]>([])
    let form = try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_multi","sessionID":"ses_autocomplete","title":"Setup","fields":[{"key":"a","type":"string","title":"A"},{"key":"b","type":"string","title":"B"}]}"#.utf8))
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/review now"
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return [OpenCodeAutocompleteCommand(name: "review")]
      }
      $0.openCodeClient.cancelForm = { _, _, _, _ in cancelled.withValue { $0 += 1 } }
      $0.openCodeClient.replyForm = { _, _, _, _ in }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in sent.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append("prompt \(text)") } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    })
    await store.send(.sendTapped)
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [form]))))
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.parkedComposer?.text == "/review now")
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [OpenCodeAutocompleteCommand(name: "review")])))
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.formRequests.map(\.id) == [form.id])
    #expect(cancelled.value == 0)
    #expect(sent.value.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func addingAPhotoDuringACatalogWaitCancelsTheHeldSend() async {
    let gate = AsyncStream<Void>.makeStream()
    let expectedScope = scope()
    let sent = LockIsolated<[String]>([])
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/review now"
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return [OpenCodeAutocompleteCommand(name: "review")]
      }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in sent.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append("prompt \(text)") } }
    })
    await store.send(.sendTapped)
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    await store.send(.composerAttachments(.attachmentAdded(OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png"))))
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    #expect(store.state.pendingAttachments.count == 1)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [OpenCodeAutocompleteCommand(name: "review")])))
    #expect(sent.value.isEmpty)
    #expect(store.state.draft == "/review now")
    #expect(store.state.pendingAttachments.count == 1)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func deletingAChipDuringACatalogWaitCancelsTheHeldSend() async {
    let gate = AsyncStream<Void>.makeStream()
    let expectedScope = scope()
    let sent = LockIsolated<[String]>([])
    let skillChip = chip(901, .skill(sampleSkills[0]))
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/review @kit-motion"
      $0.autocomplete.chips = [skillChip]
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return [OpenCodeAutocompleteCommand(name: "review")]
      }
      $0.openCodeClient.sendCommand = { _, _, name, text, _, _ in sent.withValue { $0.append("command \(name): \(text)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append("prompt \(text)") } }
    })
    await store.send(.sendTapped)
    #expect(store.state.autocomplete.pendingCommandSend != nil)
    await store.send(.autocomplete(.chipDeleted(skillChip.id)))
    #expect(store.state.autocomplete.pendingCommandSend == nil)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [OpenCodeAutocompleteCommand(name: "review")])))
    #expect(sent.value.isEmpty)
    #expect(store.state.autocomplete.chips.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func exactReturnWaitsForTheScopedCatalogBeforeRunningABuiltin() async {
    let gate = AsyncStream<Void>.makeStream()
    let expectedScope = scope()
    let compactions = LockIsolated(0)
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/compact"
      $0.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/compact")
      $0.recomputeAutocompleteRows()
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ in
        for await _ in gate.stream { break }
        return [OpenCodeAutocompleteCommand(name: "compact")]
      }
      $0.openCodeClient.compactSession = { _, _ in compactions.withValue { $0 += 1 } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
    })
    await store.send(.autocomplete(.confirmSelection))
    #expect(compactions.value == 0)
    #expect(store.state.draft == "/compact")
    #expect(store.state.autocomplete.chips.isEmpty)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.autocomplete(.commandsLoaded(scope: expectedScope, commands: [OpenCodeAutocompleteCommand(name: "compact")])))
    #expect(store.state.autocomplete.rows.first?.id == "server-command:compact")
    #expect(compactions.value == 0)
    await store.send(.autocomplete(.confirmSelection))
    #expect(store.state.autocomplete.chips.map(\.item.id) == ["server-command:compact"])
    #expect(store.state.draft == "/compact ")
    #expect(compactions.value == 0)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aFailedCatalogReadNeverRunsTheProvisionalBuiltinFromKeyboard() async {
    let compactions = LockIsolated(0)
    let store = makeStore(exhaustive: false, configureState: {
      $0.draft = "/compact"
      $0.autocomplete.activeTrigger = AutocompleteTrigger.detect(in: "/compact")
      $0.recomputeAutocompleteRows()
    }, configureDependencies: {
      $0.openCodeClient.commands = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "offline")
      }
      $0.openCodeClient.compactSession = { _, _ in compactions.withValue { $0 += 1 } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
    })
    await store.send(.autocomplete(.confirmSelection))
    await store.finish()
    #expect(compactions.value == 0)
    #expect(store.state.autocomplete.chips.isEmpty)
    #expect(store.state.draft == "/compact")
    await store.send(.autocomplete(.confirmSelection))
    await store.finish()
    #expect(compactions.value == 0)
    #expect(store.state.autocomplete.chips.isEmpty)
    #expect(store.state.draft == "/compact")
  }
}
