import Foundation

struct ProviderImagesAdapter: WireProtocolAdapter {
  static let protocolIDs: Set<String> = ["openrouter-chat-images", "openrouter-images", "pi-image"]
  let protocolID: String

  func stream(
    _ request: ProviderRequest, context: WireProtocolContext,
    transport: any ProviderHTTPStreamingTransport
  ) -> AsyncThrowingStream<ProviderEvent, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let body = try makeBody(request, context: context)
          let endpoint = context.baseURL.appending(
            path: protocolID == "pi-image"
              ? "image"
              : protocolID == "openrouter-images" ? "images" : "chat/completions")
          let raw = try await ProviderJSONRequest.post(
            endpoint, body: .object(body), request: request, context: context,
            transport: transport, observe: true,
            label: protocolID == "pi-image" ? "Pi Image" : "OpenRouter Images",
            defaultMaximumRetries: protocolID == "pi-image" ? 2 : 0)
          guard let object = raw.objectValue else {
            throw failure(
              request,
              protocolID == "pi-image"
                ? "Pi Image returned an unexpected response"
                : "Provider returned an unexpected response")
          }
          let responseID = object.string(protocolID == "pi-image" ? "responseId" : "id")
            .flatMap { $0.isEmpty ? nil : $0 }
          continuation.yield(
            .responseStarted(
              .init(
                responseID: responseID, providerID: request.providerID, modelID: request.modelID,
                providerMetadata: [:])))
          let usage =
            try protocolID == "pi-image"
            ? ProviderPiUsage.parse(object["usage"], context: context)
            : openRouterUsage(object["usage"], context: context)
          let content: [ProviderResponseContent]
          do { content = try parseOutput(object, request: request, responseID: responseID) } catch {
            if let usage { continuation.yield(.usage(usage)) }
            throw error
          }
          for block in content {
            switch block {
            case .text(let text): continuation.yield(.textDelta(text.text))
            case .asset(let asset): continuation.yield(.asset(asset))
            default: break
            }
          }
          if let usage { continuation.yield(.usage(usage)) }
          continuation.yield(
            .responseSnapshot(
              .init(
                responseID: responseID, providerID: request.providerID, protocolID: protocolID,
                modelID: request.modelID, responseModelID: nil, content: content, usage: usage,
                finishReason: .stop, rawFinishReason: nil,
                timestampMilliseconds: Int64(context.clock.now().timeIntervalSince1970 * 1_000))))
          continuation.yield(.completed(.stop))
          continuation.finish()
        } catch let error as ProviderJSONHTTPFailure {
          let normalized = ProviderErrorText.normalize(
            isError: true, message: error.retryMessage,
            serializedValue: nil, stringValue: error.retryMessage,
            statusCandidates: error.retryStatus.map { [.integer(Int64($0))] } ?? [],
            body: .text(error.body), error: .other, responseBody: .other)
          continuation.finish(
            throwing: failure(
              request,
              ProviderErrorText.format(
                normalized, prefix: protocolID == "pi-image" ? "Pi Image error" : nil),
              code: error.retryStatus == nil ? .invalidResponse : .transportFailed,
              stage: error.decodingFailed ? "response.decode" : "response.error"))
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func input(_ request: ProviderRequest) throws -> [ProviderUserContent] {
    guard request.messages.count == 1 else {
      throw failure(
        request, "Image generation requires exactly one user input message", code: .invalidRequest)
    }
    switch request.messages[0] {
    case .user(let content): return content
    case .userMessage(let message): return message.content
    default:
      throw failure(
        request, "Image generation requires exactly one user input message", code: .invalidRequest)
    }
  }

  private func makeBody(
    _ request: ProviderRequest, context: WireProtocolContext
  ) throws -> [String: JSONValue] {
    let input = try input(request)
    let options = request.options.providerOptions
    let aspectRatio = options.string("aspectRatio")
    let size = options.string("size")
    if protocolID == "pi-image" {
      var content: [JSONValue] = []
      for item in input {
        switch item {
        case .text(let text):
          content.append(.object(["type": .string("text"), "text": .string(text)]))
        case .textUTF16(let text):
          content.append(
            .object([
              "type": .string("text"), "text": .string(ProviderInputText.sanitizeUTF16(text)),
            ]))
        case .image(.data(let data, let mimeType)):
          guard context.model.capabilities.imageInput else {
            throw failure(request, "Pi Image model \(request.modelID) does not support image input")
          }
          content.append(
            .object([
              "type": .string("image"), "data": .string(data.base64EncodedString()),
              "mimeType": .string(mimeType),
            ]))
        default: throw ProviderInputText.unsupportedContent(protocolID)
        }
      }
      var wireOptions: [String: JSONValue] = [:]
      if let aspectRatio { wireOptions["aspectRatio"] = .string(aspectRatio) }
      if let size { wireOptions["size"] = .string(size) }
      if let session = request.options.sessionID { wireOptions["sessionId"] = .string(session) }
      wireOptions["metadata"] = options["metadata"]
      var body: [String: JSONValue] = [
        "model": .string(request.modelID), "context": .object(["input": .array(content)]),
      ]
      if !wireOptions.isEmpty { body["options"] = .object(wireOptions) }
      return body
    }
    let content = try input.map { item -> JSONValue in
      switch item {
      case .text(let text): return .object(["type": .string("text"), "text": .string(text)])
      case .textUTF16(let text):
        return .object([
          "type": .string("text"), "text": .string(ProviderInputText.sanitizeUTF16(text)),
        ])
      case .image(.data(let data, let mimeType)):
        return .object([
          "type": .string("image_url"),
          "image_url": .object([
            "url": .string("data:\(mimeType);base64,\(data.base64EncodedString())")
          ]),
        ])
      default: throw ProviderInputText.unsupportedContent(protocolID)
      }
    }
    if protocolID == "openrouter-images" {
      let prompt = content.compactMap { $0.objectValue?.string("text") }.joined(separator: "\n\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !prompt.isEmpty else {
        throw failure(request, "Image generation request requires a text prompt")
      }
      var body: [String: JSONValue] = [
        "model": .string(request.modelID), "prompt": .string(prompt),
        "response_format": .string("b64_json"),
      ]
      let references = content.filter { $0.objectValue?.string("type") == "image_url" }
      if !references.isEmpty { body["input_references"] = .array(references) }
      if let aspectRatio, !aspectRatio.isEmpty { body["aspect_ratio"] = .string(aspectRatio) }
      if let size, !size.isEmpty { body["resolution"] = .string(size) }
      return body
    }
    var body: [String: JSONValue] = [
      "model": .string(request.modelID),
      "messages": .array([
        .object([
          "role": .string("user"), "content": .array(content),
        ])
      ]),
      "stream": .bool(false),
      "modalities": .array(
        (context.modelConfiguration.metadata.array("output")?.contains(.string("text")) == true
          ? ["image", "text"] : ["image"]).map(JSONValue.string)),
    ]
    var config: [String: JSONValue] = [:]
    if let aspectRatio, !aspectRatio.isEmpty { config["aspect_ratio"] = .string(aspectRatio) }
    if let size, !size.isEmpty { config["image_size"] = .string(size) }
    if !config.isEmpty { body["image_config"] = .object(config) }
    return body
  }

  private func parseOutput(
    _ object: [String: JSONValue], request: ProviderRequest, responseID: String?
  ) throws -> [ProviderResponseContent] {
    if protocolID == "pi-image" {
      guard let output = object.array("output") else {
        throw failure(request, "Pi Image returned an unexpected response")
      }
      var imageIndex = 0
      return try output.enumerated().map { index, raw in
        guard let block = raw.objectValue else {
          throw failure(request, "Pi Image returned an invalid output block at index \(index)")
        }
        if block.string("type") == "text" {
          guard let text = block.string("text") else {
            throw failure(request, "Pi Image returned an invalid text block at index \(index)")
          }
          return .text(.init(text: text, signature: nil))
        }
        if block.string("type") == "image" {
          guard let data = block.string("data"), !data.isEmpty,
            let mimeType = block.string("mimeType"), !mimeType.isEmpty
          else {
            throw failure(request, "Pi Image returned an invalid image block at index \(index)")
          }
          defer { imageIndex += 1 }
          return try asset(
            data: data, mimeType: mimeType, index: imageIndex, request: request,
            responseID: responseID)
        }
        throw failure(request, "Pi Image returned an unknown output block type at index \(index)")
      }
    }
    if protocolID == "openrouter-images" {
      if let error = providerError(object["error"]) {
        throw failure(request, error, code: .transportFailed, stage: "response.error")
      }
      guard let data = object.array("data"), !data.isEmpty else {
        throw failure(request, "Provider returned no images")
      }
      let output = try data.enumerated().compactMap { index, raw -> ProviderResponseContent? in
        guard let image = raw.objectValue, let data = image.string("b64_json"), !data.isEmpty
        else { return nil }
        if let parsed = dataURL(data) {
          return try asset(
            data: parsed.1, mimeType: parsed.0, index: index, request: request,
            responseID: responseID)
        }
        let mimeType =
          image.string("media_type")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !mimeType.isEmpty else {
          throw failure(request, "Provider returned an image without a media type")
        }
        return try asset(
          data: data, mimeType: mimeType, index: index, request: request, responseID: responseID)
      }
      guard !output.isEmpty else {
        throw failure(request, "Provider returned no inline image data")
      }
      return output
    }
    guard let choice = object.array("choices")?.first?.objectValue else {
      if let error = providerError(object["error"]) {
        throw failure(request, error, code: .transportFailed, stage: "response.error")
      }
      throw failure(request, "Provider returned no choices")
    }
    if let error = providerError(choice["error"]) ?? providerError(object["error"]) {
      throw failure(request, error, code: .transportFailed, stage: "response.error")
    }
    if let reason = choice.string("finish_reason"), !reason.isEmpty,
      !["stop", "end"].contains(reason)
    {
      let native = choice.string("native_finish_reason")
      throw failure(
        request,
        "Provider finish_reason: \(reason)"
          + (native.flatMap { !$0.isEmpty && $0 != reason ? " (native_finish_reason: \($0))" : nil }
            ?? ""),
        stage: "response.finish")
    }
    var content: [ProviderResponseContent] = []
    let message = choice.object("message") ?? [:]
    if let text = message.string("content"), !text.isEmpty {
      content.append(.text(.init(text: text, signature: nil)))
    }
    for (index, image) in (message.array("images") ?? []).enumerated() {
      let raw =
        image.objectValue?.string("image_url")
        ?? image.objectValue?.object("image_url")?.string("url")
      if let raw, let parsed = dataURL(raw) {
        content.append(
          try asset(
            data: parsed.1, mimeType: parsed.0, index: index, request: request,
            responseID: responseID))
      }
    }
    return content
  }

  private func asset(
    data: String, mimeType: String, index: Int, request: ProviderRequest, responseID: String?
  ) throws -> ProviderResponseContent {
    guard let bytes = Data(base64Encoded: data) else {
      throw failure(request, "Provider returned malformed base64 image data")
    }
    return .asset(
      .init(
        id: "\(responseID ?? request.id)-image-\(index)", kind: .image, mimeType: mimeType,
        data: bytes, providerMetadata: [:]))
  }

  private func dataURL(_ value: String) -> (String, String)? {
    guard let match = value.range(of: #"^data:([^;]+);base64,(.+)$"#, options: .regularExpression)
    else { return nil }
    let parts = value[match].dropFirst(5).split(separator: ",", maxSplits: 1)
    return (String(parts[0].dropLast(7)), String(parts[1]))
  }

  private func providerError(_ raw: JSONValue?) -> String? {
    guard let value = raw?.objectValue else { return nil }
    if let message = value.string("message")?.trimmingCharacters(in: .whitespacesAndNewlines),
      !message.isEmpty
    {
      return message
    }
    let code =
      value.string("code") ?? value.number("code").map(ProviderClassifierAdapter.numberText)
    if let code = code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
      return "Provider error (\(code))"
    }
    return nil
  }

  private func openRouterUsage(_ raw: JSONValue?, context: WireProtocolContext) throws
    -> ProviderUsage?
  {
    guard let value = raw?.objectValue else { return nil }
    func count(_ value: JSONValue?) -> Int {
      guard let number = ProviderClassifierAdapter.number(value), number.isFinite, number >= 0
      else { return 0 }
      return Int(number)
    }
    let cached = value.object("prompt_tokens_details")
    let write = count(cached?["cache_write_tokens"])
    let read = max(0, count(cached?["cached_tokens"]) - write)
    let input = max(0, count(value["prompt_tokens"]) - read - write)
    let output = count(value["completion_tokens"])
    let details = value.object("completion_tokens_details")
    var metadata = value
    let imageTokens = details?.number("image_tokens").flatMap {
      $0.isFinite && $0 >= 0 ? Int($0) : nil
    }
    metadata["imageOutput"] = imageTokens.map { .integer(Int64($0)) }
    let pricing = try ProviderUsagePricing.parse(
      metadata: context.modelConfiguration.metadata, providerID: context.model.providerID,
      operation: protocolID + ".usage")
    var usage = ProviderUsage(
      inputTokens: input, outputTokens: output,
      reasoningTokens: count(details?["reasoning_tokens"]),
      cachedInputTokens: read, cacheWriteTokens: write,
      totalTokens: max(input + output + read + write, count(value["total_tokens"])),
      providerMetadata: metadata,
      cost: pricing?.cost(
        input: input, output: output, cacheRead: read, cacheWrite: write, imageOutput: imageTokens)
    )
    .applyingOpenRouterCost(value, enabled: true)
    if protocolID == "openrouter-images", value.bool("is_byok") == nil,
      let total = value.number("cost"), total.isFinite, total >= 0, let cost = usage.cost
    {
      usage = .init(
        inputTokens: input, outputTokens: output, reasoningTokens: usage.reasoningTokens,
        cachedInputTokens: read, cacheWriteTokens: write, totalTokens: usage.totalTokens,
        providerMetadata: metadata,
        cost: .init(
          input: cost.input, output: cost.output, cacheRead: cost.cacheRead,
          cacheWrite: cost.cacheWrite,
          total: total, totalFromProvider: true))
    }
    return usage
  }

  private func failure(
    _ request: ProviderRequest, _ message: String,
    code: ProviderRuntimeFailure.Code = .invalidResponse, stage: String = "response"
  ) -> ProviderRuntimeFailure {
    .init(
      code: code, message: message, providerID: request.providerID,
      operation: protocolID + "." + stage, causeDescription: nil)
  }
}
