import Foundation

struct ProviderIdentityHost: Sendable, Equatable, Codable {
  var platform: String? = nil
  var arch: String? = nil
  var node: String? = nil
  var bun: String? = nil
  var version: String? = nil
}

enum ProviderClientIdentity {
  static let upstreamVersion = "1.12.0"

  static func merge(_ sources: [[String: JSONValue]?]) -> [String: JSONValue]? {
    var result: [String: JSONValue]?
    for source in sources {
      guard let source else { continue }
      if result == nil { result = [:] }
      for key in ["userAgent", "attribution", "version", "client"] {
        if let value = source[key] { result?[key] = value }
      }
    }
    return result
  }

  static func openCodeSessionHeaders(providerID: String, baseURL: String, sessionID: String?)
    -> [String: String]?
  {
    guard let sessionID, !sessionID.isEmpty,
      ["opencode", "opencode-go"].contains(providerID)
        || URL(string: baseURL)?.host?.lowercased() == "opencode.ai"
    else { return nil }
    return ["x-opencode-session": sessionID]
  }

  enum BedrockAgent {
    case custom(String)
    case pi(version: String?)

    var header: String {
      switch self {
      case .custom(let value): value
      case .pi(let version): version.map { "pi/\($0)" } ?? "pi"
      }
    }
  }

  static func bedrockAgent(_ identity: [String: JSONValue]?) -> BedrockAgent {
    if let custom = identity?.object("userAgent")?.string("custom") { return .custom(custom) }
    if identity?.string("userAgent") == "short" { return .pi(version: nil) }
    return .pi(version: identity?.string("version") ?? upstreamVersion)
  }

  static func userAgent(
    _ identity: [String: JSONValue]?, host: ProviderIdentityHost, firstParty: Bool = true
  ) -> String {
    if let custom = identity?.object("userAgent")?.string("custom") { return custom }
    let client = firstParty ? (identity?.string("client") ?? "pi-ai") : ""
    let suffix = client.isEmpty ? "" : " " + client
    if identity?.string("userAgent") == "short" { return "pi" + suffix }
    let product = "pi/\(identity?.string("version") ?? upstreamVersion)"
    let runtime: String?
    if let bun = host.bun, !bun.isEmpty {
      runtime = "bun/\(bun)"
    } else if let node = host.node, !node.isEmpty {
      runtime = "node/\(host.version ?? "undefined")"
    } else {
      runtime = nil
    }
    guard let runtime else { return "\(product) (browser)" + suffix }
    return "\(product) (\(host.platform ?? "undefined"); \(runtime); \(host.arch ?? "undefined"))"
      + suffix
  }

  static func attributionHeaders(
    providerID: String, baseURL: String, identity: [String: JSONValue]?
  ) -> [String: String] {
    guard let attribution = identity?.object("attribution"), let name = attribution.string("name"),
      let url = attribution.string("url")
    else { return [:] }
    if providerID == "openrouter" || baseURL.contains("openrouter.ai") {
      var headers = ["HTTP-Referer": url, "X-OpenRouter-Title": name]
      if let categories = attribution.array("categories"), !categories.isEmpty {
        headers["X-OpenRouter-Categories"] = categories.compactMap(\.stringValue).joined(
          separator: ",")
      }
      return headers
    }
    let host = URL(string: baseURL)?.host?.lowercased()
    if providerID == "nvidia" || host == "integrate.api.nvidia.com" {
      return ["X-BILLING-INVOKE-ORIGIN": String(name.prefix(1)).uppercased() + name.dropFirst()]
    }
    if ["opencode", "opencode-go"].contains(providerID) || host == "opencode.ai" {
      return ["x-opencode-client": name]
    }
    return [:]
  }

  static func headers(
    providerID: String, baseURL: String, identity: [String: JSONValue]?,
    host: ProviderIdentityHost = .init()
  ) -> [String: String] {
    var headers = attributionHeaders(providerID: providerID, baseURL: baseURL, identity: identity)
    let domain = URL(string: baseURL)?.host?.lowercased() ?? ""
    headers["User-Agent"] = userAgent(
      identity, host: host, firstParty: domain == "pi.dev" || domain.hasSuffix(".pi.dev"))
    return headers
  }
}
