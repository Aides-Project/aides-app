@testable import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct MaterialChannelTests {
    // A text preview can contain file metadata or a transcript. The
    // wire input may only contain images that were explicitly attached.
    @Test func visualScopeFollowsSelectedBytes() throws {
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/covers.json")
        let samples = try JSONDecoder().decode([[String:String]].self, from: Data(contentsOf: fixture))
        let original = try #require(Data(base64Encoded: samples.first?["png"] ?? ""))
        let encoded = try ChatImageSnapshot.make(from: original)
        func plan(_ files: [ChatFileAttachment], _ text: String) throws -> ContextPlan {
            try ChatFileAttachment.validate(files)
            let input = ModelContext(applicationInstructions: "Rules", preference: nil,
                currentMessage: .init(role: .user, text: text), attachments: files)
                .including([], localOnly: true, removalOrder: [])
            var trace = ContextTrace()
            trace.attachmentLabels = files.map { $0.reviewTitle(in: files) }
            return ContextPlan(purpose: .reply, input: input, trace: trace)
        }
        var material = MaterialDraft()
        material.coverage = ["Text only. Colour and geometry not verified."]
        material.text = ["Sign reads ALPINE"]
        let text = try material.finish(name: "blue.jpg", bytes: original)
        let question = "What is the background color?"
        let ocr = try plan(text.files, question)
        #expect(ocr.input.images.isEmpty)
        #expect(!ocr.prefersDirectLocalResponse)
        let words = try plan(text.files, "Transcribe the visible text.")
        #expect(words.input.images.isEmpty)
        #expect(!words.prefersDirectLocalResponse)
        material.images = [("region",encoded)]
        material.coverage = ["Only the matching separate image contains pixels."]
        let both = try material.finish(name: "blue.jpg", bytes: original)
        let picture = try plan(both.files, question)
        #expect(picture.input.images == [encoded])
        #expect(!picture.prefersDirectLocalResponse)
        let stripped = try plan(Array(both.files.prefix(1)),question)
        #expect(stripped.input.images.isEmpty)
        let captions = try plan([.init(name:"movie.srt", text:"The background color is red.")],question)
        #expect(captions.input.images.isEmpty)
        #expect(!captions.prefersDirectLocalResponse)
    }
}
