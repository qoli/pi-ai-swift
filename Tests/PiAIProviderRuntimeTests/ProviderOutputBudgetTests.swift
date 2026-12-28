import Foundation
import Testing

@testable import PiAIProviderRuntime

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@Suite
struct ProviderOutputBudgetTests {
  private struct Cases<Item: Decodable>: Decodable {
    let upstreamRevision: String
    let cases: [Item]
  }

  private struct Input: Decodable {
    let id: String
    let window: Int
    let maximum: Int
    let previous: Int?
    let characters: Int?
    let requested: Int?
    let api: String?
    let model: String?
    let thinking: Int?

    func request() -> ProviderRequest {
      var messages: [ProviderMessage] = []
      var tools: [ProviderToolDefinition] = []
      func user(_ text: String, _ time: Int64) -> ProviderMessage {
        .userMessage(.init(content: [.text(text)], timestampMilliseconds: time))
      }
      func assistant(
        _ tokens: Int, _ time: Int64, content: [ProviderAssistantContent] = [.text("kept")]
      ) -> ProviderMessage {
        let cached = id == "cache-sum"
        return .assistantMessage(
          .init(
            content: content,
            source: .init(api: "openai-completions", providerID: "p", modelID: "m"),
            usage: .init(
              inputTokens: cached ? tokens - 60 : tokens, outputTokens: cached ? 10 : 0,
              reasoningTokens: nil, cachedInputTokens: cached ? 20 : 0,
              cacheWriteTokens: cached ? 30 : 0,
              totalTokens: cached ? 0 : tokens, providerMetadata: [:]),
            stopReason: id == "aborted" ? .aborted : id == "error" ? .error : .stop,
            timestampMilliseconds: time, providerMetadata: [:]))
      }
      if id == "mixed" {
        tools = [
          .init(
            name: "lookup", description: "search", inputSchema: .object(["type": .string("object")])
          )
        ]
        let image = ProviderImage.data(Data([0]), mimeType: "image/png")
        messages = [
          .system("system"), .user([.text("你好 🌍"), .image(image)]),
          assistant(
            0, 2,
            content: [
              .reasoning(.init(text: "why", signature: nil, providerMetadata: [:])), .text("next"),
              .toolCall(
                .init(
                  id: "a", name: "lookup",
                  arguments: .object(["x": .number(1e-7), "url": .string("a/b")]))),
            ]),
          .toolResult(
            .init(
              toolCallID: "a", toolName: "lookup", content: [.text("result"), .image(image)],
              isError: false)),
        ]
      }
      if id == "stale" { messages.append(.system("system")) }
      if id == "stale" || id == "newer-usage" { messages.append(user("summary", 200)) }
      if let previous { messages.append(assistant(previous, 100)) }
      if id == "newer-usage" { messages += [user("new prompt", 300), assistant(2000, 400)] }
      if let characters { messages.append(user(String(repeating: "x", count: characters), 500)) }
      return .init(
        id: id, providerID: "p", modelID: model ?? "m", messages: messages, tools: tools,
        options: .init(
          maximumOutputTokens: requested, temperature: nil,
          reasoningEffort: api == nil ? nil : .high, responseSchema: nil, providerOptions: [:],
          thinkingBudgets: thinking.map { [.high: $0] }))
    }
  }

  private struct Expected: Decodable {
    let id: String
    let tokens: Int
    let usageTokens: Int
    let trailingTokens: Int
    let lastUsageIndex: Int?
    let maximum: Int
    let thinking: Int?
  }

  @Test
  func requestLimitsMatchPinnedSimpleOptions() async throws {
    #if os(iOS)
      let root = try #require(Bundle(for: BudgetTransport.self).resourceURL).appending(
        path: "Differential")
    #else
      let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(
          path: "Fixtures/Differential")
    #endif
    let inputs = try JSONDecoder().decode(
      Cases<Input>.self, from: Data(contentsOf: root.appending(path: "Cases/output-budget.json")))
    let expected = try JSONDecoder().decode(
      Cases<Expected>.self,
      from: Data(contentsOf: root.appending(path: "Oracle/output-budget.json")))
    try #require(inputs.upstreamRevision == expected.upstreamRevision)
    try #require(inputs.cases.map(\.id) == expected.cases.map(\.id))
    for (input, result) in zip(inputs.cases, expected.cases) {
      let request = input.request()
      let estimate = ProviderOutputBudget.estimate(messages: request.messages, tools: request.tools)
      #expect(estimate.tokens == result.tokens, "source case \(input.id)")
      #expect(estimate.usageTokens == result.usageTokens)
      #expect(estimate.trailingTokens == result.trailingTokens)
      #expect(estimate.lastUsageIndex == result.lastUsageIndex)
      let transport = BudgetTransport()
      let runtime = try CustomProviderRuntime(
        providers: [
          .init(
            id: "p", baseURL: URL(string: "https://example.invalid/v1"),
            api: input.api ?? "openai-completions",
            models: [
              .init(
                id: request.modelID,
                capabilities: .init(
                  textInput: true, imageInput: true,
                  toolCalling: true, reasoning: input.api != nil, structuredOutput: false,
                  imageGeneration: false),
                contextWindow: input.window, maximumOutputTokens: input.maximum,
                metadata: input.api != nil
                  ? [:] : ["compat": .object(["maxTokensField": .string("max_completion_tokens")])])
            ])
        ],
        credentialStore: InMemoryProviderCredentialStore(credentials: [
          "p": .apiKey(.init(key: "fixture", metadata: [:]))
        ]),
        streamingTransport: transport)
      do {
        for try await _ in runtime.stream(request) {}
        Issue.record("Budget fixture unexpectedly completed")
      } catch is CancellationError {}
      #expect(await transport.thinking == result.thinking, "source case \(input.id)")
      let limit = await transport.maximum
      #expect(limit == result.maximum, "source case \(input.id)")
      #expect(request.options.maximumOutputTokens == input.requested)
    }
  }
}

private actor BudgetTransport: ProviderHTTPStreamingTransport {
  private(set) var maximum: Int?
  private(set) var thinking: Int?

  func stream(_ request: URLRequest) async throws -> ProviderHTTPStreamingResponse {
    let body = try decodeJSONObject(
      try #require(request.httpBody), providerID: "p", operation: "fixture")
    if let config = body.object("inferenceConfig") {
      maximum = config.int("maxTokens")
      thinking = body.object("additionalModelRequestFields")?.object("thinking")?.int(
        "budget_tokens")
    } else if let reasoning = body.object("thinking") {
      maximum = body.int("max_tokens")
      thinking = reasoning.int("budget_tokens")
    } else {
      maximum = body.int("max_completion_tokens")
      #expect(body["max_tokens"] == nil)
    }
    throw CancellationError()
  }
}
