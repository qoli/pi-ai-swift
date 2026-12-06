import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

enum ProviderJSONRequest {
  static func post(
    _ endpoint: URL, body: JSONValue, request: ProviderRequest, context: WireProtocolContext,
    transport: any ProviderHTTPStreamingTransport, observe: Bool,
    defaultHeaders: [String: String] = [:],
    noRetryStatuses: [Int] = [], label: String, defaultMaximumRetries: Int = 2,
    requiresCredential: Bool = true
  ) async throws -> JSONValue {
    let key: String?
    switch context.credential {
    case .apiKey(let value): key = value.key
    case .oauth(let value): key = value.accessToken
    case nil: key = nil
    }
    if requiresCredential, key?.isEmpty != false {
      throw ProviderRuntimeFailure(
        code: .missingCredential, message: "No API key for provider: " + request.providerID,
        providerID: request.providerID, operation: "provider.json.request", causeDescription: nil)
    }
    var urlRequest = URLRequest(url: endpoint)
    urlRequest.httpMethod = "POST"
    var headers = ["content-type": "application/json"]
    if let key, !key.isEmpty { headers["authorization"] = "Bearer " + key }
    for source in [context.headers, defaultHeaders] {
      for (name, value) in source {
        headers = headers.filter { $0.key.lowercased() != name.lowercased() }
        headers[name] = value
      }
    }
    for (name, value) in request.connectionOptions.headers ?? [:] {
      headers = headers.filter { $0.key.lowercased() != name.lowercased() }
      if let value { headers[name] = value }
    }
    urlRequest.allHTTPHeaderFields = headers
    urlRequest.httpBody = Data(try ProviderOrderedJSON(body).encodedString().utf8)
    let observation = ProviderWireObservation(request: request, wire: context)
    if observe { urlRequest = try await observation.payload(urlRequest) }
    let captured = urlRequest
    let response: (ProviderHTTPStreamingResponse, JSONValue) = try await ProviderRequestRetry.run(
      maximumRetries: request.connectionOptions.maximumRetries ?? defaultMaximumRetries,
      maximumDelayMilliseconds: request.connectionOptions.maximumRetryDelayMilliseconds,
      noRetryStatuses: noRetryStatuses, clock: context.clock
    ) {
      do {
        return try await withThrowingTaskGroup(of: ProviderJSONHTTPResult.self) { group in
          group.addTask {
            let response = try await transport.stream(captured)
            if observe { try await observation.response(response) }
            var data = Data()
            for try await chunk in response.body { data.append(chunk) }
            if !(200..<300).contains(response.statusCode) {
              throw ProviderJSONHTTPFailure(
                retryStatus: response.statusCode, retryHeaders: response.headers,
                retryMessage: "\(label) returned \(response.statusCode)",
                body: String(decoding: data, as: UTF8.self))
            }
            do {
              return .init(response: response, body: try JSONValue(jsonData: data))
            } catch {
              throw ProviderJSONHTTPFailure(
                retryStatus: nil, retryHeaders: nil, retryMessage: error.localizedDescription,
                body: "", decodingFailed: true)
            }
          }
          if let timeout = request.connectionOptions.timeoutMilliseconds {
            group.addTask {
              try await context.clock.sleep(for: .milliseconds(timeout), purpose: .timeout)
              throw ProviderJSONHTTPFailure(
                retryStatus: nil, retryHeaders: nil,
                retryMessage:
                  "Request timed out after \(ProviderClassifierAdapter.numberText(timeout))ms",
                body: "")
            }
          }
          defer { group.cancelAll() }
          let result = try await group.next()!
          return (result.response, result.body)
        }
      } catch {
        try Task.checkCancellation()
        if error is CancellationError { throw error }
        if let error = error as? ProviderJSONHTTPFailure { throw error }
        throw ProviderJSONHTTPFailure(
          retryStatus: nil, retryHeaders: nil,
          retryMessage: (error as? ProviderRuntimeFailure)?.message ?? error.localizedDescription,
          body: "")
      }
    }
    return response.1
  }

}

private struct ProviderJSONHTTPResult: Sendable {
  let response: ProviderHTTPStreamingResponse
  let body: JSONValue
}
struct ProviderJSONHTTPFailure: ProviderRetryableError {
  let retryStatus: Int?
  let retryHeaders: [String: String]?
  let retryMessage: String
  let body: String
  var decodingFailed = false
}
