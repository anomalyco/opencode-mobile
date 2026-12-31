import Foundation

/// One of the app's own `/` commands. Its spec is its only definition:
/// names, presentation, kind and lookup all read from here.
nonisolated enum BuiltinSlashCommand: String, CaseIterable, Codable, Sendable {
  case newSession = "new"
  case compact
  case model
  case sideQuestion = "btw"
  case feedback
  case rename

  enum Kind: Equatable, Sendable {
    case action
    case destination
    case input
  }

  struct Spec: Equatable, Sendable {
    let name: String
    let aliases: [String]
    let title: String
    let description: String
    let kind: Kind
  }

  var spec: Spec {
    switch self {
    case .newSession:
      Spec(name: "new", aliases: [], title: "New session", description: "Start a new session", kind: .action)
    case .compact:
      Spec(
        name: "compact",
        aliases: [],
        title: "Compact session",
        description: "Summarize the session to reduce context size",
        kind: .action
      )
    case .model:
      Spec(name: "model", aliases: [], title: "Choose model", description: "Select a different model", kind: .destination)
    case .sideQuestion:
      Spec(name: "btw", aliases: ["side"], title: "Side question", description: "Ask a side question", kind: .input)
    case .feedback:
      Spec(name: "feedback", aliases: [], title: "Send feedback", description: "Report a bug or share an idea", kind: .destination)
    case .rename:
      Spec(name: "rename", aliases: [], title: "Rename session", description: "Rename the session", kind: .input)
    }
  }

  var name: String { spec.name }
  var aliases: [String] { spec.aliases }
  var title: String { spec.title }
  var description: String { spec.description }
  var kind: Kind { spec.kind }

  /// Whether a word of the title starts with `query`. Looser matching over
  /// whole titles would list most commands for a letter or two.
  func titleStartsWord(_ query: String) -> Bool {
    let query = query.lowercased()
    return title.lowercased().split(separator: " ").contains { $0.hasPrefix(query) }
  }
}

/// Whether a built-in can run here, and why not when it can't.
nonisolated enum SlashCommandAvailability: Equatable, Sendable {
  case available
  case unavailable(String)

  var isAvailable: Bool {
    if case .available = self { true } else { false }
  }

  var reason: String? {
    if case let .unavailable(reason) = self { reason } else { nil }
  }
}

/// What catalog a command list belongs to: one server's folder. Changing
/// server or folder invalidates it.
nonisolated struct SlashCommandScope: Equatable, Hashable, Sendable {
  var serverID: String
  var directory: String

  init(serverID: String, directory: String) {
    self.serverID = serverID
    self.directory = directory
  }

  init(server: OpenCodeServer, directory: String?) {
    self.init(serverID: server.persistenceID, directory: directory ?? "")
  }
}

/// A pending Send waiting for the scoped command catalog to resolve.
/// It never owns a recording: any voice audio is staged into the composer's
/// attachments when the send is held, so it survives this handoff.
nonisolated struct PendingCommandSend: Equatable, Sendable {
  var delivery: OpenCodeDelivery
  var isDeferred: Bool
  var scope: SlashCommandScope
  /// The recording a dictation send carried across the wait.
  var keepsDictation = false
  /// The composer the Send was made from. The continuation only runs while
  /// the composer still holds this same content.
  var composer: ComposerSnapshot

  nonisolated struct ComposerSnapshot: Equatable, Sendable {
    var draft: String
    var chips: [ComposerAutocompleteChip]
    var attachmentIDs: [UUID]
    var fileIDs: [UUID]
    var location: SharedLocation?
    var quotes: [ComposerQuote]
    var sharedMessageID: String?
    var isDictating: Bool
    var dictationPress: Int
    var sendingRecording: Int?
  }
}

