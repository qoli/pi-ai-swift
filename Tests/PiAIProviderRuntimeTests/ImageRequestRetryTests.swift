import Foundation
import Testing

@testable import PiAIProviderRuntime

@Suite
struct ImageRequestRetryTests {
  @Test
  func imageRetryDefaultsAndExplicitZeroMatchPinnedSource() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    func load(_ directory: String) throws -> [JSONValue] {
      try JSONValue(
        jsonData: Data(
          contentsOf: root.appending(
            path: "Fixtures/Differential/\(directory)/image-request-retry.json"))
      ).objectValue!.array("cases")!
    }
    let inputs = try load("Cases")
    let expected = try load("Oracle")
    #expect(inputs.count == expected.count)
    for (input, oracle) in zip(inputs, expected) {
      #expect(try await ImageRequestRetryFixtures.observe(input.objectValue!) == oracle)
    }
  }
}
