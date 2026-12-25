enum StandardWireProtocols {
  static let supportedProtocolIDs = Set(make().map(\.protocolID))

  static func make(includeUltra: Bool = false) -> [any WireProtocolAdapter] {
    var protocols: [any WireProtocolAdapter] = [
      AnthropicMessagesAdapter(),
      OpenAICompletionsAdapter(),
      OpenAIResponsesAdapter(),
      OpenAIResponsesAdapter(
        protocolID: "azure-openai-responses",
        flavor: .azure
      ),
      OpenAIResponsesAdapter(
        protocolID: "openai-codex-responses",
        flavor: .codex
      ),
      GoogleGenerativeAIAdapter(),
      GoogleGenerativeAIAdapter(
        protocolID: "google-vertex",
        flavor: .vertex
      ),
      MistralConversationsAdapter(),
      PiMessagesAdapter(),
      BedrockConverseStreamAdapter(),
      ProviderImagesAdapter(protocolID: "openrouter-chat-images"),
      ProviderImagesAdapter(protocolID: "openrouter-images"),
      ProviderImagesAdapter(protocolID: "pi-image"),
      ProviderClassifierAdapter(protocolID: "typesafe-system-one"),
      ProviderClassifierAdapter(protocolID: "cloudflare-workers-ai-system-one"),
      ProviderClassifierAdapter(protocolID: "openai-decisions"),
      ProviderClassifierAdapter(protocolID: "llama-cpp-classify"),
      ProviderClassifierAdapter(protocolID: "pi-decision"),
    ]
    if includeUltra { protocols.append(GoogleInteractionsAdapter()) }
    return protocols
  }
}

struct ProviderImplementations: Encodable {
  let chatApis: [String]?
  let imageApis: [String]?
  let classifierApis: [String]?

  init(
    models: [[String: JSONValue]], single: Bool, chat: [String: Bool], images: [String: Bool],
    classifiers: [String: Bool], keys: [String: [String]]
  ) {
    func enabled(_ name: String, _ entries: [String: Bool]) -> [String]? {
      let values = (keys[name] ?? []).filter { entries[$0] == true }
      return values.isEmpty ? nil : values
    }
    if single {
      var seen = Set<String>()
      let values = models.compactMap { model -> String? in
        guard (model.string("type") ?? "chat") == "chat", let api = model.string("api"),
          seen.insert(api).inserted
        else { return nil }
        return api
      }
      chatApis = values.isEmpty ? nil : values
    } else {
      chatApis = enabled("chat", chat)
    }
    imageApis = enabled("images", images)
    classifierApis = enabled("classifiers", classifiers)
  }
}