/// A side question Send waiting for its files to finish uploading: the
/// question and composer it was resolved from. Its destination survives the
/// upload so a catalog change can't reroute the private submission.
nonisolated struct PendingSideQuestion: Equatable, Sendable {
  var scope: SlashCommandScope
  var draft: String
  var leadingQuote: String
  var question: String
}

/// The commands a scope offers, and the spelling index their rows come from.
/// Server commands come first in the list and win every spelling they own;
/// built-ins keep the spellings the server doesn't take.
nonisolated struct SlashCommandCatalog: Equatable, Sendable {
  struct Definition: Equatable, Sendable {
    enum Source: Equatable, Sendable {
      case builtin(BuiltinSlashCommand)
      case server(OpenCodeAutocompleteCommand)
    }

    var id: String
    var source: Source
    var title: String
    var description: String
    var searchText: String
    var spellings: [String]
  }

  let definitions: [Definition]
  private let bySpelling: [String: Definition]
  private let byID: [String: Definition]

  init(serverCommands: [OpenCodeAutocompleteCommand]) {
    var definitions: [Definition] = []
    var spellings: [String: Definition] = [:]
    var ids: [String: Definition] = [:]

    for command in serverCommands {
      let bare = command.bareName
      let id = "server-command:\(bare)"
      guard !bare.isEmpty, spellings[bare] == nil, ids[id] == nil else { continue }
      let display = command.name.hasPrefix("/") ? command.name : "/\(command.name)"
      let label = command.description?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Command"
      let definition = Definition(
        id: id,
        source: .server(command),
        title: display,
        description: label,
        searchText: "",
        spellings: [bare]
      )
      definitions.append(definition)
      spellings[bare] = definition
      ids[id] = definition
    }

    for builtin in BuiltinSlashCommand.allCases {
      let candidates = [builtin.name] + builtin.aliases
      let available = candidates.filter { spellings[$0] == nil }
      guard let primary = available.first else { continue }
      let definition = Definition(
        id: "builtin-command:\(builtin.name)",
        source: .builtin(builtin),
        title: "/\(primary)",
        description: builtin.description,
        searchText: available.dropFirst().joined(separator: " "),
        spellings: available
      )
      definitions.append(definition)
      for spelling in available where spellings[spelling] == nil { spellings[spelling] = definition }
      if ids[definition.id] == nil { ids[definition.id] = definition }
    }

    self.definitions = definitions
    bySpelling = spellings
    byID = ids
  }

  func definition(forSpelling spelling: String) -> Definition? {
    bySpelling[spelling]
  }

  func definition(forID id: String) -> Definition? {
    byID[id]
  }

  /// The row list for an open `/`, filtered to the built-ins available now.
  func rows(availableBuiltins: Set<BuiltinSlashCommand>) -> [AutocompleteItem] {
    definitions.compactMap { definition in
      switch definition.source {
      case let .server(command):
        return AutocompleteItem(
          id: definition.id,
          kind: .command,
          title: definition.title,
          label: definition.description,
          searchText: "",
          payload: .command(command)
        )
      case let .builtin(command):
        guard availableBuiltins.contains(command) else { return nil }
        return AutocompleteItem(
          id: definition.id,
          kind: .command,
          title: definition.title,
          label: definition.description,
          searchText: definition.searchText,
          payload: .builtin(command)
        )
      }
    }
  }
}

