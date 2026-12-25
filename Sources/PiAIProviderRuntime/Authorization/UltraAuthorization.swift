import Foundation

#if canImport(CryptoKit)
  import CryptoKit
#else
  import Crypto
#endif
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct GoogleAIUltraClient: Sendable {
  public let clientID: String
  public let clientSecret: String
  public let redirectURL: URL
  public init(clientID: String, clientSecret: String, redirectURL: URL) {
    self.clientID = clientID
    self.clientSecret = clientSecret
    self.redirectURL = redirectURL
  }
}

struct UltraAuthorization: ProviderAuthorizationAdapter {
  static let id = "google-ai-ultra"
  let client: GoogleAIUltraClient
  let transport: any ProviderHTTPTransport
  let clock: any ProviderOAuthClock
  private let endpoint = "https://oauth2.googleapis.com/token"
  private let quota = "https://www.googleapis.com/auth/generative-language.peruserquota"
  private let signIn = "Your Google AI Ultra plan sign-in is no longer valid. Please sign in again."
  var supportsPrimaryAuthorization: Bool { false }
  var oauthNow: @Sendable () -> Date { { clock.now() } }

  private func failure(_ message: String) -> ProviderRuntimeFailure {
    oauthFailure(
      .authorizationFailed, providerID: Self.id, operation: "google-ai-ultra.oauth",
      message: message)
  }

  func requestAuthorization(for credential: ProviderCredential?) throws
    -> ProviderRequestAuthorization
  {
    guard case .oauth(let value) = credential else { return .init(credential: nil, headers: [:]) }
    return .init(credential: nil, headers: ["Authorization": "Bearer " + value.accessToken])
  }

  func authorize(
    _ operation: AuthorizationOperation, interaction: @escaping AuthorizationInteraction,
    credentialStore: any ProviderCredentialStore
  ) async throws -> AuthorizationState {
    if case .logout = operation {
      try await credentialStore.delete(providerID: Self.id)
      return .disconnected(providerID: Self.id)
    }
    let pkce = try OAuthPKCE.make()
    let state = try OAuthPKCE.randomValue()
    let nonce = try OAuthPKCE.randomValue()
    let key = P256.Signing.PrivateKey()
    let redirect = client.redirectURL.absoluteString
    var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    url.queryItems = [
      .init(name: "client_id", value: client.clientID),
      .init(name: "redirect_uri", value: redirect),
      .init(name: "response_type", value: "code"),
      .init(name: "scope", value: "openid email profile " + quota),
      .init(name: "code_challenge", value: pkce.challenge),
      .init(name: "code_challenge_method", value: "S256"),
      .init(name: "state", value: state), .init(name: "nonce", value: nonce),
    ]
    let opened = try await interaction(
      .openURL(providerID: Self.id, url: url.url!, callbackScheme: client.redirectURL.scheme))
    _ = try await interaction(
      .information(
        providerID: Self.id,
        message:
          "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.",
        links: [
          .init(
            label: "Unpaid Services terms",
            url: URL(string: "https://ai.google.dev/gemini-api/terms#unpaid-services")!)
        ]))
    let answer: AuthorizationResponse
    if case .acknowledged = opened {
      answer = try await interaction(
        .prompt(
          providerID: Self.id, id: "ultra-redirect",
          message: "Paste the final URL from your browser.", kind: .authorizationCode))
    } else {
      answer = opened
    }
    let raw: String
    switch answer {
    case .value(let value): raw = value
    case .callbackURL(let value): raw = value.absoluteString
    default: throw failure("Expected the full address")
    }
    guard let parsed = URLComponents(string: raw), parsed.scheme != nil else {
      throw failure("Expected the full address")
    }
    guard parsed.queryItems?.first(where: { $0.name == "state" })?.value == state else {
      throw failure("State mismatch")
    }
    let code = try oauthAuthorizationCode(answer, expectedState: state, providerID: Self.id)
    _ = try await interaction(.progress(providerID: Self.id, message: "Finishing sign-in..."))
    let res = try await post(
      [
        "grant_type": "authorization_code", "code": code, "code_verifier": pkce.verifier,
        "redirect_uri": redirect,
      ], key: key, jti: encode(Data(SHA256.hash(data: Data(code.utf8)))))
    guard res.status == 200, let token = res.body.string("access_token"), !token.isEmpty,
      let refresh = res.body.string("refresh_token"), !refresh.isEmpty
    else { throw failure(res.error("Google sign-in failed")) }
    guard res.body.string("scope")?.split(separator: " ").contains(Substring(quota)) == true else {
      throw failure(
        "Google did not grant access to the Google AI Ultra plan. Try signing in again.")
    }
    guard let idToken = res.body.string("id_token") else {
      throw failure("Google sign-in returned no ID token")
    }
    let pieces = idToken.components(separatedBy: ".")
    guard pieces.count > 1, let bytes = decode(pieces[1]),
      let claims = try? JSONValue(jsonData: bytes).objectValue,
      ["https://accounts.google.com", "accounts.google.com"].contains(claims.string("iss") ?? ""),
      claims.string("aud") == client.clientID, claims.string("nonce") == nonce,
      (claims.number("exp") ?? 0) > clock.now().timeIntervalSince1970 - 60
    else { throw failure("Google sign-in returned an ID token that failed validation") }
    var jwk = publicJWK(key)
    jwk["d"] = encode(key.rawRepresentation)
    let value = OAuthCredential(
      accessToken: token, refreshToken: refresh, expiresAt: expiry(res),
      metadata: ["dpopKey": String(decoding: try JSONEncoder().encode(jwk), as: UTF8.self)])
    try Task.checkCancellation()
    _ = try await credentialStore.modify(providerID: Self.id) { _ in .oauth(value) }
    return .connected(
      .init(
        providerID: Self.id, accountID: nil, authorizationKind: .oauth, expiresAt: value.expiresAt))
  }

