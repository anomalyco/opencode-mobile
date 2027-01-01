import Foundation
import Synchronization

nonisolated enum OpenCodeFormValue: Equatable, Codable, Sendable {
  case string(String)
  case number(Double)
  case boolean(Bool)
  case strings([String])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(Bool.self) { self = .boolean(value) }
    else if let value = try? container.decode(Double.self) { self = .number(value) }
    else if let value = try? container.decode(String.self) { self = .string(value) }
    else { self = .strings(try container.decode([String].self)) }
  }

  /// A number as typed in `locale`: grouping separators are ignored and a
  /// trailing decimal separator ("1." on the way to "1.5") reads as the
  /// whole number. Blank or unreadable text is no answer.
  static func typedNumber(_ text: String, locale: Locale = .current) -> Self? {
    var text = text.trimmingCharacters(in: .whitespaces)
    if let grouping = locale.groupingSeparator, !grouping.isEmpty {
      text = text.replacingOccurrences(of: grouping, with: "")
    }
    if let decimal = locale.decimalSeparator, decimal != "." {
      text = text.replacingOccurrences(of: decimal, with: ".")
    }
    guard let value = Double(text), value.isFinite else { return nil }
    return .number(value)
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case let .string(value): try container.encode(value)
    case let .number(value): try container.encode(value)
    case let .boolean(value): try container.encode(value)
    case let .strings(value): try container.encode(value)
    }
  }
}

nonisolated struct OpenCodeFormOption: Equatable, Identifiable, Decodable, Sendable {
  var value: String
  var label: String
  var description: String?
  var id: String { value }
}

nonisolated struct OpenCodeFormCondition: Equatable, Decodable, Sendable {
  enum Operation: String, Decodable, Sendable { case eq, neq }
  var key: String
  var op: Operation
  var value: OpenCodeFormValue
}

nonisolated enum OpenCodeFormFieldType: String, Decodable, Sendable {
  case string, number, integer, boolean, multiselect, external
}

nonisolated struct OpenCodeFormField: Equatable, Identifiable, Decodable, Sendable {
  var key: String
  var type: OpenCodeFormFieldType
  var title: String?
  var description: String?
  var required: Bool?
  var when: [OpenCodeFormCondition]?
  var format: String?
  var minLength: Int?
  var maxLength: Int?
  var pattern: String?
  var options: [OpenCodeFormOption]?
  var custom: Bool?
  var minimum: Double?
  var maximum: Double?
  var minItems: Int?
  var maxItems: Int?
  var url: URL?
  var defaultValue: OpenCodeFormValue?
  var hidden: Bool?
  var placeholder: String?

  var id: String { key }

  enum CodingKeys: String, CodingKey {
    case key, type, title, description, required, when, format
    case minLength, maxLength, pattern, options, custom, minimum, maximum, minItems, maxItems, url
    case defaultValue = "default"
    case hidden, placeholder
  }

  /// Never asked: its default is the answer. An external step always needs
  /// the person to complete it.
  var isHidden: Bool { hidden == true && type != .external }

  func isVisible(answers: [String: OpenCodeFormValue]) -> Bool {
    (when ?? []).allSatisfy { condition in
      guard let answer = answers[condition.key] else { return false }
      let matches: Bool
      if case let .strings(values) = answer, case let .string(expected) = condition.value {
        matches = values.contains(expected)
      } else {
        matches = answer == condition.value
      }
      return condition.op == .neq ? !matches : matches
    }
  }

  private static let isoDateRegex = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)
  private static let isoDateTimeFormatter = Mutex<ISO8601DateFormatter>(ISO8601DateFormatter())
  /// A formatter reads either whole or fractional seconds, never both.
  private static let isoFractionalDateTimeFormatter: Mutex<ISO8601DateFormatter> = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return Mutex(formatter)
  }()

  /// An ISO 8601 date and time, with or without fractional seconds.
  static func dateTime(_ text: String) -> Date? {
    isoDateTimeFormatter.withLock { $0.date(from: text) }
      ?? isoFractionalDateTimeFormatter.withLock { $0.date(from: text) }
  }

  func validationError(value: OpenCodeFormValue?) -> String? {
    if type == .external, value != .boolean(true) { return "Complete this step" }
    if required == true, value == nil { return "Required" }
    guard let value else { return nil }
    switch (type, value) {
    case (.string, let .string(text)):
      if required == true, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Required" }
      if let minLength, text.count < minLength { return "Enter at least \(minLength) characters" }
      if let maxLength, text.count > maxLength { return "Enter no more than \(maxLength) characters" }
      if let pattern, text.range(of: pattern, options: .regularExpression) == nil { return "Invalid format" }
      if let options, custom != true, !options.contains(where: { $0.value == text }) { return "Choose an available option" }
      if format == "email", !text.contains("@") { return "Enter a valid email" }
      if format == "uri", URL(string: text)?.scheme == nil { return "Enter a valid URL" }
      if format == "date",
         Self.isoDateRegex?.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) == nil {
        return "Enter a date as YYYY-MM-DD"
      }
      if format == "date-time", Self.dateTime(text) == nil { return "Enter a valid date and time" }
    case (.number, let .number(number)), (.integer, let .number(number)):
      guard number.isFinite else { return "Enter a valid number" }
      if let minimum, number < minimum { return "Must be at least \(minimum.formatted())" }
      if let maximum, number > maximum { return "Must be at most \(maximum.formatted())" }
      if type == .integer, number.rounded() != number { return "Enter a whole number" }
    case (.multiselect, let .strings(values)):
      if required == true, values.isEmpty { return "Required" }
      if let minItems, values.count < minItems { return "Choose at least \(minItems)" }
      if let maxItems, values.count > maxItems { return "Choose no more than \(maxItems)" }
    case (.boolean, .boolean), (.external, .boolean):
      break
    default:
      return "Invalid value"
    }
    return nil
  }
}

