import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct IWorkAtomicTests {
    @Test func newDocumentOnlyCannotAcquireSources() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(.init(document: nil, image: nil, folder: sample.root),
            request: sample.selection(["create", "inspect", "image"]), target: .pages, access: access)
        let name = "Created.pages"
        let data = try IWorkSample.archive()
        let call = sample.invoke("create", record, name: name)
        try await IWorkFiles.run(call, target: .pages, access: access, source: false, name: name) { stage in
            #expect(stage.document == nil && stage.image == nil)
            let pins = try AutomationFiles(stage.files, target: .pages)
            let url = try #require(stage.output)
            try data.write(to: url, options: .withoutOverwriting)
            _ = try pins.savedCopy(url, target: .pages)
            _ = try await stage.publish()
        }
        #expect(try Data(contentsOf: sample.root.appending(path: name)) == data)
        let read = sample.invoke("inspect", record)
        await #expect(throws: AppleFailure.unauthorized) {
            try await IWorkFiles.run(read, target: .pages, access: access, source: true) { _ in Issue.record("new only") }
        }
    }

    @Test func outputFolderChangedDuringRoundTripCannotCommit() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let choice = IWorkChoice(document: nil, image: nil, folder: sample.root)
        let record = try await IWorkBookmark.create(choice, request: sample.selection(["create"]),
                                                    target: .pages, access: access)
        let scratch = try IWorkScratch()
        let name = "Draft.pages"
        let stage = try IWorkStage(sample.invoke("create", record, name: name), target: .pages, name: name,
                                   choice: choice, record: record, scratch: scratch, validate: {})
        defer { scratch.cleanup(target: .pages, preserve: false, output: stage.output) }
        let pins = try AutomationFiles(stage.files, target: .pages)
        let output = try #require(stage.output)
        try IWorkSample.archive().write(to: output, options: .withoutOverwriting)
        _ = try pins.savedCopy(output, target: .pages)
        let sibling = sample.root.appending(path: "independent.txt")
        try Data("unrelated".utf8).write(to: sibling)
        await #expect(throws: AppleFailure.conflict) { try await stage.publish() }
        #expect(try Data(contentsOf: sibling) == Data("unrelated".utf8))
        #expect(!FileManager.default.fileExists(atPath: sample.root.appending(path: name).path))
    }

    @Test func replacingScratchDirectoryDoesNotTouchNewOccupant() throws {
        let scratch = try IWorkScratch()
        let old = scratch.root.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.moveItem(at: scratch.root, to: old)
        defer { try? FileManager.default.removeItem(at: old) }
        try FileManager.default.createDirectory(at: scratch.root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let occupant = scratch.file("Input.pages")
        try Data("not ours".utf8).write(to: occupant)
        #expect(throws: AppleFailure.conflict) { try scratch.check() }
        scratch.cleanup(target: .pages, preserve: false, output: nil)
        #expect(try Data(contentsOf: occupant) == Data("not ours".utf8))
    }
}
