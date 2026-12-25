import Foundation

public struct ProviderAuthorizationConfiguration: Sendable {
  public let callbackURLs: [String: URL]
  public let agentName: String
  public let authenticationContext: ProviderAuthenticationContext?
  public let googleAIUltra: GoogleAIUltraClient?
  public let radiusGateway: String?
  public typealias RadiusRedirect = @Sendable (_ state: String) async throws -> URL?
  public typealias DeviceLink = @Sendable (_ providerID: String, _ url: URL) async throws -> Void
  public let radiusRedirect: RadiusRedirect?
  public let radiusProduct: String?
  public let deviceLink: DeviceLink?
  let chatGPTAgentName: String

  public init(
    callbackURLs: [String: URL] = [:], agentName: String? = nil,
    authenticationContext: ProviderAuthenticationContext? = nil,
    googleAIUltra: GoogleAIUltraClient? = nil, radiusGateway: String? = nil,
    radiusProduct: String? = nil, radiusRedirect: RadiusRedirect? = nil,
    deviceLink: DeviceLink? = nil
  ) {
    self.callbackURLs = callbackURLs
    self.agentName = agentName ?? "pi"
    self.chatGPTAgentName = agentName ?? "Pi"
    self.authenticationContext = authenticationContext
    self.googleAIUltra = googleAIUltra
    self.radiusGateway = radiusGateway
    self.radiusProduct = radiusProduct
    self.radiusRedirect = radiusRedirect
    self.deviceLink = deviceLink
  }
}