  func resolveCredential(
    providerID: String, credentialStore: any ProviderCredentialStore,
    refreshCoordinator: CredentialRefreshCoordinator
  ) async throws -> ProviderCredential? {
    guard case .oauth(let value) = try await credentialStore.read(providerID: providerID) else {
      return nil
    }
    return try await refreshCoordinator.credential(
      providerID: providerID, optimisticCredential: value, now: oauthNow, refresh: oauthRefresh!
    ).map(ProviderCredential.oauth)
  }

  var oauthRefresh: CredentialRefreshCoordinator.RefreshOperation? {
    { value in
      guard let json = value.metadata["dpopKey"],
        let jwk = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
        let d = jwk["d"].flatMap(decode),
        let key = try? P256.Signing.PrivateKey(rawRepresentation: d),
        publicJWK(key).allSatisfy({ jwk[$0.key] == $0.value })
      else { throw failure(signIn) }
      var nonce = value.metadata["dpopNonce"]
      var time: Int?
      for attempt in 0...2 {
        try Task.checkCancellation()
        let jti = String(try OAuthPKCE.randomValue().prefix(32))
        let res = try await post(
          ["grant_type": "refresh_token", "refresh_token": value.refreshToken], key: key, jti: jti,
          nonce: nonce, time: time)
        let reason = res.body.string("error")
        if attempt < 2, reason == "use_dpop_nonce", let new = res.nonce, !new.isEmpty, new != nonce
        {
          nonce = new
          continue
        }
        if attempt < 2, reason == "invalid_dpop_proof", time == nil, let server = res.time,
          server != 0
        {
          time = server
          continue
        }
        guard res.status == 200, let token = res.body.string("access_token"), !token.isEmpty else {
          if reason == "invalid_grant" || reason == "unauthorized_client" { throw failure(signIn) }
          throw failure(res.error("Google token refresh failed"))
        }
        var metadata = value.metadata
        metadata["dpopNonce"] = res.nonce ?? nonce
        return OAuthCredential(
          accessToken: token, refreshToken: value.refreshToken, expiresAt: expiry(res),
          metadata: metadata)
      }
      throw failure(signIn)
    }
  }

  private struct Result: Sendable {
    let status: Int
    let body: [String: JSONValue]
    let nonce: String?
    let time: Int?
    func error(_ prefix: String) -> String {
      [prefix + ":", String(status), body.string("error"), body.string("error_description")]
        .compactMap { $0 }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  private func expiry(_ result: Result) -> Date {
    clock.now().addingTimeInterval(result.body.number("expires_in") ?? 3599)
  }
  private func encode(_ bytes: Data) -> String {
    bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
      of: "/", with: "_"
    ).replacingOccurrences(of: "=", with: "")
  }
  private func decode(_ value: String) -> Data? {
    Data(
      base64Encoded: value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(
        of: "_", with: "/") + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4))
  }
  private func publicJWK(_ key: P256.Signing.PrivateKey) -> [String: String] {
    let raw = key.publicKey.x963Representation
    return [
      "kty": "EC", "crv": "P-256", "x": encode(raw.subdata(in: 1..<33)),
      "y": encode(raw.suffix(32)),
    ]
  }

  private func post(
    _ fields: [String: String], key: P256.Signing.PrivateKey, jti: String, nonce: String? = nil,
    time: Int? = nil
  ) async throws -> Result {
    let header: JSONValue = .object([
      "typ": .string("dpop+jwt"), "alg": .string("ES256"),
      "jwk": .object(publicJWK(key).mapValues(JSONValue.string)),
    ])
    var claims: [String: JSONValue] = [
      "htm": .string("POST"), "htu": .string(endpoint),
      "iat": .integer(Int64(time ?? Int(clock.now().timeIntervalSince1970))), "jti": .string(jti),
    ]
    if let nonce { claims["nonce"] = .string(nonce) }
    let input =
      try encode(JSONEncoder().encode(header)) + "." + encode(JSONEncoder().encode(claims))
    let signature = try key.signature(for: Data(input.utf8))
    var form = fields
    form["client_id"] = client.clientID
    form["client_secret"] = client.clientSecret
    var req = try oauthFormRequest(url: URL(string: endpoint)!, fields: form)
    req.timeoutInterval = 30
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue(input + "." + encode(signature.rawRepresentation), forHTTPHeaderField: "DPoP")
    let response = try await transport.send(req)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    let headers = response.headers
    let server = headers.first { $0.key.lowercased() == "date" }.flatMap {
      formatter.date(from: $0.value)
    }
    let body =
      (try? JSONValue(jsonData: response.body).objectValue) ?? [
        "error": .string("HTTP \(response.statusCode)"),
        "error_description": .string(String(decoding: response.body, as: UTF8.self)),
      ]
    return Result(
      status: response.statusCode, body: body,
      nonce: headers.first { $0.key.lowercased() == "dpop-nonce" }?.value,
      time: server.map { Int($0.timeIntervalSince1970) })
  }
}
