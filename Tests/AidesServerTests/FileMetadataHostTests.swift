#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileMetadataHostTests {
    @Test func manualScopeOnlyShowsHardLinkNamesAndLabels() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, grants: ["list"])
        let outside = root.appending(path: "outside")
        try Data("secret outside".utf8).write(to: outside)
        for leaf in ["h1","h2",".env","auth.json"] {
            try fm.linkItem(at: outside, to: f.folder.appending(path: leaf))
        }
        try fm.createSymbolicLink(at: f.folder.appending(path: "alias"), withDestinationURL: outside)
        _ = try await f.listing()
        for index in 0...1 {
            let page = try await f.call("scope", .object(["offset": .int(index), "limit": .int(1)]))
            let row = CJ.object(["name": .string("h" + String(index + 1)), "status": .string("hardLink")])
            #expect(page["data"] == .object(["host": .string("Test Mac"), "source": .string("folder"),
                "output": .string("output"), "items": .array([row]), "offset": .int(index + 1), "more": .bool(index == 0)]))
        }
        let input = CJ.object(["summaryOnly": .bool(true), "limit": .int(1)])
        let summary = try await f.call("scope", input)
        #expect(summary["data"] == .object(["items": .array([.object([
            "host": .string("Test Mac"), "source": .string("folder"), "output": .string("output"),
            "offset": .int(1), "more": .bool(true)
        ])])]))
        await #expect(throws: ComponentAdapterError.invalid) {
            try await f.call("scope", .object(["summaryOnly": .string("true")]))
        }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("scope", input, automatic: true) }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("scope", automatic: true) }
        await #expect(throws: ComponentAdapterError.invalid) { try await f.call("scope", .object(["path": .string("outside")])) }
        await #expect(throws: ComponentAdapterError.limit) { try await f.call("scope", .object(["limit": .int(201)])) }
        try fm.moveItem(at: f.folder, to: root.appending(path: "prior"))
        try LocalImport.makeDirectory(f.folder)
        await #expect(throws: ComponentAdapterError.conflict) { try await f.call("scope") }
    }

    @Test func pinnedIsOneSelectedLeafAndNeverFollowsReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, widget: true, single: true, grants: ["list"])
        let page = try await f.call("pinned")
        #expect(page["data"] == .object(["items": .array([.object(["name": .string("a.txt"), "size": .int(3),
                                                                 "mediaType": .string("text/plain")])])]))
        await #expect(throws: ComponentAdapterError.invalid) { try await f.call("pinned", .object(["limit": .int(1)])) }
        try Data("new".utf8).write(to: f.folder.appending(path: "a.txt"), options: .atomic)
        await #expect(throws: ComponentAdapterError.conflict) { try await f.call("pinned") }
    }

    @Test func metadataChecksGrantAndCaller() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let widget = try await FileSaveFixture.make(root.appending(path: "widget"), widget: true, grants: ["list"])
        try FileManager.default.removeItem(at: widget.folder.appending(path: "b.txt"))
        try FileManager.default.removeItem(at: widget.folder.appending(path: "c.txt"))
        await #expect(throws: ComponentAdapterError.denied) { try await widget.call("pinned") }
        let view = try await FileSaveFixture.make(root.appending(path: "view"), single: true, grants: ["list"])
        await #expect(throws: ComponentAdapterError.denied) { try await view.call("pinned") }
        await #expect(throws: ComponentAdapterError.denied) { try await view.call("scope") }
        let noList = try await FileSaveFixture.make(root.appending(path: "noList"), grants: ["read"])
        await #expect(throws: ComponentAdapterError.denied) { try await noList.call("scope") }
        let read = try await FileSaveFixture.make(root.appending(path: "read"), widget: true, single: true, grants: ["read"])
        await #expect(throws: ComponentAdapterError.denied) { try await read.call("pinned") }
    }
}
#endif
