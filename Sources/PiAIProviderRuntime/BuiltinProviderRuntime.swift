import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct BuiltinProviderRuntime: ProviderRuntime {
  private let registry: BuiltinProviderRegistry
  private let kernel: ProviderRuntimeKernel
  private let modelStore: ProviderModelStore
  private let credentialStore: any ProviderCredentialStore
  private let streamingTransport: any ProviderHTTPStreamingTransport
  private let authorizationTransport: any ProviderHTTPTransport
  private let authorizationConfiguration: ProviderAuthorizationConfiguration
  private let installation: ProviderInstallationContext
  private let wireObserver: ProviderWireObserver?
  private let webSocketTransport: any ProviderWebSocketTransport
  private let cloudAuthorizationResolver: ProviderCloudAuthorizationResolver?
  private let requestTransportResolver: ProviderRequestTransportResolver?
  private let cloudCredentialSources = ProviderCloudCredentialSources()
  private let codexSessions = CodexWebSocketSessions()
  private let radiusAuthorization: RadiusOAuthAuthorizationAdapter
  private let radiusRefreshCoordinator: CredentialRefreshCoordinator

  public init(
    installation: ProviderInstallationContext,
    credentialStore: any ProviderCredentialStore,
    streamingTransport: any ProviderHTTPStreamingTransport =
      URLSessionProviderHTTPStreamingTransport(),
    authorizationTransport: any ProviderHTTPTransport = URLSessionProviderHTTPTransport(),
    radiusCatalogPersistenceURL: URL? = nil,
    wireObserver: ProviderWireObserver? = nil,
    webSocketTransport: any ProviderWebSocketTransport = URLSessionProviderWebSocketTransport(),
    authorizationConfiguration: ProviderAuthorizationConfiguration = .init(),
    cloudAuthorizationResolver: ProviderCloudAuthorizationResolver? = nil,
    requestTransportResolver: ProviderRequestTransportResolver? = nil
  ) throws {
    let registry = try BuiltinProviderRegistry.load(
      includeUltra: authorizationConfiguration.googleAIUltra != nil)
    self.registry = registry
    self.credentialStore = credentialStore
    self.streamingTransport = streamingTransport
    self.authorizationTransport = authorizationTransport
    self.authorizationConfiguration = authorizationConfiguration
    self.installation = installation
    self.wireObserver = wireObserver
    self.webSocketTransport = webSocketTransport
    self.cloudAuthorizationResolver = cloudAuthorizationResolver
    self.requestTransportResolver = requestTransportResolver
    radiusAuthorization = RadiusOAuthAuthorizationAdapter(
      transport: authorizationTransport, gateway: authorizationConfiguration.radiusGateway
    )
    radiusRefreshCoordinator = CredentialRefreshCoordinator(
      credentialStore: credentialStore
    )
    modelStore = try ProviderModelStore(
      expectedRevision: registry.upstreamRevision,
      radiusGateway: authorizationConfiguration.radiusGateway,
      persistenceURL: radiusCatalogPersistenceURL
    )
    kernel = try Self.makeKernel(
      registry: registry,
      credentialStore: credentialStore,
      streamingTransport: streamingTransport,
      authorizationTransport: authorizationTransport,
      wireObserver: wireObserver,
      webSocketTransport: webSocketTransport,
      codexSessions: codexSessions,
      authorizationConfiguration: authorizationConfiguration,
      installation: installation,
      cloudAuthorizationResolver: cloudAuthorizationResolver,
      cloudCredentialSources: cloudCredentialSources,
      requestTransportResolver: requestTransportResolver
    )
  }

  public func catalog() async throws -> ProviderCatalog {
    let (runtime, recommendation) = try await radiusKernel(refreshFromNetwork: true)
    let catalog = try await runtime.catalog()
    guard let recommendation else { return catalog }
    return ProviderCatalog(
      revision: catalog.revision,
      providers: catalog.providers.map { provider in
        guard provider.id == "radius" else { return provider }
        return ProviderDescriptor(
          id: provider.id, name: provider.name,
          authorizationMethods: provider.authorizationMethods, models: provider.models,
          availability: provider.availability, defaultModelID: recommendation)
      })
  }

  public func authorize(
    _ operation: AuthorizationOperation,
    interaction: @escaping AuthorizationInteraction
  ) async throws -> AuthorizationState {
    try await kernel.authorize(operation, interaction: interaction)
  }

  public func stream(
    _ request: ProviderRequest
  ) -> AsyncThrowingStream<ProviderEvent, any Error> {
    guard request.providerID == RadiusOAuthAuthorizationAdapter.providerID else {
      return kernel.stream(request)
    }
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let (runtime, _) = try await radiusKernel(refreshFromNetwork: true)
          for try await event in runtime.stream(request) {
            continuation.yield(event)
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func radiusKernel(
    refreshFromNetwork: Bool
  ) async throws -> (ProviderRuntimeKernel, String?) {
    var recommendation: String?
    var records = await modelStore.records(
      providerID: RadiusOAuthAuthorizationAdapter.providerID
    )
    let credential = try await radiusAuthorization.resolveCredential(
      providerID: RadiusOAuthAuthorizationAdapter.providerID,
      credentialStore: credentialStore,
      refreshCoordinator: radiusRefreshCoordinator
    )
    if refreshFromNetwork, let credential {
      let gateway = try radiusGateway()
      var request = URLRequest(url: gateway.appending(path: "v1/config"))
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      switch credential {
      case .apiKey(let value):
        request.setValue("Bearer \(value.key)", forHTTPHeaderField: "Authorization")
      case .oauth(let value):
        request.setValue("Bearer \(value.accessToken)", forHTTPHeaderField: "Authorization")
      }
      let response = try await authorizationTransport.send(request)
      guard (200..<300).contains(response.statusCode) else {
        throw ProviderRuntimeFailure(
          code: .transportFailed,
          message: "Radius gateway config request failed (HTTP \(response.statusCode))",
          providerID: RadiusOAuthAuthorizationAdapter.providerID,
          operation: "radius.catalog.refresh",
          causeDescription: nil
        )
      }
      let accepted = try await modelStore.refreshRadius {
        ProviderModelRefreshPayload(
          data: response.body,
          checkedAt: Date(),
          etag: response.headers.first {
            $0.key.lowercased() == "etag"
          }?.value
        )
      }
      if accepted {
        recommendation = try JSONValue(jsonData: response.body).objectValue?.string("defaultModel")
      }
      records = await modelStore.records(
        providerID: RadiusOAuthAuthorizationAdapter.providerID
      )
    }
    let providers = registry.providers.map { record in
      record.id == RadiusOAuthAuthorizationAdapter.providerID
        ? record.replacingModels(with: records) : record
    }
    return (
      try Self.makeKernel(
        registry: BuiltinProviderRegistry(
          upstreamRevision: registry.upstreamRevision,
          providers: providers
        ),
        credentialStore: credentialStore,
        streamingTransport: streamingTransport,
        authorizationTransport: authorizationTransport,
        wireObserver: wireObserver,
        webSocketTransport: webSocketTransport,
        codexSessions: codexSessions,
        authorizationConfiguration: authorizationConfiguration,
        installation: installation,
        cloudAuthorizationResolver: cloudAuthorizationResolver,
        cloudCredentialSources: cloudCredentialSources,
        requestTransportResolver: requestTransportResolver
      ), recommendation
    )
  }

  private func radiusGateway() throws -> URL {
    let raw = try RadiusOAuthAuthorizationAdapter.origin(
      authorizationConfiguration.radiusGateway ?? RadiusOAuthAuthorizationAdapter.defaultGateway)
    guard let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host != nil
    else {
      throw ProviderRuntimeFailure(
        code: .invalidCredential,
        message: "Radius credential gateway metadata is invalid",
        providerID: RadiusOAuthAuthorizationAdapter.providerID,
        operation: "radius.catalog.gateway",
        causeDescription: nil
      )
    }
    return url
  }

  private static func makeKernel(
    registry: BuiltinProviderRegistry,
    credentialStore: any ProviderCredentialStore,
    streamingTransport: any ProviderHTTPStreamingTransport,
    authorizationTransport: any ProviderHTTPTransport,
    wireObserver: ProviderWireObserver?,
    webSocketTransport: any ProviderWebSocketTransport,
    codexSessions: CodexWebSocketSessions,
    authorizationConfiguration: ProviderAuthorizationConfiguration,
    installation: ProviderInstallationContext,
    cloudAuthorizationResolver: ProviderCloudAuthorizationResolver?,
    cloudCredentialSources: ProviderCloudCredentialSources,
    requestTransportResolver: ProviderRequestTransportResolver?
  ) throws -> ProviderRuntimeKernel {
    let definitions = try registry.providers.map {
      try makeDefinition(
        $0,
        authorizationTransport: authorizationTransport,
        configuration: authorizationConfiguration,
        installation: installation
      )
    }
    return try ProviderRuntimeKernel(
      catalogRevision: registry.upstreamRevision,
      providers: definitions,
      wireProtocols: StandardWireProtocols.make(
        includeUltra: authorizationConfiguration.googleAIUltra != nil),
      credentialStore: credentialStore,
      transport: streamingTransport,
      wireObserver: wireObserver,
      webSocketTransport: webSocketTransport,
      codexSessions: codexSessions,
      cloudAuthorizationResolver: cloudAuthorizationResolver,
      cloudCredentialSources: cloudCredentialSources,
      authenticationContext: authorizationConfiguration.authenticationContext,
      requestTransportResolver: requestTransportResolver
    )
  }

  private static func makeDefinition(
    _ record: BuiltinProviderRecord,
    authorizationTransport: any ProviderHTTPTransport,
    configuration: ProviderAuthorizationConfiguration,
    installation: ProviderInstallationContext
  ) throws -> ProviderDefinition {
    var methods = record.authorizationMethodIDs.map { methodID in
      switch methodID {
      case "apiKey":
        AuthorizationMethodDescriptor(
          id: "api-key",
          kind: .apiKey,
          label: "\(record.name) credential"
        )
      case "oauth":
        AuthorizationMethodDescriptor(
          id: "oauth",
          kind: .oauth,
          label: "Sign in to \(record.name)"
        )
      default:
        AuthorizationMethodDescriptor(
          id: methodID,
          kind: .apiKey,
          label: "\(record.name) credential"
        )
      }
    }
    if record.id == OpenAICodexOAuthClient.providerID {
      methods.append(.init(id: "oauth-browser", kind: .oauth, label: "Browser login"))
    }
    if record.id == AnthropicOAuthAuthorizationAdapter.providerID {
      methods.append(.init(id: "oauth-copy-code", kind: .oauth, label: "Copy authorization code"))
    }
    methods = methods.map { method in
      .init(
        id: method.id, kind: method.kind, label: method.label,
        oauthMetadata: method.kind == .oauth ? .builtin(providerID: record.id) : nil)
    }
    var adapters: [String: any ProviderAuthorizationAdapter] = [:]
    for method in methods {
      switch method.id {
      case "api-key" where CloudflareAuthorizationAdapter.providerIDs.contains(record.id):
        adapters[method.id] = CloudflareAuthorizationAdapter(
          providerID: record.id, methodID: method.id)
      case "api-key":
        adapters[method.id] = APIKeyAuthorizationAdapter(
          providerID: record.id,
          methodID: method.id,
          label: method.label
        )
      case let methodID
      where record.id == OpenAICodexOAuthClient.providerID
        && ["oauth", "oauth-browser"].contains(methodID):
        adapters[method.id] = OpenAICodexAuthorizationAdapter(
          transport: authorizationTransport, clock: SystemProviderOAuthClock(),
          agentName: configuration.agentName
        )
      case "oauth" where record.id == KimiCodingOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = KimiCodingOAuthAuthorizationAdapter(
          transport: authorizationTransport
        )
      case "oauth" where record.id == MetaOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = MetaOAuthAuthorizationAdapter(transport: authorizationTransport)
      case "oauth" where record.id == OpenAIChatGPTAuthorizationAdapter.providerID:
        adapters[method.id] = OpenAIChatGPTAuthorizationAdapter(
          transport: authorizationTransport,
          deviceID: installation.deviceID, agentName: configuration.chatGPTAgentName)
      case let methodID
      where record.id == AnthropicOAuthAuthorizationAdapter.providerID
        && ["oauth", "oauth-copy-code"].contains(methodID):
        adapters[method.id] = AnthropicOAuthAuthorizationAdapter(
          transport: authorizationTransport,
          callbackURL: configuration.callbackURLs[record.id] ?? URL(
            string: "http://localhost:53692/callback")!
        )
      case "oauth" where record.id == GitHubCopilotOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = GitHubCopilotOAuthAuthorizationAdapter(
          transport: authorizationTransport
        )
      case "oauth" where record.id == OpenRouterOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = OpenRouterOAuthAuthorizationAdapter(
          transport: authorizationTransport,
          callbackURL: configuration.callbackURLs[record.id] ?? URL(
            string: "pi-ai-swift://oauth/openrouter")!
        )
      case "oauth" where record.id == XAIOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = XAIOAuthAuthorizationAdapter(
          transport: authorizationTransport
        )
      case "oauth" where record.id == UltraAuthorization.id:
        guard let client = configuration.googleAIUltra else {
          throw ProviderRuntimeFailure(
            code: .invalidCredential, message: "Missing Google AI Ultra client",
            providerID: record.id, operation: "ultra.client", causeDescription: nil)
        }
        adapters[method.id] = UltraAuthorization(
          client: client, transport: authorizationTransport, clock: SystemProviderOAuthClock())
      case "oauth" where record.id == RadiusOAuthAuthorizationAdapter.providerID:
        adapters[method.id] = RadiusOAuthAuthorizationAdapter(
          transport: authorizationTransport, gateway: configuration.radiusGateway,
          product: configuration.radiusProduct, redirect: configuration.radiusRedirect,
          deviceLink: configuration.deviceLink
        )
      default:
        adapters[method.id] = UnimplementedAuthorizationAdapter(
          providerID: record.id,
          methodID: method.id
        )
      }
    }
    return ProviderDefinition(
      descriptor: ProviderDescriptor(
        id: record.id,
        name: record.name,
        authorizationMethods: methods,
        models: record.models
      ),
      baseURL: record.baseURL,
      headers: record.headers,
      modelConfigurations: record.modelConfigurations,
      credentialRequirement: .required,
      authorization: try CompositeAuthorizationAdapter(
        providerID: record.id,
        methods: adapters
      )
    )
  }
}