/// A leading `/` command parsed once from a draft: a picked chip keeps its
/// source identity; a typed name is looked up in the scoped catalog.
nonisolated struct ParsedSlashCommand: Equatable, Sendable {
  enum Target: Equatable, Sendable {
    case builtin(BuiltinSlashCommand)
    case server(name: String)
  }

  var target: Target?
  /// The typed name (without `/`), or the picked chip's spelling.
  var spelling: String
  var isPicked: Bool
  /// A leading Markdown blockquote ahead of the command, kept for `/btw`.
  var leadingQuote: String
  var arguments: String
  /// Where `arguments` starts in the parsed text, in UTF-16.
  var argumentsUTF16Offset: Int

  static func parse(_ text: String, chips: [ComposerAutocompleteChip]) -> ParsedSlashCommand? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let (quoteSlice, restSlice) = MarkdownQuote.splitLeading(trimmed)
    let quote = String(quoteSlice)
    let quoteLength = (quote as NSString).length
    let rest = String(restSlice)
    let ns = rest as NSString

    let resolved = AutocompleteTrigger.resolvedChipRanges(in: rest, chips: chips)
    if let first = resolved.first, first.range.location == 0, let target = target(for: first.chip.item) {
      var start = NSMaxRange(first.range)
      while start < ns.length, isWhitespace(ns.character(at: start)) { start += 1 }
      return ParsedSlashCommand(
        target: target,
        spelling: spelling(for: first.chip.item),
        isPicked: true,
        leadingQuote: quote,
        arguments: ns.substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines),
        argumentsUTF16Offset: quoteLength + start
      )
    }

    guard ns.length > 0, ns.character(at: 0) == 0x2F else { return nil }
    var end = 1
    while end < ns.length, !isWhitespace(ns.character(at: end)) { end += 1 }
    guard end > 1 else { return nil }
    let name = ns.substring(with: NSRange(location: 1, length: end - 1))
    var start = end
    while start < ns.length, isWhitespace(ns.character(at: start)) { start += 1 }
    return ParsedSlashCommand(
      target: nil,
      spelling: name,
      isPicked: false,
      leadingQuote: quote,
      arguments: ns.substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines),
      argumentsUTF16Offset: quoteLength + start
    )
  }

  private static func target(for item: AutocompleteItem) -> Target? {
    switch item.payload {
    case let .builtin(command):
      return .builtin(command)
    case let .command(command):
      guard !command.name.isEmpty, !command.bareName.isEmpty else { return nil }
      return .server(name: command.name)
    case .skill, .agent, .file, .session, .empty:
      return nil
    }
  }

  private static func spelling(for item: AutocompleteItem) -> String {
    item.title.hasPrefix("/") ? String(item.title.dropFirst()) : item.title
  }

  private static func isWhitespace(_ unit: unichar) -> Bool {
    if unit < 0x80 {
      return unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0x0D || unit == 0x0B || unit == 0x0C
    }
    return UnicodeScalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
  }
}

nonisolated enum SlashCommandDecision: Equatable, Sendable {
  enum Fill: Equatable, Sendable {
    case builtin(BuiltinSlashCommand)
    case server(OpenCodeAutocompleteCommand)
  }

  enum Destination: Equatable, Sendable {
    case modelPicker
    case feedback
    case renamePrompt(currentTitle: String)
  }

  enum Action: Equatable, Sendable {
    case newSession
    case compact
    case rename(currentTitle: String, title: String)
  }

  struct ServerRequest: Equatable, Sendable {
    var name: String
    var arguments: String
    var argumentsUTF16Offset: Int
    var isPicked: Bool
  }

  case fill(Fill)
  case open(Destination)
  case run(Action)
  case askSideQuestion(leadingQuote: String, question: String)
  case executeServer(ServerRequest)
  case prompt
  case waitForCatalog
  case keep(reason: String)
}

