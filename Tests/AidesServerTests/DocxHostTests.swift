#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class DocxTestBundle {}
private let directory = Bundle(for: DocxTestBundle.self).bundleURL.deletingLastPathComponent()
private let installed = FileManager.default.isExecutableFile(atPath: directory.appending(path: "AidesOffice").path)

struct DocxHostTests {
    @Test(.enabled(if: installed)) func createEditAndReopenInsideSandbox() async throws {
        let handle = ComponentJSON.string(String(repeating: "a", count: 64))
        let pixel = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC"))
        let create = try FormatInvocation(profile: "docx", action: "transform", input: .object([
            "attachments": .array([handle]), "name": .string("report.docx"),
            "params": .object(["blocks": .array([
                .object(["type": .string("paragraph"), "text": .string("Day 1"), "style": .string("Heading1")]),
                .object(["type": .string("image"), "attachment": .number(0), "description": .string("Blue")])
            ])])
        ]))
        let source = try await create.run([pixel], directory: directory, check: {})
        #expect(source.result["images"]?.arrayValue?.first?["description"] == .string("Blue"))
        let version = try #require(source.result["version"])
        let update = try FormatInvocation(profile: "docx", action: "transform", input: .object([
            "handle": handle, "name": .string("edited.docx"),
            "params": .object(["version": version, "edits": .array([
                .object(["type": .string("replace"), "anchor": .string("p0"),
                         "find": .string("Day 1"), "text": .string("第二天")])
            ])])
        ]))
        let saved = try await update.run([source.bytes], directory: directory, check: {})
        let read = try FormatInvocation(profile: "docx", action: "inspect", input: .object([
            "handle": handle, "params": .object(["structure": .bool(true)])
        ]))
        let view = try await read.run([saved.bytes], directory: directory, check: {})
        #expect(view.result == saved.result)
        #expect(view.result["paragraphs"]?.arrayValue?.first?["text"] == .string("第二天"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await update.run([saved.bytes], directory: directory, check: {})
        }
    }
}
#endif
