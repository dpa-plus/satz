import Foundation
import Testing
@testable import SatzKit

private struct MeaningCase: Decodable, Sendable {
    let input: String, output: String
    let vocabulary: [String]?
    let accept: String?
}

@Suite struct CleanupMeaningTests {
    @Test(arguments: CleanupLevel.presets + [.custom])
    func meaningChecksAndFallback(level: CleanupLevel) async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/cleanup-meaning-cases.json")
        let cases = try JSONDecoder().decode([MeaningCase].self, from: Data(contentsOf: file))
        for item in cases {
            let allowed = level == .custom || item.accept == "all" || (item.accept == "flexible" && level != .punctuation)
            let job = CleanupJob(provider: .apple, model: CleanupCatalog.model(CleanupProvider.apple.defaultModel, for: .apple),
                                 address: "", key: nil, level: level, customPrompt: "Rewrite", vocabulary: item.vocabulary ?? [])
            let result = await CleanupClient(apple: { _ in item.output }).run(job, text: item.input)
            #expect(result.text == (allowed ? item.output : item.input), "\(level) \(item.input)")
            #expect(result.failure == (allowed ? nil : .rejected), "\(level) \(item.input)")
        }
    }
}
