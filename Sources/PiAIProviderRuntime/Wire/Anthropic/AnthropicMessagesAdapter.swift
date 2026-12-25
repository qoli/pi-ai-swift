import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct AnthropicMessagesAdapter: WireProtocolAdapter {
  let protocolID = "anthropic-messages"

  func stream(
    _ request: ProviderRequest,
    context: WireProtocolContext,
    transport: any ProviderHTTPStreamingTransport
  ) -> AsyncThrowingStream<ProviderEvent, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        var hasPreferred = false
        var preparedThinkingLevel: String?
        var diagnostics: [JSONValue] = []
        do {
          let observation = ProviderWireObservation(request: request, wire: context)
          let sending = RetryingProviderHTTPTransport(
            request: request, context: context, transport: transport)
          var completedThread: AnthropicMessageThread?
          let response = try await PreferredStrictToolFallback.response(
            request: request, api: .anthropic,
            transport: sending,
            onDowngrade: { diagnostics.append($0) },
            send: { wire in
              guard let session = threadSession(request, context),
                request.options.disableContinuation != true,
                let data = wire.httpBody, let body = try JSONValue(jsonData: data).objectValue
              else { return try await sending.stream(wire) }
              let thread = AnthropicMessageThread(
                session: session, full: wire, body: body, provider: request.providerID)
              let (response, threaded) = try await thread.send(using: sending) {
                diagnostics.append($0)
              }
              completedThread = threaded ? thread : nil
              return response
            },
            makeRequest: { current in
              let wire = try makeRequest(current, context: context)
              hasPreferred = PreferredStrictToolFallback.hasPreferredStrictTool(
                request: current, wire: wire, api: .anthropic)
              preparedThinkingLevel = managedThinkingLevel(request: current, context: context)
              let observed = try await observation.payload(wire, forceStreamingReplacement: true)
              var result = try httpRequest(observed, providerID: request.providerID)
              if context.isFederatedCloudAuthorization {
                var features =
                  result.value(forHTTPHeaderField: "anthropic-beta")?.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                  } ?? []
                if !features.contains("oauth-2025-04-20") { features.append("oauth-2025-04-20") }
                result.setValue(
                  features.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
              }
              return result
            })
          if (200..<300).contains(response.statusCode) { try await observation.response(response) }
          var reducer = AnthropicEventReducer(
            providerID: request.providerID,
            requestedModelID: request.modelID,
            providerThinkingLevel: managedThinkingLevel(request: request, context: context),
            pricing: try ProviderUsagePricing.parse(
              metadata: context.modelConfiguration.metadata,
              providerID: request.providerID,
              operation: "anthropic.usage.pricing"),
            oauthTools: renameTools(request, context)
              ? request.tools.map(\.name) : [],
            isOpenRouter: request.providerID == "openrouter"
              || context.baseURL.absoluteString.contains("openrouter.ai"),
            fallbackModels: context.modelConfiguration.metadata.object("compat")?.array(
              "allowedFallbackModels") ?? [], diagnostics: diagnostics
          )
          var decoder = ServerSentEventDecoder()
          for try await chunk in response.body {
            try Task.checkCancellation()
            for event in try decoder.append(chunk) {
              for normalized in try await reducer.reduce(event, observation: observation) {
                try await observation.toolEvent(normalized)
                continuation.yield(normalized)
              }
            }
          }
          for event in try decoder.finish() {
            for normalized in try await reducer.reduce(event, observation: observation) {
              try await observation.toolEvent(normalized)
              continuation.yield(normalized)
            }
          }
          try Task.checkCancellation()
          for event in try reducer.finish() {
            if case .responseSnapshot(let snapshot) = event, let completedThread,
              let id = snapshot.responseID,
              snapshot.responseModelID == nil,
              [.stop, .toolCalls, .length].contains(snapshot.finishReason)
            {
              let replay = try snapshot.replayAssistantMessage()
              try completedThread.record(
                id: id,
                reply: makeConversationMessage(
                  .assistantMessage(replay), context: context,
                  isOAuth: renameTools(request, context)))
            }
            try await observation.toolEvent(event)
            continuation.yield(event)
          }
          continuation.finish()
        } catch let error as ProviderRuntimeFailure {
          if error.providerMetadata?.string("rawStopReason") == "schema_enforcement_failed"
            && hasPreferred
          {
            ProviderSessionResources.markStrictToolLimitsExceeded(request.options.sessionID)
            diagnostics.append(
              .object([
                "type": .string("anthropic_strict_tools_fallback"),
                "timestamp": .integer(Int64(Date().timeIntervalSince1970 * 1_000)),
                "details": .object(["reason": .string("schema_enforcement_failed")]),
              ]))
          }
          if preparedThinkingLevel != nil || !diagnostics.isEmpty {
            var metadata = error.providerMetadata ?? [:]
            if let preparedThinkingLevel {
              metadata["providerThinkingLevel"] = .string(preparedThinkingLevel)
            }
            if !diagnostics.isEmpty { metadata["diagnostics"] = .array(diagnostics) }
            continuation.finish(
              throwing: ProviderRuntimeFailure(
                code: error.code, message: error.message, providerID: error.providerID,
                operation: error.operation, causeDescription: error.causeDescription,
                providerMetadata: metadata,
                underlyingURLErrorCode: error.underlyingURLErrorCode))
          } else {
            continuation.finish(throwing: error)
          }
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func makeRequest(
    _ request: ProviderRequest,
    context: WireProtocolContext
  ) throws -> URLRequest {
    let compat = context.modelConfiguration.metadata.object("compat") ?? [:]
    if compat.bool("supportsMidConvoSystemMessages") != true {
      try request.validateSingleSystemMessage(operation: "anthropic.request.system")
    }
    let endpoint = context.baseURL.appending(path: "v1/messages")
      .appending(queryItems: [.init(name: "beta", value: "true")])
    var urlRequest = URLRequest(url: endpoint)
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    urlRequest.setValue("true", forHTTPHeaderField: "anthropic-dangerous-direct-browser-access")
    let isOAuth = Self.isOAuthCredential(context.credential, providerID: request.providerID)
    let suppressBeta =
      request.connectionOptions.headers?.contains {
        $0.key.caseInsensitiveCompare("anthropic-beta") == .orderedSame && $0.value == nil
      } == true
    let betaFeatures =
      suppressBeta
      ? []
      : betaFeatures(
        request: request, compat: compat, isOAuth: isOAuth, headers: context.headers,
        reasoning: context.model.capabilities.reasoning,
        messageThreads: threadSession(request, context) != nil)
    if isOAuth {
      urlRequest.setValue("claude-cli/2.1.322", forHTTPHeaderField: "User-Agent")
      urlRequest.setValue("cli", forHTTPHeaderField: "x-app")
    }
    for (name, value) in context.headers {
      urlRequest.setValue(value, forHTTPHeaderField: name)
    }
    ProviderSessionHeaders.applyAnthropicAffinity(
      request: request, context: context, compat: compat, to: &urlRequest)
    ProviderSessionHeaders.applyOpenCode(request: request, to: &urlRequest)
    applyGitHubCopilotHeaders(
      providerID: request.providerID,
      messages: request.messages,
      to: &urlRequest
    )
    try applyCredential(
      context.credential, to: &urlRequest, providerID: request.providerID,
      headerOwned: hasCredentialHeader(context.headers))
    var body = try makeBody(request, context: context, isOAuth: isOAuth)
    if !betaFeatures.isEmpty { body["betas"] = .array(betaFeatures.map(JSONValue.string)) }
    urlRequest.httpBody = try encodeJSONObject(
      body,
      providerID: request.providerID,
      operation: "anthropic.request.encode"
    )
    return urlRequest
  }

  private func httpRequest(_ prepared: URLRequest, providerID: String) throws -> URLRequest {
    var result = prepared
    guard let data = prepared.httpBody,
      var body = try JSONValue(jsonData: data).objectValue
    else {
      throw failure(
        .invalidRequest, providerID: providerID, operation: "anthropic.request.encode",
        message: "Anthropic prepared payload must be a JSON object")
    }
    for (field, header) in [
      ("betas", "anthropic-beta"), ("user_profile_id", "anthropic-user-profile-id"),
      ("workspace_id", "anthropic-workspace-id"),
    ] {
      if let value = body.removeValue(forKey: field), value != .null {
        result.setValue(try sdkHeaderString(value), forHTTPHeaderField: header)
      }
    }
    result.httpBody = try encodeJSONObject(
      body, providerID: providerID, operation: "anthropic.request.encode")
    return result
  }

  private func sdkHeaderString(_ value: JSONValue) throws -> String {
    switch value {
    case .string(let text): return text
    case .null: return ""
    case .array(let values): return try values.map(sdkHeaderString).joined(separator: ",")
    case .object, .orderedObject: return "[object Object]"
    default: return try ProviderOrderedJSON.scalar(value).encodedString()
    }
  }

  private func threadSession(_ request: ProviderRequest, _ context: WireProtocolContext) -> String?
  {
    let supported =
      context.modelConfiguration.metadata.object("compat")?.bool("supportsMessageThreads")
      ?? context.baseURL.absoluteString.contains("api.anthropic.com")
    return supported && request.options.cacheRetention != .none ? request.options.sessionID : nil
  }

  private func betaFeatures(
    request: ProviderRequest,
    compat: [String: JSONValue],
    isOAuth: Bool,
    headers: [String: String], reasoning: Bool, messageThreads: Bool
  ) -> [String] {
    if let configured = headers.first(where: { $0.key.lowercased() == "anthropic-beta" })?.value {
      return Array(
        Set(
          configured.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        )
      ).sorted()
    }
    var features: [String] = []
    if isOAuth { features.append(contentsOf: ["claude-code-20250219", "oauth-2025-04-20"]) }
    if !request.tools.isEmpty, compat.bool("supportsEagerToolInputStreaming") == false {
      features.append("fine-grained-tool-streaming-2025-05-14")
    }
    let thinkingEnabled =
      rawThinkingEnabled(request).map { $0.boolValue == true }
      ?? (request.options.reasoningEffort != nil && request.options.reasoningEffort != .off)
    if reasoning, thinkingEnabled,
      request.options.providerOptions["interleavedThinking"]?.boolValue != false,
      compat.bool("forceAdaptiveThinking") != true
    {
      features.append("interleaved-thinking-2025-05-14")
    }
    if compat.bool("supportsMidConvoEffort") == true {
      features.append("mid-conversation-output-config-2026-07-01")
      features.append("thinking-binding-controls-2026-08-01")
    }
    if let fallbacks = compat.array("allowedFallbackModels"), !fallbacks.isEmpty {
      features.append("server-side-fallback-2026-07-01")
    }
    if usesNativeToolChanges(request, compat: compat) { features.append("inline-tools-2026-09-15") }
    if messageThreads { features.append("message-threads-2026-08-12") }
    var seen = Set<String>()
    return features.filter { seen.insert($0).inserted }
  }

  private func usesNativeToolChanges(_ request: ProviderRequest, compat: [String: JSONValue])
    -> Bool
  {
    compat.bool("supportsMidConvoSystemMessages") == true
      && compat.bool("supportsMidConvoToolChanges") == true
      && request.messages.first?.systemPayload?.toolsAdded.isEmpty == false
  }

  private func applyCredential(
    _ credential: ProviderCredential?,
    to request: inout URLRequest,
    providerID: String,
    headerOwned: Bool
  ) throws {
    switch credential {
    case .apiKey(let credential):
      if providerID == "github-copilot" || credential.key.contains("sk-ant-oat") {
        request.setValue("Bearer \(credential.key)", forHTTPHeaderField: "Authorization")
      } else {
        request.setValue(credential.key, forHTTPHeaderField: "x-api-key")
      }
    case .oauth(let credential):
      if providerID == "github-copilot" || credential.accessToken.contains("sk-ant-oat") {
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
      } else {
        request.setValue(credential.accessToken, forHTTPHeaderField: "x-api-key")
      }
    case nil where headerOwned:
      break
    case nil:
      throw failure(
        .missingCredential,
        providerID: providerID,
        operation: "anthropic.request.auth",
        message: "Anthropic Messages credential is missing"
      )
    }
  }

  private func makeBody(
    _ request: ProviderRequest,
    context: WireProtocolContext,
    isOAuth: Bool
  ) throws -> [String: JSONValue] {
    guard
      let maximumOutputTokens = request.options.maximumOutputTokens
        ?? context.model.maximumOutputTokens
    else {
      throw failure(
        .invalidRequest,
        providerID: request.providerID,
        operation: "anthropic.request.options",
        message: "maximum output tokens are required"
      )
    }
    let compat = context.modelConfiguration.metadata.object("compat") ?? [:]
    let nativeToolChanges = usesNativeToolChanges(request, compat: compat)
    let cacheControl: JSONValue? = {
      guard request.options.cacheRetention != .none else { return nil }
      var value: [String: JSONValue] = ["type": .string("ephemeral")]
      if request.options.cacheRetention == .long,
        compat.bool("supportsLongCacheRetention") != false
      {
        value["ttl"] = .string("1h")
      }
      return .object(value)
    }()
    let cachedMessages = applyingCacheControlToLastUserMessage(
      try makeMessages(
        request.messages.insertingMissingToolResults(), context: context,
        isOAuth: renameTools(request, context), nativeToolChanges: nativeToolChanges),
      cacheControl: cacheControl
    )
    let rawThinking = rawThinkingEnabled(request)
    let thinkingDisabled =
      rawThinking == .bool(false) && context.model.capabilities.reasoning
      && context.modelConfiguration.metadata.object("thinkingLevelMap")?["off"] != .null
    let managedEffort = managedThinkingLevel(request: request, context: context)
    let wireMessages =
      managedEffort.map {
        insertingThinkingLevelMessages(
          cachedMessages, messages: request.messages.insertingMissingToolResults(),
          activeEffort: $0, providerID: request.providerID)
      } ?? cachedMessages
    var body: [String: JSONValue] = [
      "model": .string(request.modelID),
      "messages": .array(wireMessages),
      "max_tokens": .integer(Int64(maximumOutputTokens)),
      "stream": .bool(true),
    ]
    let systems =
      (compat.bool("supportsMidConvoSystemMessages") == true
      ? [request.messages.first?.systemPayload?.content].compactMap { $0 }
      : request.messages.compactMap { $0.systemPayload?.content }).filter { !$0.isEmpty }
    if isOAuth || !systems.isEmpty {
      var systemTexts = systems
      if isOAuth {
        systemTexts.insert("You are Claude Code, Anthropic's official CLI for Claude.", at: 0)
      }
      body["system"] = .array(
        systemTexts.map {
          var block: [String: JSONValue] = [
            "type": .string("text"), "text": .string($0),
          ]
          if let cacheControl { block["cache_control"] = cacheControl }
          return .object(block)
        }
      )
    }
    let allowsTemperature =
      rawThinking != nil
      ? rawThinking?.boolValue != true && compat.bool("supportsMidConvoEffort") != true
      : (request.options.reasoningEffort == nil || request.options.reasoningEffort == .off)
        && managedEffort == nil
    if let temperature = request.options.temperature, allowsTemperature,
      compat.bool("supportsTemperature") != false
    {
      body["temperature"] = .number(temperature)
    }
    if thinkingDisabled {
      body["thinking"] = .object(["type": .string("disabled")])
    } else if managedEffort != nil {
      let display = request.options.providerOptions["thinkingDisplay"]?.stringValue ?? "summarized"
      body["thinking"] = .object([
        "type": .string("adaptive"),
        "display": .string(display),
        "block_binding": .object(["prefix_mismatch_behavior": .string("drop_block")]),
      ])
      body["output_config"] = .object(["effort": .string("low")])
    } else if let rawThinking {
      if context.model.capabilities.reasoning, rawThinking == .bool(true) {
        let display = request.options.providerOptions.string("thinkingDisplay") ?? "summarized"
        if compat.bool("forceAdaptiveThinking") == true {
          body["thinking"] = .object(["type": .string("adaptive"), "display": .string(display)])
          if let effort = request.options.providerOptions.string("effort"), !effort.isEmpty {
            body["output_config"] = .object(["effort": .string(effort)])
          }
        } else {
          let budget: JSONValue
          switch request.options.providerOptions["thinkingBudgetTokens"] {
          case nil, .null, .integer(0), .number(0), .bool(false), .string(""):
            budget = .integer(1024)
          case .some(let value): budget = value
          }
          body["thinking"] = .object([
            "type": .string("enabled"), "budget_tokens": budget,
            "display": .string(display),
          ])
        }
      }
    } else if let effort = request.options.reasoningEffort, context.model.capabilities.reasoning {
      let metadata = context.modelConfiguration.metadata
      if effort == .off {
        body["thinking"] = .object(["type": .string("disabled")])
      } else if metadata.object("compat")?.bool("forceAdaptiveThinking") == true {
        let mapped = metadata.object("thinkingLevelMap")?.string(effort.rawValue)
        let wireEffort = mapped ?? (effort == .minimal ? "low" : effort.rawValue)
        let display =
          request.options.providerOptions["thinkingDisplay"]?.stringValue ?? "summarized"
        body["thinking"] = .object(["type": .string("adaptive"), "display": .string(display)])
        body["output_config"] = .object(["effort": .string(wireEffort)])
      } else {
        let defaultBudgets: [ProviderReasoningEffort: Int] = [
          .minimal: 1_024, .low: 2_048, .medium: 8_192, .high: 16_384,
        ]
        let budgetLevel: ProviderReasoningEffort =
          effort == .xhigh || effort == .max ? .high : effort
        guard
          var budget = request.options.thinkingBudgets?[budgetLevel] ?? defaultBudgets[budgetLevel]
        else {
          throw failure(
            .unsupportedCapability, providerID: request.providerID,
            operation: "anthropic.request.reasoning",
            message: "reasoning effort is unsupported by budget thinking")
        }
        let modelLimit = context.model.maximumOutputTokens ?? maximumOutputTokens
        let outputLimit =
          request.options.maximumOutputTokens.map { min($0 + budget, modelLimit) } ?? modelLimit
        budget = min(budget, max(0, outputLimit - 1_024))
        guard budget > 0 else {
          throw failure(
            .invalidRequest, providerID: request.providerID,
            operation: "anthropic.request.reasoning",
            message: "output limit leaves no room for reasoning")
        }
        body["max_tokens"] = .integer(Int64(outputLimit))
        let display =
          request.options.providerOptions["thinkingDisplay"]?.stringValue ?? "summarized"
        body["thinking"] = .object([
          "type": .string("enabled"), "budget_tokens": .integer(Int64(budget)),
          "display": .string(display),
        ])
      }
    } else if context.model.capabilities.reasoning,
      context.modelConfiguration.metadata.object("thinkingLevelMap")?["off"] != .null
    {
      body["thinking"] = .object(["type": .string("disabled")])
    }
    if let fallbacks = compat.array("allowedFallbackModels"), !fallbacks.isEmpty {
      body["fallbacks"] = .array(
        fallbacks.compactMap {
          $0.objectValue?.string("model").map { .object(["model": .string($0)]) }
        })
    }
    let initialTools =
      nativeToolChanges
      ? request.messages.first?.systemPayload?.toolsAdded ?? [] : request.tools
    if !initialTools.isEmpty {
      var definitions = try initialTools.enumerated().map { index, tool in
        try toolDefinition(
          tool, providerID: request.providerID, compat: compat,
          isOAuth: renameTools(request, context),
          cacheControl: index == initialTools.indices.last
            && compat.bool("supportsCacheControlOnTools") != false ? cacheControl : nil)
      }
      if nativeToolChanges {
        definitions.append(
          .object([
            "name": .string("__pi_deferred_placeholder__"),
            "description": .string("Reserved placeholder. Never available. Never call this."),
            "input_schema": .object([
              "type": .string("object"), "properties": .object([:]), "required": .array([]),
            ]),
            "defer_loading": .bool(true),
          ]))
      }
      body["tools"] = .array(definitions)
    }
    if let choice = request.options.toolChoice {
      switch choice {
      case .string(let value) where ["auto", "any", "none"].contains(value):
        body["tool_choice"] = .object(["type": .string(value)])
      case _ where choice.objectValue?.string("type") == "tool":
        let value = choice.objectValue!
        guard let name = value.string("name"), !name.isEmpty else {
          throw failure(
            .invalidRequest, providerID: request.providerID,
            operation: "anthropic.request.tool-choice",
            message: "Anthropic named tool choice requires a non-empty name")
        }
        body["tool_choice"] = .object([
          "type": .string("tool"), "name": .string(name),
        ])
      default:
        throw failure(
          .invalidRequest,
          providerID: request.providerID,
          operation: "anthropic.request.tool-choice",
          message: "unsupported Anthropic tool choice"
        )
      }
    }
    if let schema = request.options.responseSchema {
      body["tools"] = .array([
        .object([
          "name": .string("respond"),
          "description": .string("Return the structured response"),
          "input_schema": schema,
        ])
      ])
      body["tool_choice"] = .object([
        "type": .string("tool"), "name": .string("respond"),
      ])
    }
    let supportedProviderOptions: Set<String> = [
      "interleavedThinking", "metadata", "thinkingDisplay", "thinkingEnabled",
      "thinkingBudgetTokens", "effort", "samplingParams", "claudeCodeToolNames",
    ]
    let unknown = Set(request.options.providerOptions.keys).subtracting(supportedProviderOptions)
    guard unknown.isEmpty else {
      throw failure(
        .unsupportedCapability, providerID: request.providerID,
        operation: "anthropic.request.options",
        message:
          "unsupported Anthropic provider options: \(unknown.sorted().joined(separator: ", "))")
    }
    if let metadata = request.options.providerOptions["metadata"]?.objectValue,
      let userID = metadata.string("user_id")
    {
      body["metadata"] = .object(["user_id": .string(userID)])
    }
    return body
  }

  static func isOAuthCredential(_ credential: ProviderCredential?, providerID: String) -> Bool {
    guard providerID != "github-copilot" else { return false }
    switch credential {
    case .apiKey(let value): return value.key.contains("sk-ant-oat")
    case .oauth(let value): return value.accessToken.contains("sk-ant-oat")
    case nil: return false
    }
  }

  private func hasCredentialHeader(_ headers: [String: String]) -> Bool {
    let names = Set(
      headers.compactMap { name, value in
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name.lowercased()
      })
    return !names.isDisjoint(with: ["authorization", "x-api-key", "cf-aig-authorization"])
  }

  private func renameTools(_ request: ProviderRequest, _ context: WireProtocolContext) -> Bool {
    Self.isOAuthCredential(context.credential, providerID: request.providerID)
      && request.options.providerOptions["claudeCodeToolNames"]?.boolValue != false
  }

  private func claudeCodeToolName(_ name: String) -> String {
    let canonical = [
      "read": "Read", "write": "Write", "edit": "Edit", "bash": "Bash", "grep": "Grep",
      "glob": "Glob", "askuserquestion": "AskUserQuestion", "enterplanmode": "EnterPlanMode",
      "exitplanmode": "ExitPlanMode", "killshell": "KillShell", "notebookedit": "NotebookEdit",
      "skill": "Skill", "task": "Task", "taskoutput": "TaskOutput", "todowrite": "TodoWrite",
      "webfetch": "WebFetch", "websearch": "WebSearch",
    ]
    return canonical[name.lowercased()] ?? name
  }

  private func isUnsupportedStrictKeyword(_ key: String, _ value: JSONValue) -> Bool {
    switch key {
    case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
      "maxItems", "uniqueItems", "minContains", "maxContains", "minProperties", "maxProperties":
      return true
    case "minItems":
      return ![.integer(0), .integer(1), .number(0), .number(1)].contains(value)
    case "format":
      guard let format = value.stringValue else { return true }
      return ![
        "date-time", "time", "date", "duration", "email", "hostname", "uri", "ipv4", "ipv6", "uuid",
      ].contains(format)
    default: return false
    }
  }

  private func anthropicToolSchema(_ schema: JSONValue, strict: Bool) -> JSONValue {
    guard var object = schema.objectValue else {
      return .object([
        "type": .string("object"), "properties": .object([:]), "required": .array([]),
      ])
    }
    var legacy: [String: JSONValue] = [
      "type": .string("object"),
      "properties": object["properties"]?.objectValue.map(JSONValue.object) ?? .object([:]),
      "required": object["required"]?.arrayValue.map(JSONValue.array) ?? .array([]),
    ]
    for key in ["additionalProperties", "$schema", "$defs", "definitions"] {
      legacy[key] = object[key]
    }
    guard strict else { return .object(legacy) }
    for (key, value) in legacy { object[key] = value }
    return .object(object)
  }

  private func applyingCacheControlToLastUserMessage(
    _ messages: [JSONValue],
    cacheControl: JSONValue?
  ) -> [JSONValue] {
    guard let cacheControl, !messages.isEmpty else { return messages }
    var messages = messages
    let index = messages.index(before: messages.endIndex)
    guard case .object(var message) = messages[index],
      ["user", "system"].contains(message.string("role") ?? ""),
      let content = message["content"]
    else { return messages }
    switch content {
    case .string(let text):
      message["content"] = .array([
        .object([
          "type": .string("text"),
          "text": .string(text),
          "cache_control": cacheControl,
        ])
      ])
    case .array(var blocks):
      guard !blocks.isEmpty else { return messages }
      let blockIndex = blocks.index(before: blocks.endIndex)
      guard case .object(var block) = blocks[blockIndex],
        let type = block.string("type"),
        ["text", "image", "tool_result", "tool_addition", "tool_removal"].contains(type)
      else { return messages }
      block["cache_control"] = cacheControl
      blocks[blockIndex] = .object(block)
      message["content"] = .array(blocks)
    default:
      return messages
    }
    messages[index] = .object(message)
    return messages
  }

  private func makeMessages(
    _ messages: [ProviderMessage], context: WireProtocolContext,
    isOAuth: Bool = false, nativeToolChanges: Bool = false
  ) throws -> [JSONValue] {
    let compat = context.modelConfiguration.metadata.object("compat") ?? [:]
    var pending: [JSONValue] = []
    var converted: [JSONValue] = []
    for (index, message) in messages.enumerated() {
      if let system = message.systemPayload {
        guard index > 0, compat.bool("supportsMidConvoSystemMessages") == true else { continue }
        var blocks: [JSONValue] = []
        if !system.content.isEmpty {
          blocks.append(.object(["type": .string("text"), "text": .string(system.content)]))
        }
        if nativeToolChanges {
          let redefined = Set(system.toolsAdded.map(\.name))
          for name in system.toolsRemoved where !redefined.contains(name) {
            blocks.append(
              .object([
                "type": .string("tool_removal"),
                "tool": .object([
                  "type": .string("tool_reference"),
                  "name": .string(isOAuth ? claudeCodeToolName(name) : name),
                ]),
              ]))
          }
          for tool in system.toolsAdded {
            let definition = try toolDefinition(
              tool, providerID: context.provider.id, compat: compat, isOAuth: isOAuth)
            blocks.append(
              .object([
                "type": .string("tool_addition"),
                "tool": .object([
                  "type": .string("tool_definition"), "definition": definition,
                ]),
              ]))
          }
        }
        if !blocks.isEmpty {
          pending.append(.object(["role": .string("system"), "content": .array(blocks)]))
        }
        continue
      }
      guard let value = try makeConversationMessage(message, context: context, isOAuth: isOAuth)
      else { continue }
      if value.objectValue?.string("role") == "assistant" {
        converted.append(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
      }
      converted.append(value)
    }
    converted.append(contentsOf: pending)
    return groupingConsecutiveToolResults(converted)
  }

  private func makeConversationMessage(
    _ message: ProviderMessage, context: WireProtocolContext, isOAuth: Bool
  )
    throws -> JSONValue?
  {
    let target = ProviderMessageSource(
      api: protocolID, providerID: context.provider.id, modelID: context.model.id)
    let allowEmptySignature =
      context.modelConfiguration.metadata.object("compat")?.bool("allowEmptySignature") == true
    switch message {
    case .system, .systemMessage:
      return nil
    case .user(let content):
      if content.count == 1, case .text(let text) = content[0] {
        return .object([
          "role": .string("user"),
          "content": .string(text),
        ])
      }
      return .object([
        "role": .string("user"),
        "content": .array(try content.map(makeUserContent(_:))),
      ])
    case .userMessage(let user):
      return try makeMessages([.user(user.content)], context: context)[0]
    case .assistant(let content):
      let blocks = content.compactMap {
        makeAssistantContent($0, allowEmptySignature: allowEmptySignature, isOAuth: isOAuth)
      }
      guard !blocks.isEmpty else { return nil }
      return .object(["role": .string("assistant"), "content": .array(blocks)])
    case .assistantMessage(let assistant):
      guard let content = assistant.replayContent(for: target) else { return nil }
      let blocks = content.compactMap {
        makeAssistantContent($0, allowEmptySignature: allowEmptySignature, isOAuth: isOAuth)
      }
      guard !blocks.isEmpty else { return nil }
      return .object(["role": .string("assistant"), "content": .array(blocks)])
    case .toolResult(let result):
      let split = ErrorToolResultImages(result)
      let content = split?.content ?? result.content
      let hasImage = content.contains { item in
        if case .image = item { return true }
        return false
      }
      let resultContent: JSONValue
      if !hasImage {
        resultContent = .string(
          content.compactMap { item -> String? in
            guard case .text(let text) = item else { return nil }
            return text
          }.joined(separator: "\n")
        )
      } else {
        var resultBlocks = try content.map(makeToolResultContent(_:))
        if !content.contains(where: {
          if case .text = $0 { return true }
          return false
        }) {
          resultBlocks.insert(
            .object(["type": .string("text"), "text": .string("(see attached image)")]), at: 0)
        }
        resultContent = .array(resultBlocks)
      }
      var blocks: [JSONValue] = [
        .object([
          "type": .string("tool_result"),
          "tool_use_id": .string(result.toolCallID),
          "is_error": .bool(result.isError),
          "content": resultContent,
        ])
      ]
      if let split {
        blocks.append(.object(["type": .string("text"), "text": .string(split.caption)]))
        blocks.append(contentsOf: try split.images.map { try makeUserContent(.image($0)) })
      }
      return .object(["role": .string("user"), "content": .array(blocks)])
    }
  }

  private func toolDefinition(
    _ tool: ProviderToolDefinition, providerID: String, compat: [String: JSONValue],
    isOAuth: Bool, cacheControl: JSONValue? = nil
  ) throws -> JSONValue {
    let resolved = try ProviderConstrainedSamplingResolver.jsonSchema(
      for: tool, supportsStrictMode: compat.bool("supportsStrictTools") == true,
      providerID: providerID, operation: "anthropic.request.tool-schema",
      isUnsupportedKeyword: isUnsupportedStrictKeyword)
    var value: [String: JSONValue] = [
      "name": .string(isOAuth ? claudeCodeToolName(tool.name) : tool.name),
      "description": .string(tool.description),
      "input_schema": anthropicToolSchema(resolved.schema, strict: resolved.strict == true),
    ]
    if resolved.strict == true { value["strict"] = .bool(true) }
    if compat.bool("supportsEagerToolInputStreaming") != false {
      value["eager_input_streaming"] = .bool(true)
    }
    if let cacheControl { value["cache_control"] = cacheControl }
    return .object(value)
  }

  private func rawThinkingEnabled(_ request: ProviderRequest) -> JSONValue? {
    guard
      ["thinkingEnabled", "thinkingBudgetTokens", "effort"].contains(where: {
        request.options.providerOptions[$0] != nil
      })
    else { return nil }
    return request.options.providerOptions["thinkingEnabled"] ?? .null
  }

  private func managedThinkingLevel(
    request: ProviderRequest,
    context: WireProtocolContext
  ) -> String? {
    guard
      context.modelConfiguration.metadata.object("compat")?.bool("supportsMidConvoEffort")
        == true
    else { return nil }
    if let rawThinking = rawThinkingEnabled(request) {
      if context.model.capabilities.reasoning, rawThinking == .bool(false),
        context.modelConfiguration.metadata.object("thinkingLevelMap")?["off"] != .null
      {
        return nil
      }
      return request.options.providerOptions.string("effort") ?? "high"
    }
    let requested = request.options.reasoningEffort ?? .high
    guard requested != .off else { return nil }
    return context.modelConfiguration.metadata.object("thinkingLevelMap")?.string(
      requested.rawValue)
      ?? (requested == .minimal ? "low" : requested.rawValue)
  }

  private func insertingThinkingLevelMessages(
    _ wireMessages: [JSONValue],
    messages: [ProviderMessage],
    activeEffort: String,
    providerID: String
  ) -> [JSONValue] {
    var result: [JSONValue] = []
    var wireIndex = 0
    for message in messages {
      guard case .assistantMessage(let assistant) = message else { continue }
      guard
        assistant.replayContent(
          for: ProviderMessageSource(
            api: protocolID, providerID: providerID, modelID: assistant.source.modelID)) != nil
      else { continue }
      while wireIndex < wireMessages.count,
        wireMessages[wireIndex].objectValue?.string("role") != "assistant"
      {
        result.append(wireMessages[wireIndex])
        wireIndex += 1
      }
      guard wireIndex < wireMessages.count else { break }
      if assistant.source.api == protocolID,
        assistant.source.providerID == providerID,
        let effort = assistant.providerMetadata["providerThinkingLevel"]?.stringValue,
        isAnthropicEffort(effort)
      {
        result.append(thinkingLevelMessage(effort))
      }
      result.append(wireMessages[wireIndex])
      wireIndex += 1
    }
    result.append(contentsOf: wireMessages.dropFirst(wireIndex))
    result.append(thinkingLevelMessage(activeEffort))
    return result
  }

  private func thinkingLevelMessage(_ effort: String) -> JSONValue {
    .object([
      "role": .string("system"),
      "content": .array([]),
      "output_config": .object(["effort": .string(effort)]),
    ])
  }

  private func isAnthropicEffort(_ value: String) -> Bool {
    ["low", "medium", "high", "xhigh", "max"].contains(value)
  }

  private func groupingConsecutiveToolResults(_ messages: [JSONValue]) -> [JSONValue] {
    var grouped: [JSONValue] = []
    for value in messages {
      guard case .object(let message) = value,
        message.string("role") == "user",
        case .array(let content)? = message["content"],
        content.first?.objectValue?.string("type") == "tool_result",
        let last = grouped.indices.last,
        case .object(var previous) = grouped[last],
        previous.string("role") == "user",
        case .array(let previousContent)? = previous["content"],
        previousContent.first?.objectValue?.string("type") == "tool_result"
      else {
        grouped.append(value)
        continue
      }
      let previousResults = previousContent.prefix {
        $0.objectValue?.string("type") == "tool_result"
      }
      let nextResults = content.prefix { $0.objectValue?.string("type") == "tool_result" }
      previous["content"] = .array(
        Array(previousResults) + Array(nextResults)
          + previousContent.dropFirst(previousResults.count) + content.dropFirst(nextResults.count))
      grouped[last] = .object(previous)
    }
    return grouped
  }

  private func makeUserContent(_ content: ProviderUserContent) throws -> JSONValue {
    switch content {
    case .textUTF16(let units):
      try makeUserContent(.text(ProviderInputText.sanitizeUTF16(units)))
    case .unrecognized:
      throw ProviderInputText.unsupportedContent("anthropic")
    case .text(let text):
      .object(["type": .string("text"), "text": .string(text)])
    case .image(let image):
      try makeImage(image)
    }
  }

  private func makeAssistantContent(
    _ content: ProviderAssistantContent, allowEmptySignature: Bool, isOAuth: Bool
  ) -> JSONValue? {
    switch content {
    case .textUTF16(let units):
      return makeAssistantContent(
        .text(ProviderInputText.sanitizeUTF16(units)), allowEmptySignature: allowEmptySignature,
        isOAuth: isOAuth)
    case .unrecognized:
      return nil
    case .text(let text):
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return .object(["type": .string("text"), "text": .string(text)])
    case .signedText(let text):
      guard !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return .object(["type": .string("text"), "text": .string(text.text)])
    case .reasoning(let reasoning):
      if reasoning.isRedacted == true {
        return .object([
          "type": .string("redacted_thinking"),
          "data": reasoning.signature.map(JSONValue.string) ?? .string(""),
        ])
      }
      let signature = reasoning.signature.flatMap {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
      }
      guard
        !reasoning.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || signature != nil
      else { return nil }
      if signature == nil, !allowEmptySignature {
        return .object(["type": .string("text"), "text": .string(reasoning.text)])
      }
      return .object([
        "type": .string("thinking"),
        "thinking": .string(reasoning.text),
        "signature": .string(signature ?? ""),
      ])
    case .toolCall(let call):
      return .object([
        "type": .string("tool_use"),
        "id": .string(call.id),
        "name": .string(isOAuth ? claudeCodeToolName(call.name) : call.name),
        "input": call.arguments,
      ])
    }
  }

  private func makeToolResultContent(_ content: ProviderToolResultContent) throws -> JSONValue {
    switch content {
    case .text(let text):
      .object(["type": .string("text"), "text": .string(text)])
    case .image(let image):
      try makeImage(image)
    }
  }

  private func makeImage(_ image: ProviderImage) throws -> JSONValue {
    switch image {
    case .data(let data, let mimeType):
      return .object([
        "type": .string("image"),
        "source": .object([
          "type": .string("base64"),
          "media_type": .string(mimeType),
          "data": .string(data.base64EncodedString()),
        ]),
      ])
    case .remoteURL:
      throw failure(
        .unsupportedCapability,
        providerID: nil,
        operation: "anthropic.request.image",
        message: "Anthropic Messages requires image bytes instead of a remote URL"
      )
    }
  }

  private func failure(
    _ code: ProviderRuntimeFailure.Code,
    providerID: String?,
    operation: String,
    message: String,
    cause: String? = nil
  ) -> ProviderRuntimeFailure {
    ProviderRuntimeFailure(
      code: code,
      message: message,
      providerID: providerID,
      operation: operation,
      causeDescription: cause
    )
  }
}

private struct AnthropicEventReducer {
  let providerID: String
  let requestedModelID: String
  let providerThinkingLevel: String?
  var pricing: ProviderUsagePricing?
  let fallbackModels: [JSONValue]
  let isOpenRouter: Bool
  let diagnostics: [JSONValue]
  private var reportedAccounting: [String: JSONValue] = [:]
  private var inputTransformations: [JSONValue]?
  private var responseID: String?
  private let oauthTools: [String]
  private var responseModelID: String?
  private var inputTokens: Int? = 0
  private var cachedInputTokens: Int? = 0
  private var cacheWriteTokens: Int? = 0
  private var cacheWrite1hTokens = 0
  private var outputTokens: Int? = 0
  private var reasoningTokens: Int?
  private var rawFinishReason: String?
  private var textBlocks: [Int: String] = [:]
  private var reasoningBlocks: [Int: ReasoningBlock] = [:]
  private var completedTools: [Int: ProviderToolCall] = [:]
  private var toolBlocks: [Int: ToolBlock] = [:]
  private var finishReason: ProviderFinishReason?
  private var started = false
  private var terminal = false

  init(
    providerID: String,
    requestedModelID: String,
    providerThinkingLevel: String?,
    pricing: ProviderUsagePricing?,
    oauthTools: [String] = [], isOpenRouter: Bool = false,
    fallbackModels: [JSONValue] = [], diagnostics: [JSONValue] = []
  ) {
    self.providerID = providerID
    self.requestedModelID = requestedModelID
    self.providerThinkingLevel = providerThinkingLevel
    self.pricing = pricing
    self.oauthTools = oauthTools
    self.isOpenRouter = isOpenRouter
    self.fallbackModels = fallbackModels
    self.diagnostics = diagnostics
  }

  mutating func reduce(_ event: ServerSentEvent, observation: ProviderWireObservation) async throws
    -> [ProviderEvent]
  {
    if event.event == "error" {
      throw ProviderRuntimeFailure(
        code: .transportFailed, message: event.data, providerID: providerID,
        operation: "anthropic.event.error", causeDescription: nil)
    }
    guard let name = event.event,
      [
        "message_start", "message_delta", "message_stop",
        "content_block_start", "content_block_delta", "content_block_stop",
      ].contains(name)
    else { return [] }
    let object = try decodeJSONObject(
      Data(repairJSONStringLiterals(event.data).utf8),
      providerID: providerID,
      operation: "anthropic.event.decode"
    )
    try await observation.streamEvent(.object(object))
    let type = object.string("type")
    switch type {
    case "ping":
      return []
    case "message_start":
      guard let message = object.object("message") else {
        throw invalid("message_start is missing message")
      }
      started = true
      if let transformations = message.array("input_transformations") {
        inputTransformations = transformations
      }
      responseID = message.string("id")
      let model = message.string("model")
      responseModelID = model
      if let model, model != requestedModelID,
        let fallback = fallbackModels.compactMap(\.objectValue).first(where: {
          $0.string("provider") == providerID && $0.string("model") == model
        }), let cost = fallback["cost"]
      {
        pricing = try ProviderUsagePricing.parse(
          metadata: ["cost": cost], providerID: providerID,
          operation: "anthropic.usage.fallback-pricing")
      }
      if let usage = message.object("usage") {
        if let input = usage.int("input_tokens") { inputTokens = input }
        if let output = usage.int("output_tokens") { outputTokens = output }
        if let cacheRead = usage.int("cache_read_input_tokens") { cachedInputTokens = cacheRead }
        if let cacheWrite = usage.int("cache_creation_input_tokens") {
          cacheWriteTokens = cacheWrite
        }
        cacheWrite1hTokens =
          usage.object("cache_creation")?.int("ephemeral_1h_input_tokens") ?? 0
      }
      return [
        .responseStarted(
          ProviderResponseMetadata(
            responseID: nil,
            providerID: providerID,
            modelID: requestedModelID,
            providerMetadata: diagnostics.isEmpty ? [:] : ["diagnostics": .array(diagnostics)]
          )
        )
      ]
    case "content_block_start":
      guard let index = object.int("index"),
        let block = object.object("content_block"),
        let blockType = block.string("type")
      else { throw invalid("content_block_start is malformed") }
      if blockType == "fallback" {
        guard textBlocks.isEmpty, reasoningBlocks.isEmpty, toolBlocks.isEmpty,
          completedTools.isEmpty
        else {
          throw invalid("Anthropic performed an unsupported mid-output model fallback")
        }
        return []
      }
      if blockType == "tool_use" {
        guard let id = block.string("id"), let wireName = block.string("name") else {
          throw invalid("tool_use block is missing id or name")
        }
        let name =
          oauthTools.first { $0.caseInsensitiveCompare(wireName) == .orderedSame } ?? wireName
        let initial = block["input"] ?? .object([:])
        let initialText =
          initial.objectValue?.isEmpty == false
          ? String(decoding: try JSONEncoder().encode(initial), as: UTF8.self) : ""
        toolBlocks[index] = ToolBlock(id: id, name: name, partialJSON: initialText)
        try await observation.startToolArguments(id: id, initial: initial, seedText: initialText)
        return [.toolCallStarted(id: id, name: name)]
      }
      if blockType == "text" {
        textBlocks[index] = block.string("text") ?? ""
      } else if blockType == "thinking" {
        reasoningBlocks[index] = ReasoningBlock(
          text: block.string("thinking") ?? "",
          signature: block.string("signature") ?? "",
          isRedacted: false
        )
      } else if blockType == "redacted_thinking" {
        guard let data = block.string("data"), !data.isEmpty else {
          throw invalid("redacted_thinking block is missing data")
        }
        reasoningBlocks[index] = ReasoningBlock(
          text: "[Reasoning redacted]", signature: data, isRedacted: true)
        return [.reasoningDelta("[Reasoning redacted]")]
      }
      return []
    case "content_block_delta":
      guard let index = object.int("index"), let delta = object.object("delta"),
        let deltaType = delta.string("type")
      else { throw invalid("content_block_delta is malformed") }
      switch deltaType {
      case "text_delta":
        guard let text = delta.string("text") else { throw invalid("text delta is missing text") }
        textBlocks[index, default: ""] += text
        return [.textDelta(text)]
      case "thinking_delta":
        guard let text = delta.string("thinking") else {
          throw invalid("thinking delta is missing text")
        }
        var block =
          reasoningBlocks[index]
          ?? ReasoningBlock(text: "", signature: "", isRedacted: false)
        block.text += text
        reasoningBlocks[index] = block
        return [.reasoningDelta(text)]
      case "signature_delta":
        guard let signature = delta.string("signature") else {
          throw invalid("signature delta is missing signature")
        }
        if signature.isEmpty { return [] }
        var block =
          reasoningBlocks[index]
          ?? ReasoningBlock(text: "", signature: "", isRedacted: false)
        block.signature += signature
        reasoningBlocks[index] = block
        return [.reasoningSignatureDelta(signature)]
      case "input_json_delta":
        guard let partial = delta.string("partial_json"), let block = toolBlocks[index] else {
          throw invalid("tool input delta has no matching tool block")
        }
        block.partialJSON += partial
        toolBlocks[index] = block
        return [.toolInputDelta(id: block.id, delta: partial)]
      default:
        throw invalid("unsupported Anthropic delta: \(deltaType)")
      }
    case "content_block_stop":
      guard let index = object.int("index") else {
        throw invalid("content_block_stop is missing index")
      }
      if let reasoning = reasoningBlocks[index], reasoning.isRedacted {
        return [.reasoningSignatureDelta(reasoning.signature)]
      }
      guard let block = toolBlocks.removeValue(forKey: index) else { return [] }
      let call = ProviderToolCall.parsing(id: block.id, name: block.name, input: block.partialJSON)
      completedTools[index] = call
      return [.toolCallCompleted(call)]
    case "message_delta":
      if let transformations = object.array("input_transformations") {
        inputTransformations = transformations
      }
      reportedAccounting = object.object("usage") ?? [:]
      if let delta = object.object("delta"), let reason = delta.string("stop_reason") {
        rawFinishReason = reason
        if reason == "refusal" || reason == "sensitive" {
          throw ProviderRuntimeFailure(
            code: .transportFailed,
            message: reason == "sensitive"
              ? "Provider stopped with: sensitive"
              : (delta.object("stop_details")?.string("explanation").flatMap {
                $0.isEmpty ? nil : $0
              }
                ?? "The model refused to complete the request"),
            providerID: providerID,
            operation: "anthropic.event.error",
            causeDescription: reason,
            providerMetadata: ["rawStopReason": .string(reason)]
          )
        }
        finishReason = try mapFinishReason(reason)
      }
      if let usage = object.object("usage") {
        if let input = usage.int("input_tokens") { inputTokens = input }
        if let output = usage.int("output_tokens") { outputTokens = output }
        if let cacheRead = usage.int("cache_read_input_tokens") { cachedInputTokens = cacheRead }
        if let cacheWrite = usage.int("cache_creation_input_tokens") {
          cacheWriteTokens = cacheWrite
        }
        if let cacheWrite1h = usage.object("cache_creation")?.int("ephemeral_1h_input_tokens") {
          cacheWrite1hTokens = cacheWrite1h
        }
        if let reasoning = usage.object("output_tokens_details")?.int("thinking_tokens") {
          reasoningTokens = reasoning
        }
      }
      let input = inputTokens ?? 0
      let output = outputTokens ?? 0
      let cacheRead = cachedInputTokens ?? 0
      let cacheWrite = cacheWriteTokens ?? 0
      guard let pricing else {
        throw ProviderRuntimeFailure(
          code: .upstreamDrift, message: "model cost rates are missing",
          providerID: providerID, operation: "anthropic.usage.pricing",
          causeDescription: nil)
      }
      return [
        .usage(
          ProviderUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            reasoningTokens: reasoningTokens,
            cachedInputTokens: cachedInputTokens,
            cacheWriteTokens: cacheWriteTokens,
            totalTokens: input + output + cacheRead + cacheWrite,
            providerMetadata: (object.object("usage") ?? [:]).merging(
              ["cacheWrite1h": .integer(Int64(cacheWrite1hTokens))],
              uniquingKeysWith: { _, value in value }),
            cost: pricing.cost(
              input: input, output: output, cacheRead: cacheRead,
              cacheWrite: cacheWrite, cacheWrite1h: cacheWrite1hTokens)
          ).applyingOpenRouterCost(reportedAccounting, enabled: isOpenRouter)
        )
      ]
    case "message_stop":
      guard started else { throw invalid("message_stop arrived before message_start") }
      guard toolBlocks.isEmpty else {
        throw invalid("message_stop arrived with incomplete tool calls")
      }
      guard finishReason != nil else {
        throw invalid("message_stop arrived without a stop reason")
      }
      terminal = true
      return []
    default:
      return []
    }
  }

  func finish() throws -> [ProviderEvent] {
    if started && !terminal {
      throw ProviderRuntimeFailure(
        code: .incompleteStream,
        message: "Anthropic stream ended before message_stop",
        providerID: providerID,
        operation: "anthropic.event.finish",
        causeDescription: nil)
    }
    guard terminal, let finishReason else {
      throw invalid("Anthropic stream ended without message_stop")
    }
    return [responseSnapshot(finishReason), .completed(finishReason)]
  }

  private func mapFinishReason(_ value: String) throws -> ProviderFinishReason {
    switch value {
    case "max_tokens": .length
    case "tool_use": .toolCalls
    case "end_turn", "pause_turn", "stop_sequence": .stop
    case "schema_enforcement_failed":
      throw ProviderRuntimeFailure(
        code: .transportFailed,
        message:
          "Claude's output did not match a strict schema (schema_enforcement_failed); the request can be sent again",
        providerID: providerID, operation: "anthropic.event.error", causeDescription: value,
        providerMetadata: ["rawStopReason": .string(value), "retryable": .bool(true)])
    default:
      throw ProviderRuntimeFailure(
        code: .transportFailed, message: "Unhandled stop reason: \(value)",
        providerID: providerID, operation: "anthropic.event.error", causeDescription: value,
        providerMetadata: ["rawStopReason": .string(value)])
    }
  }

  private func invalid(_ message: String) -> ProviderRuntimeFailure {
    ProviderRuntimeFailure(
      code: .invalidResponse,
      message: message,
      providerID: providerID,
      operation: "anthropic.event.reduce",
      causeDescription: nil
    )
  }

  private func responseSnapshot(_ reason: ProviderFinishReason) -> ProviderEvent {
    let indices = Set(textBlocks.keys)
      .union(reasoningBlocks.keys)
      .union(completedTools.keys)
      .sorted()
    let content: [ProviderResponseContent] = indices.compactMap { index in
      if let text = textBlocks[index] {
        return .text(ProviderTextContent(text: text, signature: nil))
      }
      if let reasoning = reasoningBlocks[index] {
        return .reasoning(
          ProviderReasoningContent(
            text: reasoning.text,
            signature: reasoning.signature.isEmpty ? nil : reasoning.signature,
            isRedacted: reasoning.isRedacted ? true : nil,
            providerMetadata: [:]
          ))
      }
      if let tool = completedTools[index] { return .toolCall(tool) }
      return nil
    }
    let input = inputTokens ?? 0
    let output = outputTokens ?? 0
    let cacheRead = cachedInputTokens ?? 0
    let cacheWrite = cacheWriteTokens ?? 0
    var metadata =
      providerThinkingLevel.map { ["providerThinkingLevel": JSONValue.string($0)] } ?? [:]
    var allDiagnostics = diagnostics
    if let inputTransformations, !inputTransformations.isEmpty {
      allDiagnostics.append(
        .object([
          "type": .string("anthropic_input_transformations"),
          "timestamp": .integer(Int64(Date().timeIntervalSince1970 * 1_000)),
          "details": .object([
            "transformations": .array(
              inputTransformations.map { value in
                .object(
                  (value.objectValue ?? [:]).filter {
                    ["type", "path", "reason"].contains($0.key) && $0.value != .null
                  })
              })
          ]),
        ]))
    }
    if !allDiagnostics.isEmpty { metadata["diagnostics"] = .array(allDiagnostics) }
    return .responseSnapshot(
      ProviderResponseSnapshot(
        responseID: responseID,
        providerID: providerID,
        protocolID: "anthropic-messages",
        modelID: requestedModelID,
        responseModelID: responseModelID == requestedModelID ? nil : responseModelID,
        content: content,
        usage: ProviderUsage(
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          reasoningTokens: reasoningTokens,
          cachedInputTokens: cachedInputTokens,
          cacheWriteTokens: cacheWriteTokens ?? 0,
          totalTokens: input + output + cacheRead + cacheWrite,
          providerMetadata: ["cacheWrite1h": .integer(Int64(cacheWrite1hTokens))],
          cost: pricing?.cost(
            input: input, output: output, cacheRead: cacheRead,
            cacheWrite: cacheWrite, cacheWrite1h: cacheWrite1hTokens)
        ).applyingOpenRouterCost(reportedAccounting, enabled: isOpenRouter),
        finishReason: reason,
        rawFinishReason: rawFinishReason,
        timestampMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
        providerMetadata: metadata
      ))
  }

  private final class ToolBlock {
    let id: String
    let name: String
    var partialJSON: String
    init(id: String, name: String, partialJSON: String) {
      self.id = id
      self.name = name
      self.partialJSON = partialJSON
    }
  }

  private struct ReasoningBlock {
    var text: String
    var signature: String
    var isRedacted: Bool
  }
}
