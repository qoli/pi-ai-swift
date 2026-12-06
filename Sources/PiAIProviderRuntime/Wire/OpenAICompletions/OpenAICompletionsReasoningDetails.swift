import Foundation

enum OpenAICompletionsReasoningDetails {
  enum Signature {
    case field(String)
    case details([JSONValue])
    case opaque(field: String?, value: String)
  }

  static let fields = ["reasoning_content", "reasoning", "reasoning_text"]

  static func decode(
    _ signature: String?, parseJSON: (String) -> JSONValue? = json
  ) -> Signature? {
    guard let signature, !signature.isEmpty else { return nil }
    if fields.contains(signature) { return .field(signature) }
    if signature.first == "[", let values = parseJSON(signature)?.arrayValue,
      !values.isEmpty, values.allSatisfy(valid)
    {
      return .details(values)
    }
    if signature.first == "{", let object = parseJSON(signature)?.objectValue,
      let opaque = object.string("reasoning_opaque"), !opaque.isEmpty
    {
      if object["field"] == nil { return .opaque(field: nil, value: opaque) }
      if let field = object.string("field"), fields.contains(field) {
        return .opaque(field: field, value: opaque)
      }
    }
    return nil
  }

  static func encode(_ signature: Signature) throws -> String {
    switch signature {
    case .field(let field): return field
    case .details(let details): return try ProviderOrderedJSON(.array(details)).encodedString()
    case .opaque(let field, let value):
      var members: [(String, ProviderOrderedJSON)] = []
      if let field { members.append(("field", .scalar(.string(field)))) }
      members.append(("reasoning_opaque", .scalar(.string(value))))
      return try ProviderOrderedJSON.object(members).encodedString()
    }
  }

  private static func json(_ value: String) -> JSONValue? {
    try? JSONValue(jsonData: Data(value.utf8))
  }

  static func resolve(
    reasoning: [ProviderReasoningContent], toolCalls: [ProviderToolCall]
  ) -> Signature? {
    let signatures = reasoning.map { decode($0.signature) }
    for case .details(let details)? in signatures { return .details(details) }
    let legacy = toolCalls.compactMap { legacy($0.thoughtSignature) }
    if !legacy.isEmpty { return .details(legacy) }
    for case .opaque(let field, let value)? in signatures.reversed() {
      return .opaque(field: field, value: value)
    }
    if let index = reasoning.firstIndex(where: {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }), case .field(let field)? = signatures[index] {
      return .field(field)
    }
    return nil
  }

  static func valid(_ value: JSONValue) -> Bool {
    guard let object = value.objectValue, let type = object.string("type") else { return false }
    if let id = object["id"], id != .null, id.stringValue == nil { return false }
    if object["format"] != nil, object.string("format") == nil { return false }
    if let index = object["index"] {
      switch index {
      case .integer, .number: break
      default: return false
      }
    }
    switch type {
    case "reasoning.summary": return object.string("summary") != nil
    case "reasoning.encrypted": return object.string("data") != nil
    case "reasoning.text":
      guard object.string("text") != nil else { return false }
      if let signature = object["signature"], signature != .null, signature.stringValue == nil {
        return false
      }
      return true
    default: return false
    }
  }

  static func parse(_ signature: String?) -> [JSONValue]? {
    guard let signature, signature.first == "[",
      let value = try? JSONDecoder().decode(JSONValue.self, from: Data(signature.utf8)),
      case .array(let values) = value, !values.isEmpty, values.allSatisfy(valid)
    else { return nil }
    return values
  }

  static func legacy(
    _ signature: String?, parseJSON: (String) -> JSONValue? = json
  ) -> JSONValue? {
    guard let signature, signature.first == "{", let value = parseJSON(signature),
      valid(value), let object = value.objectValue,
      object.string("type") == "reasoning.encrypted",
      object.string("id")?.isEmpty == false, object.string("data")?.isEmpty == false
    else { return nil }
    return value
  }

  static func streamed(_ detail: ProviderOrderedJSON) -> ProviderOrderedJSON? {
    if valid(detail.jsonValue) { return detail }
    guard detail["type"]?.stringValue == "reasoning.text",
      detail["text"]?.isNullish != false,
      let signature = detail["signature"]?.stringValue, !signature.isEmpty
    else { return nil }
    var normalized = detail
    normalized.set(.scalar(.string("")), for: "text")
    return valid(normalized.jsonValue) ? normalized : nil
  }

  static func append(_ detail: ProviderOrderedJSON, to details: inout [ProviderOrderedJSON]) {
    guard var last = details.last, let type = detail["type"]?.stringValue,
      last["type"]?.stringValue == type, ["reasoning.text", "reasoning.summary"].contains(type),
      detail["index"]?.isNullish != false || last["index"]?.isNullish != false
        || detail["index"]?.jsonValue == last["index"]?.jsonValue
    else {
      details.append(detail)
      return
    }
    let key = type == "reasoning.text" ? "text" : "summary"
    last.set(
      .scalar(.string((last[key]?.stringValue ?? "") + (detail[key]?.stringValue ?? ""))), for: key)
    if key == "text", detail["signature"]?.isTruthy == true,
      last["signature"]?.isTruthy != true
    {
      last.set(detail["signature"] ?? .undefined, for: "signature")
    }
    if last["id"]?.isNullish != false { last.set(detail["id"] ?? .undefined, for: "id") }
    if last["format"]?.isTruthy != true { last.set(detail["format"] ?? .undefined, for: "format") }
    if last["index"]?.isNullish != false { last.set(detail["index"] ?? .undefined, for: "index") }
    details[details.count - 1] = last
  }
}
