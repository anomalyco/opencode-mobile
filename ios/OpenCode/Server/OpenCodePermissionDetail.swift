import Foundation

/// What approving a request grants, when its action says more than its resources.
nonisolated enum OpenCodePermissionDetail: Equatable, Sendable {
  case artifactPublish(ArtifactPublish)
  case externalDirectory(ExternalDirectory)

  /// Where an artifact would be published. A field the server left out is nil.
  struct ArtifactPublish: Equatable, Sendable {
    enum Visibility: Equatable, Sendable {
      case local
      case `private`
      case `public`
      case unknown(String)

      init(_ raw: String) {
        switch raw {
        case "local": self = .local
        case "private": self = .private
        case "public": self = .public
        default: self = .unknown(raw)
        }
      }
    }

    var title: String?
    var provider: String?
    var destination: String?
    var visibility: Visibility?
  }

  /// Access outside the project. The scope is the request's own, whatever
  /// command asked for it.
  enum ExternalDirectory: Equatable, Sendable {
    /// The server couldn't tell which directories a command reaches.
    case anywhere
    case within([String])
  }

  static func parse(action: String, resources: [String], metadata: [String: OpenCodeJSONValue]) -> Self? {
    switch action {
    case "artifact_publish":
      let target = ArtifactPublish(
        title: metadata.permissionText("title"),
        provider: metadata.permissionText("provider"),
        destination: metadata.permissionText("destination"),
        visibility: metadata.permissionText("visibility").map { ArtifactPublish.Visibility($0) }
      )
      return target == ArtifactPublish() ? nil : .artifactPublish(target)
    case "external_directory":
      if resources.isEmpty { return nil }
      return .externalDirectory(resources.contains("*") ? .anywhere : .within(resources))
    default:
      return nil
    }
  }
}

/// Approval covers every later run of the automation, unattended, whatever
/// its action.
nonisolated struct OpenCodePermissionAutomation: Equatable, Sendable {
  enum Trigger: Equatable, Sendable {
    case at(String, timeZone: String? = nil)
    case every(String, timeZone: String? = nil)
    case cron(String, timeZone: String? = nil)
    case event(server: String, event: String, args: [String: OpenCodeJSONValue] = [:])

    fileprivate init?(_ trigger: [String: OpenCodeJSONValue]) {
      let timeZone = trigger.permissionText("tz")
      switch trigger["type"]?.string {
      case "at":
        guard let at = trigger.permissionText("at") else { return nil }
        self = .at(at, timeZone: timeZone)
      case "every":
        guard let interval = trigger.permissionText("every") else { return nil }
        self = .every(interval, timeZone: timeZone)
      case "cron":
        guard let expression = trigger.permissionText("cron") else { return nil }
        self = .cron(expression, timeZone: timeZone)
      case "event":
        guard let server = trigger.permissionText("server"), let event = trigger.permissionText("event") else { return nil }
        self = .event(server: server, event: event, args: trigger["args"]?.object ?? [:])
      default:
        return nil
      }
    }
  }

  enum Work: Equatable, Sendable {
    case shell(String)
    case code(String, tools: [String] = [])

    fileprivate init?(_ metadata: [String: OpenCodeJSONValue]) {
      if let command = metadata["command"]?.string?.nonBlankPermissionText {
        self = .shell(command)
      } else if let code = metadata["code"]?.string?.nonBlankPermissionText {
        var tools: [String] = []
        if case let .array(values)? = metadata["tools"] {
          tools = values.compactMap { $0.string?.permissionText }
        }
        self = .code(code, tools: tools)
      } else {
        return nil
      }
    }
  }

  /// Nil when the server didn't name it: the grant is unattended all the same.
  var name: String?
  var trigger: Trigger?
  var work: Work?

  static func parse(metadata: [String: OpenCodeJSONValue]) -> Self? {
    guard metadata["unattended"] == .bool(true) else { return nil }
    return Self(
      name: metadata.permissionText("automation"),
      trigger: metadata["trigger"]?.object.flatMap { Trigger($0) },
      work: Work(metadata)
    )
  }
}

nonisolated extension OpenCodePermissionRequest.FilePreview {
  static func parse(resources: [String], metadata: [String: OpenCodeJSONValue]) -> [Self] {
    guard case let .array(files)? = metadata["files"] else { return [] }
    let entries = files.map(\.object)
    let names = entries.map { $0?["file"]?.string?.nonBlankPermissionText }
    let unnamed = unclaimedResource(resources, names: names)
    return zip(entries, names).compactMap { entry, name in
      guard let patch = entry?["patch"]?.string?.nonEmpty else { return nil }
      return Self(file: name ?? unnamed ?? "", patch: patch)
    }
  }

  /// `resources` needn't match `metadata.files` in order or length, so only
  /// a lone leftover is safe to borrow.
  private static func unclaimedResource(_ resources: [String], names: [String?]) -> String? {
    guard names.count(where: { $0 == nil }) == 1 else { return nil }
    let named = Set(names.compactMap { $0 })
    let candidates = Set(resources)
    guard named.isSubset(of: candidates),
          !candidates.contains(where: { $0.nonBlankPermissionText == nil || $0.contains("*") }) else { return nil }
    let left = candidates.subtracting(named)
    return left.count == 1 ? left.first : nil
  }
}

nonisolated extension String {
  /// Trimmed, and nil when nothing is left.
  var permissionText: String? { trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }

  /// As written, unless it is only whitespace.
  fileprivate var nonBlankPermissionText: String? {
    contains { !$0.isWhitespace } ? self : nil
  }
}

nonisolated extension Dictionary where Key == String, Value == OpenCodeJSONValue {
  func permissionText(_ key: String) -> String? { self[key]?.string?.permissionText }
}
