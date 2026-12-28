import Foundation

/// Pi's simple-options limit applies to one provider request, including its
/// previous usable usage observation and only the messages added after it.
struct ProviderOutputBudget {
  struct Estimate: Equatable {
    let usageTokens: Int
    let trailingTokens: Int
    let lastUsageIndex: Int?
    var tokens: Int { usageTokens + trailingTokens }
  }

  let window: Int
  let input: Int

  func limit(_ requested: Int) -> Int {
    guard window > 0 else { return max(1, requested) }
    return min(requested, room)
  }

  private var room: Int {
    guard input < window - 4_096 else { return 1 }
    let remaining = window - input
    let margin = max(4_096, Int(ceil(Double(input) * 0.15)))
    let proportional = remaining - margin
    return max(1, proportional < 32_768 ? min(32_768, remaining - 4_096) : proportional)
  }

  static func estimate(messages: [ProviderMessage], tools: [ProviderToolDefinition]) -> Estimate {
    var latestTimestamp = Int64.min
    var usageTokens = 0
    var lastUsageIndex: Int?
    var toolsInMessages = false
    for (index, message) in messages.enumerated() {
      switch message {
      case .assistantMessage(let assistant):
        let timestamp = assistant.timestampMilliseconds
        if timestamp >= latestTimestamp, assistant.stopReason != .aborted,
          assistant.stopReason != .error
        {
          let usage = assistant.usage
          let total = usage.totalTokens ?? 0
          let tokens =
            total != 0
            ? total
            : (usage.inputTokens ?? 0) + (usage.outputTokens ?? 0)
              + (usage.cachedInputTokens ?? 0) + (usage.cacheWriteTokens ?? 0)
          if tokens > 0 {
            lastUsageIndex = index
            usageTokens = tokens
          }
        }
        latestTimestamp = max(latestTimestamp, timestamp)
      case .userMessage(let user):
        latestTimestamp = max(latestTimestamp, user.timestampMilliseconds)
      case .toolResult(let result):
        if let timestamp = result.timestampMilliseconds {
          latestTimestamp = max(latestTimestamp, timestamp)
        }
      case .systemMessage(let system):
        toolsInMessages =
          toolsInMessages || !system.toolsAdded.isEmpty || !system.toolsRemoved.isEmpty
      default: break
      }
    }
    var trailing = 0
    if lastUsageIndex == nil && !toolsInMessages { trailing = toolTokens(tools) }
    for message in messages.dropFirst(lastUsageIndex.map { $0 + 1 } ?? 0) {
      trailing += messageTokens(message)
    }
    return .init(usageTokens: usageTokens, trailingTokens: trailing, lastUsageIndex: lastUsageIndex)
  }

  private static func tokens(_ characters: Int) -> Int {
    Int(ceil(Double(characters) / 3.5))
  }

  private static func toolTokens(_ tools: [ProviderToolDefinition]) -> Int {
    tools.isEmpty ? 0 : tokens(jsonLength(.array(tools.map(\.piDefinition))))
  }

  private static func messageTokens(_ message: ProviderMessage) -> Int {
    switch message {
    case .system(let text): return tokens(text.utf16.count)
    case .systemMessage(let system):
      let removed = system.toolsRemoved.map { JSONValue.object(["name": .string($0)]) }
      return tokens(system.content.utf16.count) + toolTokens(system.toolsAdded)
        + (removed.isEmpty ? 0 : tokens(jsonLength(.array(removed))))
    case .user(let content): return userTokens(content)
    case .userMessage(let user): return userTokens(user.content)
    case .assistant(let content): return assistantTokens(content)
    case .assistantMessage(let assistant): return assistantTokens(assistant.content)
    case .toolResult(let result):
      return tokens(
        result.content.reduce(into: 0) { characters, block in
          switch block {
          case .text(let text): characters += text.utf16.count
          case .image: characters += 4_800
          }
        })
    }
  }

  private static func userTokens(_ content: [ProviderUserContent]) -> Int {
    tokens(
      content.reduce(into: 0) { characters, block in
        switch block {
        case .text(let text): characters += text.utf16.count
        case .textUTF16(let units): characters += units.count
        case .image, .unrecognized: characters += 4_800
        }
      })
  }

  private static func assistantTokens(_ content: [ProviderAssistantContent]) -> Int {
    tokens(
      content.reduce(into: 0) { characters, block in
        switch block {
        case .text(let text): characters += text.utf16.count
        case .textUTF16(let units): characters += units.count
        case .signedText(let text): characters += text.text.utf16.count
        case .reasoning(let reasoning): characters += reasoning.text.utf16.count
        case .toolCall(let call): characters += call.name.utf16.count + jsonLength(call.arguments)
        case .unrecognized: break
        }
      })
  }

  // JSON.stringify counts UTF-16 code units. Object order has no effect on
  // length, and a schema need not be serialized just to count it.
  private static func jsonLength(_ value: JSONValue) -> Int {
    switch value {
    case .null: return 4
    case .bool(let flag): return flag ? 4 : 5
    case .integer(let number): return numberLength(Double(number))
    case .number(let number): return numberLength(number)
    case .string(let text): return quotedLength(text)
    case .array(let items):
      return items.reduce(2 + max(0, items.count - 1)) { $0 + jsonLength($1) }
    case .object(let object):
      return object.reduce(2 + max(0, object.count - 1)) {
        $0 + quotedLength($1.key) + 1 + jsonLength($1.value)
      }
    case .orderedObject(let members):
      return members.reduce(2 + max(0, members.count - 1)) {
        $0 + quotedLength($1.key) + 1 + jsonLength($1.value)
      }
    }
  }

  private static func quotedLength(_ text: String) -> Int {
    text.utf16.reduce(into: 2) { count, unit in
      switch unit {
      case 8, 9, 10, 12, 13, 34, 92: count += 2
      case 0..<32: count += 6
      default: count += 1
      }
    }
  }

  private static func numberLength(_ value: Double) -> Int {
    guard value.isFinite else { return 4 }
    if value == 0 { return 1 }
    let text = String(abs(value))
    let sign = value < 0 ? 1 : 0
    guard let e = text.firstIndex(of: "e"), let exponent = Int(text[text.index(after: e)...]) else {
      return sign + text.count - (text.hasSuffix(".0") ? 2 : 0)
    }
    let mantissa = text[..<e]
    if exponent < -6 || exponent >= 21 {
      return sign + mantissa.count + 2 + String(abs(exponent)).count
    }
    let digits = mantissa.count - (mantissa.contains(".") ? 1 : 0)
    if exponent < 0 { return sign + 1 - exponent + digits }
    return sign + (exponent + 1 >= digits ? exponent + 1 : digits + 1)
  }
}
