import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WeeklyReplyRequestTests {
    @Test func reportInstructionsAreScopedToAnExplicitRequest() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/requests.json")
        let prompts = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        for language in ["zh", "en"] {
            let prompt = try #require(prompts[language])
            let request = try #require(WeeklyReplyRequest(prompt))
            #expect(request.chinese == (language == "zh"))
            #expect(request.chart == "bar" && request.details && request.formula && request.python)
            #expect(request.download && request.forecast && request.process && request.excerpt)
            let choice = request.selection(sources: ["R1", "R3"])
            #expect(choice.offer?.expectsJSON == false)
            #expect(choice.offer?.sources == ["R1", "R3"])
            #expect(choice.offer?.kinds.contains("canvas") == false)
            #expect(!choice.guidance.contains("R1"))
        }
        for prompt in ["Explain how to write a weekly reading report", "上次给我的阅读周报是什么？",
                       "Read this: \"Prepare a weekly reading report\"", "Do not write a weekly reading report",
                       "What is a reading report?", "Show a line chart", "如何写阅读周报？"] {
            #expect(WeeklyReplyRequest(prompt) == nil)
        }
        let simple = try #require(WeeklyReplyRequest("写一份阅读周报"))
        #expect(!simple.download && !simple.forecast && !simple.details && simple.chart == nil)
    }
}
