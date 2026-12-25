import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct GoogleInteractionsAdapter: WireProtocolAdapter {
  let protocolID = "google-interactions"
  private struct ResponseError: ProviderRetryableError {
    let retryStatus: Int?
    let retryHeaders: [String: String]?
    let retryMessage: String
  }
  func stream(
    _ request: ProviderRequest, context: WireProtocolContext,
    transport: any ProviderHTTPStreamingTransport
  ) -> AsyncThrowingStream<ProviderEvent, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let observation = ProviderWireObservation(request: request, wire: context)
          let urlRequest = try await observation.payload(makeRequest(request, context))
          let options = request.connectionOptions
          let response = try await ProviderRequestRetry.run(
            maximumRetries: options.maximumRetries,
            maximumDelayMilliseconds: options.maximumRetryDelayMilliseconds, clock: context.clock
          ) {
            let response = try await headers(
              urlRequest, transport, options.timeoutMilliseconds, request.providerID)
            try await observation.response(response)
            guard (200..<300).contains(response.statusCode) else {
              var body = Data()
              for try await chunk in response.body { body.append(chunk) }
              let error = GoogleInteractionsError.classify(
                status: response.statusCode, headers: response.headers,
                body: String(decoding: body, as: UTF8.self), modelID: request.modelID)
              if error.final {
                throw failure(
                  .transportFailed, providerID: request.providerID, operation: protocolID,
                  message: error.message)
              }
              throw ResponseError(
                retryStatus: response.statusCode, retryHeaders: response.headers,
                retryMessage: error.message)
            }
            return response
          }
          continuation.yield(
            .responseStarted(
              .init(
                responseID: nil, providerID: request.providerID, modelID: request.modelID,
                providerMetadata: [:])))
          var decoder = ServerSentEventDecoder()
          var state = InteractionState(request: request)
          var iterator = response.body.makeAsyncIterator()
          while state.status == nil {
            let chunk = try await iterator.next()
            let frames = try chunk.map { try decoder.append($0) } ?? decoder.finish()
            for frame in frames where !frame.data.isEmpty && frame.data != "[DONE]" {
              let json = try JSONValue(jsonData: Data(frame.data.utf8))
              try await observation.streamEvent(json)
              for event in try state.reduce(json.objectValue ?? [:]) {
                try await observation.toolEvent(event)
                continuation.yield(event)
              }
              if state.status != nil { break }
            }
            if chunk == nil { break }
          }
          try Task.checkCancellation()
          for event in try state.finish() { continuation.yield(event) }
          continuation.finish()
        } catch let error as ResponseError {
          continuation.finish(
            throwing: failure(
              .transportFailed, providerID: request.providerID, operation: protocolID,
              message: error.retryMessage))
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
  private func headers(
    _ urlRequest: URLRequest, _ transport: any ProviderHTTPStreamingTransport, _ timeout: Double?,
    _ provider: String
  ) async throws -> ProviderHTTPStreamingResponse {
    guard let timeout, timeout > 0, timeout.isFinite else {
      return try await transport.stream(urlRequest)
    }
    return try await withThrowingTaskGroup(of: ProviderHTTPStreamingResponse.self) { group in
      group.addTask { try await transport.stream(urlRequest) }
      group.addTask {
        try await Task.sleep(for: .milliseconds(timeout))
        throw failure(
          .transportFailed, providerID: provider, operation: "google.interactions.headers",
          message:
            "Google response headers timed out after \(timeout.formatted(.number.locale(Locale(identifier:"en_US_POSIX")).grouping(.never)))ms"
        )
      }
      defer { group.cancelAll() }
      return try await group.next()!
    }
  }
  private func makeRequest(_ request: ProviderRequest, _ context: WireProtocolContext) throws
    -> URLRequest
  {
    try request.validateSingleSystemMessage(operation: protocolID)
    var wire = URLRequest(
      url: context.baseURL.appendingPathComponent("interactions:createPerUserQuota"))
    wire.httpMethod = "POST"
    wire.setValue("application/json", forHTTPHeaderField: "Content-Type")
    wire.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    for (key, value) in context.headers { wire.setValue(value, forHTTPHeaderField: key) }
    guard wire.value(forHTTPHeaderField: "Authorization") != nil else {
      throw failure(
        .authorizationFailed, providerID: request.providerID, operation: protocolID,
        message: "No credentials for provider: \(request.providerID)")
    }
    var body: [String: JSONValue] = [
      "model": .string(request.modelID), "store": .bool(false), "stream": .bool(true),
      "input": .array(try steps(request, context)),
    ]
    if let system = request.messages.first?.systemPayload?.content, !system.isEmpty {
      body["system_instruction"] = .string(system)
    }
    var config = [String: JSONValue]()
    let options = request.options
    var level = options.providerOptions.string("thinkingLevel")
    if level == nil, let effort = options.reasoningEffort, effort != .off {
      level =
        context.modelConfiguration.metadata.object("thinkingLevelMap")?.string(effort.rawValue)
        ?? effort.rawValue
    }
    if let level, !level.isEmpty {
      config["thinking_level"] = .string(level)
      config["thinking_summaries"] = .string("auto")
    }
    if let maximum = options.maximumOutputTokens {
      config["max_output_tokens"] = .number(Double(maximum))
    }
    if !request.tools.isEmpty {
      body["tools"] = .array(
        try request.tools.map { tool in
          let resolved = try ProviderConstrainedSamplingResolver.jsonSchema(
            for: tool, supportsStrictMode: false, providerID: request.providerID,
            operation: protocolID)
          return .object([
            "type": .string("function"), "name": .string(tool.name),
            "description": .string(tool.description), "parameters": resolved.schema,
          ])
        })
      config["tool_choice"] = options.toolChoice
    }
    if !config.isEmpty { body["generation_config"] = .object(config) }
    wire.httpBody = try JSONEncoder().encode(JSONValue.object(body))
    return wire
  }
  private func text(_ value: String) -> JSONValue {
    .object(["type": .string("text"), "text": .string(value)])
  }
  private func part(_ value: ProviderUserContent) throws -> JSONValue {
    switch value {
    case .text(let s): return text(s)
    case .textUTF16(let units): return text(ProviderInputText.sanitizeUTF16(units))
    case .image(.data(let bytes, let mime)):
      return .object([
        "type": .string("image"), "data": .string(bytes.base64EncodedString()),
        "mime_type": .string(mime),
      ])
    default: throw ProviderInputText.unsupportedContent(protocolID)
    }
  }
  private func steps(_ request: ProviderRequest, _ context: WireProtocolContext) throws
    -> [JSONValue]
  {
    let target = ProviderMessageSource(
      api: protocolID, providerID: request.providerID, modelID: request.modelID)
    var result = [JSONValue]()
    func user(_ content: [ProviderUserContent]) throws {
      if !content.isEmpty {
        result.append(
          .object(["type": .string("user_input"), "content": .array(try content.map(part))]))
      }
    }
    func output(_ s: String) {
      guard !s.isEmpty else { return }
      var parts = [JSONValue]()
      if let last = result.last?.objectValue, last.string("type") == "model_output" {
        parts = last.array("content") ?? []
        result.removeLast()
      }
      result.append(
        .object(["type": .string("model_output"), "content": .array(parts + [text(s)])]))
    }
    func assistant(_ blocks: [ProviderAssistantContent]) throws {
      var signed = false
      for block in blocks {
        switch block {
        case .text(let s): output(s)
        case .signedText(let s): output(s.text)
        case .textUTF16(let units): output(ProviderInputText.sanitizeUTF16(units))
        case .unrecognized: throw ProviderInputText.unsupportedContent(protocolID)
        case .reasoning(let thought):
          var item: [String: JSONValue] = ["type": .string("thought")]
          if let signature = thought.signature, !signature.isEmpty {
            signed = true
            item["signature"] = .string(signature)
          }
          if !thought.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            item["summary"] = .array([text(thought.text)])
          }
          result.append(.object(item))
        case .toolCall(let call):
          if !signed {
            result.append(
              .object([
                "type": .string("thought"),
                "signature": .string("skip_thought_signature_validator"),
              ]))
            signed = true
          }
          result.append(
            .object([
              "type": .string("function_call"), "id": .string(call.id), "name": .string(call.name),
              "arguments": call.arguments,
            ]))
        }
      }
    }
    for message in request.messages.insertingMissingToolResults() {
      switch message {
      case .system, .systemMessage: continue
      case .user(let blocks): try user(blocks)
      case .userMessage(let m): try user(m.content)
      case .assistant(let blocks): try assistant(blocks)
      case .assistantMessage(let m): try assistant(m.replayContent(for: target) ?? [])
      case .toolResult(let tool):
        var images = [JSONValue]()
        var strings = [String]()
        for block in tool.content {
          switch block {
          case .text(let s): strings.append(s)
          case .image(let image):
            if context.model.capabilities.imageInput {
              images.append(try part(.image(image)))
            } else {
              strings.append("(image omitted)")
            }
          }
        }
        let s = strings.joined(separator: "\n")
        var item: [String: JSONValue] = [
          "type": .string("function_result"), "call_id": .string(tool.toolCallID),
          "name": .string(tool.toolName),
          "result": images.isEmpty ? .string(s) : .array((s.isEmpty ? [] : [text(s)]) + images),
        ]
        if tool.isError { item["is_error"] = .bool(true) }
        result.append(.object(item))
      }
    }
    return result
  }
}
private struct InteractionState {
  let request: ProviderRequest
  var status: String?
  var id: String?
  var usage: ProviderUsage?
  var indices = [Int: Int]()
  var arguments = [Int: String]()
  var content = [ProviderResponseContent]()
  func error(_ message: String) -> ProviderRuntimeFailure {
    failure(
      .transportFailed, providerID: request.providerID, operation: "google.interactions.stream",
      message: message)
  }
  mutating func reduce(_ object: [String: JSONValue]) throws -> [ProviderEvent] {
    let index = object["index"]?.integerValue ?? -1
    var events = [ProviderEvent]()
    switch object.string("event_type") {
    case "error": throw error(object.object("error")?.string("message") ?? "Google stream error")
    case "interaction.completed":
      let value = object.object("interaction") ?? [:]
      id = value.string("id")
      status = value.string("status")
      if let tokens = value.object("usage") {
        func count(_ key: String) -> Int { tokens["total_" + key + "_tokens"]?.integerValue ?? 0 }
        let cached = count("cached")
        let thought = count("thought")
        usage = .init(
          inputTokens: count("input") - cached, outputTokens: count("output") + thought,
          reasoningTokens: thought, cachedInputTokens: cached, cacheWriteTokens: 0,
          totalTokens: tokens["total_tokens"]?.integerValue ?? 0, providerMetadata: [:])
      }
    case "step.start":
      let step = object.object("step") ?? [:]
      let block: ProviderResponseContent
      switch step.string("type") {
      case "thought":
        let signature = step.string("signature")
        block = .reasoning(.init(text: "", signature: signature, providerMetadata: [:]))
        if let signature { events.append(.reasoningSignatureDelta(signature)) }
      case "model_output": block = .text(.init(text: "", signature: nil))
      case "function_call":
        let id = step.string("id") ?? ""
        let name = step.string("name") ?? ""
        block = .toolCall(.init(id: id, name: name, arguments: .object([:])))
        events.append(.toolCallStarted(id: id, name: name))
      default: return []
      }
      indices[index] = content.count
      events.append(.contentBlock(.init(index: content.count, content: block, update: .started)))
      content.append(block)
    case "step.delta":
      guard let i = indices[index], let delta = object.object("delta") else { return [] }
      let fragment: String
      let piece: ProviderResponseContent
      switch (delta.string("type"), content[i]) {
      case ("text", .text(let previous)):
        fragment = delta.string("text") ?? ""
        content[i] = .text(.init(text: previous.text + fragment, signature: nil))
        piece = .text(.init(text: fragment, signature: nil))
        events.append(.textDelta(fragment))
      case ("thought_summary", .reasoning(let previous)):
        guard let summary = delta.object("content"), summary.string("type") == "text",
          let s = summary.string("text"), !s.isEmpty
        else { return [] }
        fragment = s
        content[i] = .reasoning(
          .init(text: previous.text + s, signature: previous.signature, providerMetadata: [:]))
        piece = .reasoning(.init(text: s, signature: nil, providerMetadata: [:]))
        events.append(.reasoningDelta(s))
      case ("thought_signature", .reasoning(let previous)):
        let s = delta.string("signature") ?? ""
        content[i] = .reasoning(
          .init(
            text: previous.text, signature: (previous.signature ?? "") + s, providerMetadata: [:]))
        return [.reasoningSignatureDelta(s)]
      case ("arguments_delta", .toolCall(let call)):
        guard let s = delta.string("arguments"), !s.isEmpty else { return [] }
        arguments[index, default: ""] += s
        fragment = s
        piece = .toolCall(call)
        events.append(.toolInputDelta(id: call.id, delta: s))
      default: return []
      }
      events.append(.contentBlock(.init(index: i, content: piece, update: .delta(fragment))))
    case "step.stop":
      guard let i = indices.removeValue(forKey: index) else { return [] }
      if case .toolCall(let call) = content[i] {
        let parsed = ProviderToolCall.parsing(
          id: call.id, name: call.name, input: arguments.removeValue(forKey: index) ?? "")
        content[i] = .toolCall(parsed)
        events.append(.toolCallCompleted(parsed))
      }
      events.append(.contentBlock(.init(index: i, content: content[i], update: .completed)))
    default: break
    }
    return events
  }
  func finish() throws -> [ProviderEvent] {
    guard let status else { throw error("Google stream ended before interaction.completed") }
    let reason: ProviderFinishReason
    switch status {
    case "completed": reason = .stop
    case "requires_action": reason = .toolCalls
    case "incomplete": reason = .length
    default: throw error("Interaction ended with status " + status)
    }
    var events = [ProviderEvent]()
    if let usage { events.append(.usage(usage)) }
    events.append(
      .responseSnapshot(
        .init(
          responseID: id, providerID: request.providerID, protocolID: "google-interactions",
          modelID: request.modelID, responseModelID: nil, content: content, usage: usage,
          finishReason: reason, rawFinishReason: status,
          timestampMilliseconds: Int64(Date().timeIntervalSince1970 * 1000))))
    events.append(.completed(reason))
    return events
  }
}

private func failure(
  _ code: ProviderRuntimeFailure.Code, providerID: String, operation: String, message: String
) -> ProviderRuntimeFailure {
  .init(
    code: code, message: message, providerID: providerID, operation: operation,
    causeDescription: nil)
}
