import Foundation

@testable import PiAIProviderRuntime

enum CompletionsReasoningProbe {
  static func execute(_ envelope: [String: JSONValue]) throws -> JSONValue {
    var parsedInputs: [String] = []
    let parse: (String) -> JSONValue? = { value in
      parsedInputs.append(value)
      return try? JSONValue(jsonData: Data(value.utf8))
    }
    let value: JSONValue
    switch envelope.string("operation") {
    case "completions.signature.encode":
      let input = envelope.object("signature")!
      let signature: OpenAICompletionsReasoningDetails.Signature
      switch input.string("kind") {
      case "field": signature = .field(input.string("field")!)
      case "details": signature = .details(input.array("details")!)
      default: signature = .opaque(field: input.string("field"), value: input.string("opaque")!)
      }
      value = .string(try OpenAICompletionsReasoningDetails.encode(signature))
    case "completions.signature.legacy":
      value =
        OpenAICompletionsReasoningDetails.legacy(
          envelope.string("signature"), parseJSON: parse) ?? .null
    default:
      switch OpenAICompletionsReasoningDetails.decode(
        envelope.string("signature"), parseJSON: parse)
      {
      case .field(let field): value = .object(["kind": .string("field"), "field": .string(field)])
      case .details(let details):
        value = .object(["kind": .string("details"), "details": .array(details)])
      case .opaque(let field, let opaque):
        var object: [String: JSONValue] = ["kind": .string("opaque"), "opaque": .string(opaque)]
        object["field"] = field.map(JSONValue.string)
        value = .object(object)
      case nil: value = .null
      }
    }
    return .object(["value": value, "parsedInputs": .array(parsedInputs.map(JSONValue.string))])
  }
}
