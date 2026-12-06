import Foundation

enum ProviderPiUsage {
  static func parse(_ raw: JSONValue?, context: WireProtocolContext) throws -> ProviderUsage? {
    guard let value = raw?.objectValue else { return nil }
    let cost = value.object("cost")
    let providerCost = cost?.number("total").flatMap { $0.isFinite ? $0 : nil }
    guard value.number("input") != nil || value.number("output") != nil || providerCost != nil
    else { return nil }
    func count(_ name: String) -> Int {
      guard let number = value.number(name), number.isFinite, number >= 0 else { return 0 }
      return Int(number)
    }
    func split(_ name: String) -> Int? {
      guard let number = value.number(name), number.isFinite, number >= 0 else { return nil }
      return Int(number)
    }
    let input = count("input")
    let output = count("output")
    let read = count("cacheRead")
    let write = count("cacheWrite")
    var metadata = value
    metadata["imageOutput"] = split("imageOutput").map { .integer(Int64($0)) }
    let normalizedCost: ProviderUsageCost?
    if let cost, providerCost != nil {
      func amount(_ key: String) -> Double {
        let number = cost.number(key) ?? 0
        return number.isFinite && number >= 0 ? number : 0
      }
      normalizedCost = .init(
        input: amount("input"), output: amount("output"), cacheRead: amount("cacheRead"),
        cacheWrite: amount("cacheWrite"), total: amount("total"),
        totalFromProvider: cost.bool("totalFromProvider"))
    } else {
      let pricing = try ProviderUsagePricing.parse(
        metadata: context.modelConfiguration.metadata, providerID: context.model.providerID,
        operation: "provider.pi.usage")
      normalizedCost = pricing?.cost(
        input: input, output: output, cacheRead: read, cacheWrite: write,
        imageOutput: split("imageOutput"))
    }
    return .init(
      inputTokens: input, outputTokens: output, reasoningTokens: split("reasoning"),
      cachedInputTokens: read, cacheWriteTokens: write,
      totalTokens: split("totalTokens") ?? input + output + read + write,
      providerMetadata: metadata, cost: normalizedCost)
  }
}
