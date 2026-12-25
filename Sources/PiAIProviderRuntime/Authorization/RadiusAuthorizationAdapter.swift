import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct RadiusOAuthAuthorizationAdapter: ProviderAuthorizationAdapter {
  static let providerID = "radius"
  static let defaultGateway = "https://radius.pi.dev"
  private static let clientID = "pi-gateway"
  private static let scope = "gateway offline_access"
  private static let redirectURI = "http://127.0.0.1:1456/oauth/callback"

  private let transport: any ProviderHTTPTransport
  private let clock: any ProviderOAuthClock
  private let configuredGateway: String?
  private let product: String?
  private let redirect: ProviderAuthorizationConfiguration.RadiusRedirect?
  private let deviceLink: ProviderAuthorizationConfiguration.DeviceLink?

  private static func endpoint(_ gateway: URL) throws -> URL {
    let origin = try Self.origin(gateway.absoluteString)
    guard let url = URL(string: origin) else {
      throw oauthFailure(
        .invalidCredential, providerID: providerID, operation: "radius.gateway",
        message: "Radius gateway URL is invalid")
    }
    return url
  }

  static func origin(_ raw: String) throws -> String {
    guard let url = URL(string: normalizeGateway(raw)), let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme), let host = url.host?.lowercased(), !host.isEmpty
    else {
      throw oauthFailure(
        .invalidCredential, providerID: providerID, operation: "radius.gateway",
        message: "Radius gateway URL is invalid")
    }
    var origin = scheme + "://" + host
    if let port = url.port, port != (scheme == "https" ? 443 : 80) { origin += ":\(port)" }
    return origin
  }

  private func validate(_ credential: OAuthCredential) throws {
    let origin = try Self.origin(configuredGateway ?? Self.defaultGateway)
    if let issuer = credential.metadata["gateway"], issuer != origin {
      throw failure(
        "This Radius sign-in is from \(issuer), not \(origin). Sign in to Radius again.")
    }
  }

  func requestAuthorization(for credential: ProviderCredential?) throws
    -> ProviderRequestAuthorization
  {
    if case .oauth(let value) = credential { try validate(value) }
    return .init(credential: credential, headers: [:])
  }

  init(
    transport: any ProviderHTTPTransport,
    clock: any ProviderOAuthClock = SystemProviderOAuthClock(),
    gateway: String? = nil, product: String? = nil,
    redirect: ProviderAuthorizationConfiguration.RadiusRedirect? = nil,
    deviceLink: ProviderAuthorizationConfiguration.DeviceLink? = nil
  ) {
    self.product = product
    self.redirect = redirect
    self.deviceLink = deviceLink
    self.transport = transport
    self.clock = clock
    configuredGateway = gateway.map(Self.normalizeGateway)
  }

  func authorize(
    _ operation: AuthorizationOperation,
    interaction: @escaping AuthorizationInteraction,
    credentialStore: any ProviderCredentialStore
  ) async throws -> AuthorizationState {
    switch operation {
    case .logout(let providerID):
      try require(providerID)
      try await credentialStore.delete(providerID: providerID)
      return .disconnected(providerID: providerID)
    case .login(let providerID, let methodID):
      try require(providerID)
      guard methodID == "oauth" else { throw failure("unsupported authorization method") }
      try Task.checkCancellation()
      let gateway = try await requestGateway(interaction)
      let method = try await requestLoginMethod(interaction)
      let credential: OAuthCredential
      switch method {
      case "device-code":
        credential = try await loginWithDeviceCode(
          gateway: gateway,
          interaction: interaction
        )
      case "browser":
        credential = try await loginWithBrowser(
          gateway: gateway,
          interaction: interaction
        )
      default:
        throw failure("unknown Radius login method: \(method)")
      }
      _ = try await credentialStore.modify(providerID: providerID) { _ in
        .oauth(credential)
      }
      return .connected(
        ProviderAccount(
          providerID: providerID,
          accountID: nil,
          authorizationKind: .oauth,
          expiresAt: credential.expiresAt
        )
      )
    }
  }

  var oauthRefresh: CredentialRefreshCoordinator.RefreshOperation? {
    { credential in
      try validate(credential)
      guard let gateway = URL(string: configuredGateway ?? Self.defaultGateway),
        let scheme = gateway.scheme?.lowercased(),
        ["http", "https"].contains(scheme),
        gateway.host != nil
      else {
        throw oauthFailure(
          .invalidCredential,
          providerID: Self.providerID,
          operation: "radius.oauth.refresh",
          message: "Radius OAuth credential is missing gateway metadata"
        )
      }
      return try await token(
        gateway: gateway,
        fields: [
          "grant_type": "refresh_token",
          "client_id": Self.clientID,
          "refresh_token": credential.refreshToken,
        ],
        operation: "radius.oauth.refresh"
      )
    }
  }
  var oauthNow: @Sendable () -> Date { { clock.now() } }

  func resolveCredential(
    providerID: String,
    credentialStore: any ProviderCredentialStore,
    refreshCoordinator: CredentialRefreshCoordinator
  ) async throws -> ProviderCredential? {
    try require(providerID)
    guard let stored = try await credentialStore.read(providerID: providerID) else {
      return nil
    }
    guard case .oauth(let optimistic) = stored else { return stored }
    try validate(optimistic)
    let refreshed = try await refreshCoordinator.credential(
      providerID: providerID,
      optimisticCredential: optimistic,
      now: oauthNow,
      refresh: oauthRefresh!
    )
    if let refreshed { try validate(refreshed) }
    return refreshed.map(ProviderCredential.oauth)
  }

  private func requestGateway(
    _ interaction: @escaping AuthorizationInteraction
  ) async throws -> URL {
    if let configuredGateway {
      guard let url = URL(string: configuredGateway) else {
        throw failure("Radius gateway URL is invalid")
      }
      return url
    }
    let response = try await interaction(
      .prompt(
        providerID: Self.providerID,
        id: "radius-gateway",
        message: "Radius gateway URL (leave empty for radius.pi.dev)",
        kind: .text
      )
    )
    guard case .value(let input) = response else {
      throw failure("Radius gateway prompt did not return a value")
    }
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw = trimmed.isEmpty ? Self.defaultGateway : trimmed
    let normalized = raw.contains("://") ? raw : "https://\(raw)"
    guard let url = URL(string: normalized),
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host != nil,
      let result = URL(
        string: url.absoluteString.trimmingCharacters(
          in: CharacterSet(charactersIn: "/")
        ))
    else {
      throw failure("Radius gateway URL is invalid")
    }
    return result
  }

  static func normalizeGateway(_ value: String) -> String {
    let lower = value.lowercased()
    var result =
      lower.hasPrefix("http://") || lower.hasPrefix("https://") ? value : "https://" + value
    while result.hasSuffix("/") { result.removeLast() }
    return result
  }

  private func requestLoginMethod(
    _ interaction: @escaping AuthorizationInteraction
  ) async throws -> String {
    let response = try await interaction(
      .choice(
        providerID: Self.providerID,
        id: "radius-login-method",
        message: "Sign in:",
        options: [
          .init(id: "browser", label: "Browser", isDefault: true),
          .init(id: "device-code", label: "Code"),
        ]
      )
    )
    guard case .value(let method) = response else {
      throw failure("Radius login method prompt did not return a value")
    }
    try Task.checkCancellation()
    return method
  }

  private func loginWithDeviceCode(
    gateway: URL,
    interaction: @escaping AuthorizationInteraction
  ) async throws -> OAuthCredential {
    let response = try await transport.send(
      oauthFormRequest(
        url: try Self.endpoint(gateway).appending(path: "v1/oauth/device"),
        fields: ["client_id": Self.clientID, "scope": Self.scope].merging(
          product.map { ["product": $0] } ?? [:]
        ) { _, new in new }
      )
    )
    let body = try oauthResponseObject(
      response,
      providerID: Self.providerID,
      operation: "radius.oauth.device.start"
    )
    guard let deviceCode = body.string("device_code"), !deviceCode.isEmpty,
      let userCode = body.string("user_code"), !userCode.isEmpty,
      let verification = body.string("verification_uri"),
      let expiresIn = body.int("expires_in"), expiresIn > 0
    else { throw failure("Radius device authorization response is malformed") }
    guard let verificationURL = URL(string: verification),
      let verificationScheme = verificationURL.scheme?.lowercased(),
      ["http", "https"].contains(verificationScheme), verificationURL.host != nil
    else {
      throw failure("Untrusted verification_uri in Radius OAuth device authorization response")
    }
    if let raw = body.string("verification_uri_complete"), let link = URL(string: raw),
      ["https", "http"].contains(link.scheme?.lowercased() ?? ""), link.host != nil
    {
      try await deviceLink?(Self.providerID, link)
    }
    var interval = body.int("interval") ?? 5
    guard interval > 0 else { throw failure("Radius device polling interval is invalid") }
    let expiresAt = clock.now().addingTimeInterval(TimeInterval(expiresIn))
    let acknowledgement = try await interaction(
      .deviceCode(
        providerID: Self.providerID,
        userCode: userCode,
        verificationURL: verificationURL,
        expiresAt: expiresAt,
        pollingInterval: .seconds(interval)
      )
    )
    guard acknowledgement == .acknowledged else {
      throw failure("Radius device authorization was not acknowledged")
    }
    while clock.now() < expiresAt {
      try Task.checkCancellation()
      let tokenResponse = try await transport.send(
        oauthFormRequest(
          url: try Self.endpoint(gateway).appending(path: "v1/oauth/token"),
          fields: [
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "client_id": Self.clientID,
            "device_code": deviceCode,
          ]
        )
      )
      if (200..<300).contains(tokenResponse.statusCode) {
        return try tokenCredential(
          tokenResponse,
          gateway: gateway,
          operation: "radius.oauth.device.poll"
        )
      }
      let error = try decodeJSONObject(
        tokenResponse.body,
        providerID: Self.providerID,
        operation: "radius.oauth.device.poll"
      ).string("error")
      switch error {
      case "authorization_pending": break
      case "slow_down": interval += 5
      case "expired_token": throw failure("Radius device authorization expired")
      case "access_denied": throw failure("Radius device authorization was denied")
      default:
        throw failure("Radius device token polling failed (HTTP \(tokenResponse.statusCode))")
      }
      let remaining = expiresAt.timeIntervalSince(clock.now())
      if remaining > 0 { try await clock.sleep(for: .seconds(min(Double(interval), remaining))) }
    }
    throw failure("Radius device authorization timed out")
  }

  private func loginWithBrowser(
    gateway: URL,
    interaction: @escaping AuthorizationInteraction
  ) async throws -> OAuthCredential {
    var discoveryRequest = URLRequest(url: try Self.endpoint(gateway).appending(path: "v1/oauth"))
    discoveryRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    let discovery = try oauthResponseObject(
      try await transport.send(discoveryRequest),
      providerID: Self.providerID,
      operation: "radius.oauth.discovery"
    )
    guard let endpoint = discovery.string("authorizationEndpoint"),
      var components = URLComponents(string: endpoint),
      let authorizationScheme = components.scheme?.lowercased(),
      ["http", "https"].contains(authorizationScheme)
    else { throw failure("Invalid Radius OAuth config from \(gateway.absoluteString)") }
    let pkce = try OAuthPKCE.make()
    let redirectURI = try await redirect?(pkce.state)?.absoluteString ?? Self.redirectURI
    components.queryItems = [
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "client_id", value: Self.clientID),
      URLQueryItem(name: "redirect_uri", value: redirectURI),
      URLQueryItem(name: "scope", value: Self.scope),
      URLQueryItem(name: "code_challenge", value: pkce.challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "handoff", value: "url"),
      URLQueryItem(name: "state", value: pkce.state),
    ]
    if let product { components.queryItems?.append(.init(name: "product", value: product)) }
    guard let authorizationURL = components.url else {
      throw failure("Radius authorization URL is invalid")
    }
    let callback = try await interaction(
      .openURL(
        providerID: Self.providerID,
        url: authorizationURL,
        callbackScheme: nil
      )
    )
    let raw: String
    switch callback {
    case .callbackURL(let value): raw = value.absoluteString
    case .value(let value): raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
    default: throw failure("Expected the full address")
    }
    guard let url = URLComponents(string: raw), url.scheme != nil else {
      throw failure("Expected the full address")
    }
    let items = url.queryItems ?? []
    if let error = items.first(where: { $0.name == "error" })?.value {
      throw failure(
        "Radius authorization failed: "
          + (items.first(where: { $0.name == "error_description" })?.value ?? error))
    }
    guard items.first(where: { $0.name == "state" })?.value == pkce.state else {
      throw failure("State mismatch")
    }
    let code = try oauthAuthorizationCode(
      callback,
      expectedState: pkce.state,
      providerID: Self.providerID
    )
    return try await token(
      gateway: gateway,
      fields: [
        "grant_type": "authorization_code",
        "client_id": Self.clientID,
        "redirect_uri": redirectURI,
        "code": code,
        "code_verifier": pkce.verifier,
      ],
      operation: "radius.oauth.exchange"
    )
  }

  private func token(
    gateway: URL,
    fields: [String: String],
    operation: String
  ) async throws -> OAuthCredential {
    let request = try oauthFormRequest(
      url: try Self.endpoint(gateway).appending(path: "v1/oauth/token"),
      fields: fields
    )
    let response = try await transport.send(request)
    return try tokenCredential(
      response,
      gateway: gateway,
      operation: operation
    )
  }

  private func tokenCredential(
    _ response: ProviderHTTPResponse,
    gateway: URL,
    operation: String
  ) throws -> OAuthCredential {
    if !(200..<300).contains(response.statusCode) {
      let text = String(decoding: response.body, as: UTF8.self)
      let parsed = try? JSONValue(jsonData: response.body)
      let error = parsed?.objectValue?.string("error").flatMap { $0.isEmpty ? nil : $0 }
      let description = parsed == nil ? text : parsed?.objectValue?.string("error_description")
      let detail: String
      if let error {
        detail = description.flatMap { $0.isEmpty ? nil : $0 }.map { error + ": " + $0 } ?? error
      } else {
        detail = description.flatMap { $0.isEmpty ? nil : $0 } ?? String(response.statusCode)
      }
      throw oauthFailure(
        .authorizationFailed, providerID: Self.providerID, operation: operation,
        message: "Radius OAuth token request failed: " + detail)
    }
    let body = try oauthResponseObject(
      response,
      providerID: Self.providerID,
      operation: operation
    )
    var metadata = ["gateway": try Self.origin(gateway.absoluteString)]
    if let scope = body.string("scope") { metadata["scope"] = scope }
    return try oauthCredential(
      body,
      providerID: Self.providerID,
      operation: operation,
      now: clock.now(),
      expirySkew: 60,
      metadata: metadata
    )
  }

  private func require(_ providerID: String) throws {
    guard providerID == Self.providerID else { throw failure("provider mismatch") }
  }

  private func failure(_ message: String) -> ProviderRuntimeFailure {
    oauthFailure(
      .authorizationFailed,
      providerID: Self.providerID,
      operation: "radius.oauth",
      message: message
    )
  }
}
