import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WeeklyReplyRequestTests {
    @Test func reportInstructionsAreScopedToAnExplicitRequest() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/requests.json")
        let prompts = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        for question in [try #require(prompts["zh"]), try #require(prompts["en"]), "Explain a reading report"] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let csv = try String(contentsOf: file.deletingLastPathComponent().appending(path:"week.csv"), encoding: .utf8)
            var f = try await MixedReplySourceTests.Fixture(root, question: question, csv: csv)
            let reply = try f.complete("Unchanged provider answer.")
            #expect(reply.text == "Unchanged provider answer.")
            #expect(f.state.artifacts.isEmpty)
            #expect(reply.presentation?.blocks.filter { $0.kind == "citation" }.count == 2)
        }
    }
}
