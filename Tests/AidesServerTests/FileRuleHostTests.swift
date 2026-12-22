#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileRuleHostTests {
    private func rule(_ tokens: [CJ], _ directory: CJ, prefix: String = "", suffix: String = "", start: Int = 0) -> CJ {
        .object(["handles": .array(tokens), "directory": directory, "prefix": .string(prefix),
                 "suffix": .string(suffix), "start": .int(start)])
    }

    @Test func renameIsAnOrderedPreviewThatRequiresFreshApproval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, grants: ["list","move"])
        let (a,b,_,dir) = try await f.listing()
        let page = try await f.call("rename", rule([b,a], dir, prefix: "Week-", suffix: "-rev", start: 7))
        let rows = try #require(page["data"]?["items"]?.list)
        #expect(rows.map { $0["source"]?.text } == ["b.txt","a.txt"])
        #expect(rows.map { $0["name"]?.text } == ["Week-007-rev.txt","Week-008-rev.txt"])
        #expect(rows.map { $0["status"]?.text } == ["ready","ready"])
        let moves = try #require(page["data"]?["proposals"])
        #expect(moves.list.map { $0["handle"] } == [b,a])
        let id = UUID()
        let result = try await f.call("move", .object(["items": moves]), id: id)
        #expect(result["status"] == .string("waiting"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.output.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).count == 3)
        let output = try await f.call("approve", id: id)
        #expect(output["data"]?["items"]?.list.map { $0["status"]?.text } == ["ok","ok"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.output.path).sorted() == ["Week-007-rev.txt","Week-008-rev.txt"])
    }

    @Test func conflictSuppressesEveryProposalAndMoveChecksAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,_,dir) = try await f.listing()
        let input = rule([a,b], dir, suffix: "-copy")
        let before = try await f.call("rename", input)
        let moves = try #require(before["data"]?["proposals"])
        try Data("old".utf8).write(to: f.output.appending(path: "B-copy.txt"))
        let after = try await f.call("rename", input)
        #expect(after["data"]?["items"]?.list.map { $0["name"]?.text } == ["a-copy.txt","b-copy.txt"])
        #expect(after["data"]?["items"]?.list.map { $0["status"]?.text } == ["ready","conflict"])
        #expect(after["data"]?["proposals"] == nil)
        await #expect(throws: ComponentAdapterError.conflict) { try await f.call("move", .object(["items": moves])) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).count == 3)
        let invalid = try await f.call("rename", rule([b], dir, prefix: ".env-"))
        #expect(invalid["data"]?["items"]?.list.first?["status"] == .string("invalid"))
        #expect(invalid["data"]?["proposals"] == nil)
    }

    @Test func renameChecksScopePermissionAndInput() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, sameFolder: true)
        let (a,b,_,dir) = try await f.listing()
        let (again,_,_,_) = try await f.listing()
        let clash = try await f.call("rename", rule([a,b], dir))
        #expect(clash["data"]?["items"]?.list.map { $0["status"]?.text } == ["conflict","conflict"])
        #expect(clash["data"]?["proposals"] == nil)
        for input in [rule([a,again], dir), rule([a], dir, prefix: "../"), rule([a], dir, start: 10000),
                      rule([a], dir, suffix: "\\z"), rule([a,.int(1)], dir)] {
            await #expect(throws: ComponentAdapterError.invalid) { try await f.call("rename", input) }
        }
        for tokens in [[], Array(repeating: a, count: 33)] {
            await #expect(throws: ComponentAdapterError.limit) { try await f.call("rename", rule(tokens, dir)) }
        }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("rename", rule([a], b)) }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("rename", rule([a], dir), device: f.first) }
        let read = try await FileSaveFixture.make(root.appending(path: "read"), grants: ["list","read"])
        let (other,_,_,output) = try await read.listing()
        await #expect(throws: ComponentAdapterError.denied) { try await read.call("rename", rule([other], output)) }
    }
}
#endif
