import Foundation

struct GoogleInteractionsError: Codable, Sendable {
  let message: String
  let final: Bool

  static func classify(status: Int, headers: [String: String], body: String, modelID: String)
    -> Self
  {
    let raw = body.trimmingCharacters(in: .whitespacesAndNewlines)
    let json =
      raw.hasPrefix("{") || raw.hasPrefix("[")
      ? raw : String(raw.split(separator: "\n").first { $0.hasPrefix("data:") }?.dropFirst(5) ?? "")
    let value = try? JSONValue(jsonData: Data(json.utf8))
    let first = value?.arrayValue?.first ?? value
    let error = first?.objectValue?.object("error")
    let text = error?.string("message") ?? raw
    let details = error?.string("message") == nil ? [] : error?.array("details") ?? []
    func detail(_ type: String) -> [String: JSONValue]? {
      details.compactMap(\.objectValue).first {
        $0.string("@type")?.hasSuffix("google.rpc." + type) == true
      }
    }
    func matches(_ pattern: String) -> Bool {
      text.range(of: pattern, options: [.caseInsensitive, .regularExpression]) != nil
    }
    let reason = detail("ErrorInfo")?.string("reason")
    let unavailable =
      "\(modelID) is not available on the Google AI Ultra plan. Choose another model."
    func result(_ hint: String? = nil, final: Bool = false) -> Self {
      .init(
        message: [String(status), text, hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(
          separator: " "), final: final)
    }
    if status == 429 {
      let wait = headers.first { $0.key.lowercased() == "retry-after" }.flatMap {
        Double($0.value.trimmingCharacters(in: .whitespaces))
      }.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
      let list = detail("QuotaFailure")?.array("violations")?.compactMap(\.objectValue) ?? []
      let monthly = list.first {
        $0.string("quotaId")?.range(of: "Month|Per30Days|Week|PerDay", options: .regularExpression)
          != nil
      }
      let violation = monthly ?? list.first
      let limit =
        violation?.number("quotaValue")
        ?? violation?.string("quotaValue").flatMap {
          Double($0.trimmingCharacters(in: .whitespaces))
        }
      let explained = matches("reached (?:your monthly|today's) .*?(?:allowance|limit)")
      let sanitized =
        #"rate limit exceeded(?: for model \S+)? \((?:limit: \d+ )?(?:tokens|requests|usage|allowance) per (?:month|day)\)"#
      let upgrade =
        text.contains("Please upgrade your tier") && !text.contains("Please retry in")
        && wait == nil
      if matches(sanitized.replacingOccurrences(of: #"(?:limit: \d+ )?"#, with: "limit: 0 "))
        || (!explained && (limit == 0 || upgrade))
      {
        return result(unavailable, final: true)
      }
      guard explained || matches(sanitized) || monthly != nil || (wait ?? 0) >= 300 else {
        return result()
      }
      var reset: String?
      if let wait, wait >= 300, let m = Int(exactly: ceil(wait / 60)) {
        reset = m >= 1440 ? "\(m/1440)d \(m%1440/60)h" : m >= 60 ? "\(m/60)h \(m%60)m" : "\(m)m"
      }
      let guide = "Learn more: https://ai.dev/connect"
      if explained {
        return result((reset.map { "Resets in " + $0 + ". " } ?? "") + guide, final: true)
      }
      return result(
        "Monthly Google AI Ultra allowance reached"
          + (reset.map { " (resets in " + $0 + ")" } ?? "") + ". Use a Gemini API key until then. "
          + guide, final: true)
    }
    if status == 400
      && matches("not supported for per-user quota|(?:isn't|aren't) supported for this request")
    {
      return result(unavailable)
    }
    if status == 401
      || (status == 403
        && (reason == "ACCESS_TOKEN_SCOPE_INSUFFICIENT"
          || matches("insufficient authentication scopes")))
    {
      return result("Please sign in again.")
    }
    if status == 403 && (reason == "SERVICE_DISABLED" || matches("oauth client is not authorized"))
    {
      return result("The Google AI Ultra plan is currently unavailable in Pi.")
    }
    if status == 402 || status == 403 {
      return result(
        "Your Google account does not have an eligible Google AI Ultra plan. Upgrade at https://ai.dev/ultra, or use a Gemini API key."
      )
    }
    return result()
  }
}