/// One pure decision for every picked row, typed command and share.
nonisolated enum SlashCommandResolver {
  struct Context: Equatable, Sendable {
    var catalog: SlashCommandCatalog
    var catalogLoaded: Bool
    var availability: [BuiltinSlashCommand: SlashCommandAvailability]
    var sessionTitle: String
    var isShared: Bool
    var hasUnsupportedContent: Bool
    var commandsAllowed: Bool
    /// Whether the composer has attachments, files, quotes, a location or a
    /// recording that can stand alone as a side question.
    var acceptsEmptySideQuestion: Bool = false

    func availability(of command: BuiltinSlashCommand) -> SlashCommandAvailability {
      availability[command] ?? .available
    }
  }

  enum Event: Equatable, Sendable {
    case pick(AutocompleteItem, deliberate: Bool)
    case send(text: String, chips: [ComposerAutocompleteChip])
  }

  static func resolve(_ event: Event, in context: Context) -> SlashCommandDecision {
    switch event {
    case let .pick(item, deliberate):
      return pick(item, deliberate: deliberate, in: context)
    case let .send(text, chips):
      return send(text: text, chips: chips, in: context)
    }
  }

  private static func pick(
    _ item: AutocompleteItem,
    deliberate: Bool,
    in context: Context
  ) -> SlashCommandDecision {
    switch item.payload {
    case let .builtin(command):
      switch context.availability(of: command) {
      case let .unavailable(reason):
        return .keep(reason: reason)
      case .available:
        break
      }
      guard deliberate else { return .fill(.builtin(command)) }
      switch command {
      case .newSession: return .run(.newSession)
      case .compact: return .run(.compact)
      case .model: return .open(.modelPicker)
      case .feedback: return .open(.feedback)
      case .sideQuestion: return .fill(.builtin(command))
      case .rename: return .open(.renamePrompt(currentTitle: context.sessionTitle))
      }
    case let .command(command):
      return .fill(.server(command))
    case .skill, .agent, .file, .session, .empty:
      return .prompt
    }
  }

  private static func send(
    text: String,
    chips: [ComposerAutocompleteChip],
    in context: Context
  ) -> SlashCommandDecision {
    guard context.commandsAllowed, !context.isShared else { return .prompt }
    guard let parsed = ParsedSlashCommand.parse(text, chips: chips) else { return .prompt }

    let target: ParsedSlashCommand.Target
    if let known = parsed.target {
      target = known
    } else {
      guard context.catalogLoaded else { return .waitForCatalog }
      guard let definition = context.catalog.definition(forSpelling: parsed.spelling) else { return .prompt }
      switch definition.source {
      case let .builtin(command):
        target = .builtin(command)
      case let .server(command):
        guard !command.name.isEmpty, !command.bareName.isEmpty else { return .prompt }
        target = .server(name: command.name)
      }
    }

    switch target {
    case let .server(name):
      guard parsed.leadingQuote.isEmpty, !context.hasUnsupportedContent else { return .prompt }
      return .executeServer(
        .init(
          name: name,
          arguments: parsed.arguments,
          argumentsUTF16Offset: parsed.argumentsUTF16Offset,
          isPicked: parsed.isPicked
        )
      )
    case let .builtin(command):
      return resolveBuiltin(command, parsed: parsed, in: context)
    }
  }

  private static func resolveBuiltin(
    _ command: BuiltinSlashCommand,
    parsed: ParsedSlashCommand,
    in context: Context
  ) -> SlashCommandDecision {
    if !parsed.leadingQuote.isEmpty, command != .sideQuestion { return .prompt }
    if command.kind != .input, !parsed.arguments.isEmpty { return .prompt }
    switch context.availability(of: command) {
    case let .unavailable(reason):
      return .keep(reason: reason)
    case .available:
      break
    }
    switch command {
    case .newSession:
      return .run(.newSession)
    case .compact:
      return .run(.compact)
    case .model:
      return .open(.modelPicker)
    case .feedback:
      return .open(.feedback)
    case .sideQuestion:
      guard !parsed.arguments.isEmpty || context.acceptsEmptySideQuestion else {
        return .keep(reason: "Add a question after /\(parsed.spelling)")
      }
      return .askSideQuestion(leadingQuote: parsed.leadingQuote, question: parsed.arguments)
    case .rename:
      return parsed.arguments.isEmpty
        ? .open(.renamePrompt(currentTitle: context.sessionTitle))
        : .run(.rename(currentTitle: context.sessionTitle, title: parsed.arguments))
    }
  }
}
