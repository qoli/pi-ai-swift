enum StandardWireProtocols {
  static let supportedProtocolIDs = Set(make().map(\.protocolID))

  static func make() -> [any WireProtocolAdapter] {
    [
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
  }
}
