import Foundation

@testable import PiAIProviderRuntime

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

enum ImageRequestRetryFixtures {
  static func observe(_ spec: [String: JSONValue]) async throws -> JSONValue {
    let api = spec.string("protocolID")!
    let model = ProviderModel(
      id: "fixture", providerID: "fixture", name: "Fixture", protocolID: api,
      capabilities: .init(
        textInput: true, imageInput: false, toolCalling: false, reasoning: false,
        structuredOutput: false, imageGeneration: true),
      contextWindow: nil, maximumOutputTokens: nil)
    let context = WireProtocolContext(
      provider: .init(id: "fixture", name: "Fixture", authorizationMethods: [], models: [model]),
      model: model, baseURL: URL(string: "https://fixture.invalid/v1")!, headers: [:],
      credential: .apiKey(.init(key: "fixture", metadata: [:])),
      modelConfiguration: .init(
        protocolID: api, baseURL: nil, headers: [:],
        metadata: [
          "output": .array([.string("image")]),
          "cost": .object([
            "input": .integer(0), "output": .integer(0), "cacheRead": .integer(0),
            "cacheWrite": .integer(0),
          ]),
        ]),
      clock: ImageRetryClock())
    let request = ProviderRequest(
      id: spec.string("id")!, providerID: "fixture", modelID: "fixture",
      messages: [.user([.text("synthetic")])], tools: [],
      options: .init(
        maximumOutputTokens: nil, temperature: nil, reasoningEffort: nil, responseSchema: nil,
        providerOptions: [:], outputModality: .image),
      connectionOptions: .init(maximumRetries: spec.int("maximumRetries")))
    let transport = ImageRetryTransport()
    var reason = "error"
    do {
      for try await event in ProviderImagesAdapter(protocolID: api).stream(
        request, context: context, transport: transport)
      {
        if case .completed(let finish) = event { reason = finish.rawValue }
      }
    } catch let failure as ProviderRuntimeFailure {
      guard failure.code == .transportFailed else { throw failure }
    }
    var result = spec
    result["requests"] = .integer(Int64(await transport.requests))
    result["stopReason"] = .string(reason)
    return .object(result)
  }
}

private struct ImageRetryClock: ProviderOAuthClock {
  func now() -> Date { Date(timeIntervalSince1970: 0) }
  func sleep(for duration: Duration) async throws { try Task.checkCancellation() }
}

private actor ImageRetryTransport: ProviderHTTPStreamingTransport {
  private(set) var requests = 0
  func stream(_ request: URLRequest) async throws -> ProviderHTTPStreamingResponse {
    requests += 1
    let body =
      requests < 3
      ? #"{"error":{"message":"synthetic failure"}}"#
      : #"{"output":[],"data":[{"b64_json":"AAAA","media_type":"image/png"}],"choices":[{"finish_reason":"stop","message":{"images":[]}}]}"#
    return .init(
      statusCode: requests < 3 ? 503 : 200, headers: [:],
      body: AsyncThrowingStream {
        $0.yield(Data(body.utf8))
        $0.finish()
      })
  }
}