nonisolated struct OpenCodeFormRequest: Equatable, Identifiable, Decodable, Sendable {
  var id: String
  var sessionID: String
  var title: String
  var fields: [OpenCodeFormField]
  var metadata: [String: OpenCodeJSONValue]?
  /// Authoritative directory from `GET /api/form`'s `location` envelope for `"global"` MCP forms.
  var locationDirectory: String? = nil

  private enum CodingKeys: String, CodingKey {
    case id, sessionID, title, fields, metadata
  }

  var isQuestion: Bool { metadata?["kind"]?.string == "question" }
  var isGlobal: Bool { sessionID == "global" }
  var mcpServer: String? {
    metadata?["server"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
  }
  /// What an MCP server says it is asking for, such as the command to approve.
  var message: String? {
    metadata?["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
  }

  var defaultAnswers: [String: OpenCodeFormValue] {
    Dictionary(
      fields.compactMap { field in
        field.defaultValue.map { (field.key, $0) } ?? (field.type == .external ? (field.key, .boolean(false)) : nil)
      },
      uniquingKeysWith: { first, _ in first }
    )
  }

  /// The fields a person may be asked, whatever they answered so far.
  var askedFields: [OpenCodeFormField] { fields.filter { !$0.isHidden } }

  /// The fields to ask now. Hidden ones are left out, though later fields'
  /// conditions still read their answers.
  func activeFields(answers: [String: OpenCodeFormValue]) -> [OpenCodeFormField] {
    applicableFields(answers: answers).filter { !$0.isHidden }
  }

  private func answer(to field: OpenCodeFormField, in answers: [String: OpenCodeFormValue]) -> OpenCodeFormValue? {
    field.isHidden ? answers[field.key] ?? field.defaultValue : answers[field.key]
  }

  private func applicableFields(answers: [String: OpenCodeFormValue]) -> [OpenCodeFormField] {
    var active: [OpenCodeFormField] = []
    var activeAnswers = answers
    for field in fields {
      if field.isVisible(answers: activeAnswers) {
        active.append(field)
        if field.isHidden { activeAnswers[field.key] = answer(to: field, in: answers) }
      } else {
        activeAnswers[field.key] = nil
      }
    }
    return active
  }

  struct ValidationError: Error, Equatable, Sendable {
    var message: String
    /// The failing field's position among the active fields.
    var fieldIndex: Int
  }

  func validatedAnswer(_ answers: [String: OpenCodeFormValue]) -> Result<[String: OpenCodeFormValue], ValidationError> {
    let applicable = applicableFields(answers: answers)
    // Nobody can correct a hidden field, so only the server judges it.
    for (index, field) in applicable.filter({ !$0.isHidden }).enumerated() {
      if let error = field.validationError(value: answers[field.key]) {
        return .failure(.init(message: error, fieldIndex: index))
      }
    }
    return .success(Dictionary(
      applicable.compactMap { field in
        answer(to: field, in: answers).map { (field.key, $0) }
      },
      uniquingKeysWith: { first, _ in first }
    ))
  }
}
