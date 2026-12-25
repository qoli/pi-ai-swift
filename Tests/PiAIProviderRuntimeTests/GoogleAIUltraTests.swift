import Foundation
import Testing

@testable import PiAIProviderRuntime

@Suite struct GoogleAIUltraTests {
  @Test func registrationRequiresExplicitApplicationClient() async throws {
    let store = InMemoryProviderCredentialStore()
    let baseline = try BuiltinProviderRuntime(
      installation: .init(deviceID: nil), credentialStore: store)
    let original = try await baseline.catalog()
    #expect(!original.providers.contains { $0.id == "google-ai-ultra" })
    let runtime = try BuiltinProviderRuntime(
      installation: .init(deviceID: nil), credentialStore: store,
      authorizationConfiguration: .init(
        googleAIUltra: .init(
          clientID: "fixture", clientSecret: "fixture",
          redirectURL: URL(string: "http://localhost:8080/callback")!)))
    let catalog = try await runtime.catalog()
    #expect(catalog.providers.count == original.providers.count + 1)
    let ultra = try #require(catalog.providers.first { $0.id == "google-ai-ultra" })
    #expect(
      ultra.authorizationMethods.first?.oauthMetadata?.loginLabel
        == "Sign in with Google (AI Ultra)")
    #expect(ultra.models.count == 5)
    #expect(ultra.models.allSatisfy { $0.protocolID == "google-interactions" })
    #expect(
      Set(StandardWireProtocols.make(includeUltra: true).map(\.protocolID))
        == StandardWireProtocols.supportedProtocolIDs.union(["google-interactions"]))
  }
}
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

extension GoogleAIUltraTests {
  @Test func interactionsMatchPinnedSource() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    func read(_ folder: String) throws -> [String: JSONValue] {
      try #require(
        JSONValue(
          jsonData: Data(
            contentsOf: root.appending(
              path: "Fixtures/Differential/" + folder + "/google-interactions.json"))
        ).objectValue)
    }
    let fixture = try read("Cases")
    let oracle = try read("Oracle")
    let model = try #require(fixture.string("model"))
    let system = try #require(fixture.string("system"))
    let user = try #require(fixture.string("user"))
    for item in try #require(fixture.array("cases")) {
      let spec = try #require(item.objectValue)
      let id = try #require(spec.string("id"))
      let expected = try #require(oracle.object("cases")?[id]?.objectValue)
      let transport = InteractionsFixture(
        status: try #require(spec["status"]?.integerValue), body: try #require(spec.string("body")))
      let store = InMemoryProviderCredentialStore(credentials: [
        "google-ai-ultra": .oauth(
          .init(
            accessToken: "fixture", refreshToken: "fixture", expiresAt: .distantFuture,
            metadata: [:]))
      ])
      let runtime = try BuiltinProviderRuntime(
        installation: .init(deviceID: nil), credentialStore: store, streamingTransport: transport,
        authorizationConfiguration: .init(
          googleAIUltra: .init(
            clientID: "fixture", clientSecret: "fixture",
            redirectURL: URL(string: "http://localhost:8080/callback")!)))
      let request = ProviderRequest(
        id: id, providerID: "google-ai-ultra", modelID: model,
        messages: [.system(system), .user([.text(user)])], tools: [],
        options: .init(
          maximumOutputTokens: 128, temperature: nil, reasoningEffort: .low, responseSchema: nil,
          providerOptions: [:]))
      var snapshot: ProviderResponseSnapshot?
      var failure: ProviderRuntimeFailure?
      var text = ""
      do {
        for try await event in runtime.stream(request) {
          if case .responseSnapshot(let s) = event { snapshot = s }
          if case .textDelta(let delta) = event { text += delta }
        }
      } catch let error as ProviderRuntimeFailure { failure = error }
      let wire = try #require(await transport.sent)
      #expect(wire.url?.absoluteString == expected.string("url"))
      #expect(wire.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
      let payload = try JSONValue(jsonData: #require(wire.httpBody))
      #expect(payload == expected["payload"])
      if let message = expected.string("error") {
        #expect(failure?.code == .transportFailed)
        #expect(failure?.message == message)
        #expect(snapshot == nil)
      } else {
        #expect(failure == nil)
        let response = try #require(snapshot)
        #expect(response.responseID == expected.string("responseID"))
        #expect(response.rawFinishReason == expected.string("rawStop"))
        #expect(response.finishReason == (expected.string("stop") == "length" ? .length : .stop))
        #expect(response.usage?.totalTokens == expected["tokens"]?.integerValue)
        #expect(text == expected.array("content")?.first?.objectValue?.string("text"))
      }
    }
  }
}
private actor InteractionsFixture: ProviderHTTPStreamingTransport {
  let status: Int
  let body: String
  var sent: URLRequest?
  init(status: Int, body: String) {
    self.status = status
    self.body = body
  }
  func stream(_ request: URLRequest) async throws -> ProviderHTTPStreamingResponse {
    sent = request
    return .init(
      statusCode: status, headers: [:],
      body: AsyncThrowingStream { continuation in
        continuation.yield(Data(body.utf8))
        continuation.finish()
      })
  }
}
