#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileDuplicateHostTests {
    @Test func verifiesGroupsAcrossChunkBoundariesAndSkipsUniqueOrLimitedSizes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, grants: ["list","read"])
        let body = Data(repeating: 0x61, count: (256 << 10) + 1)
        for name in ["d","e","f"] {
            try body.write(to: f.folder.appending(path: name))
        }
        var lastByte = body
        lastByte[body.count-1] = 0x62
        try lastByte.write(to: f.folder.appending(path: "g"))
        try Data("single".utf8).write(to: f.folder.appending(path: "h"))
        for name in ["i","j"] {
            let url = f.folder.appending(path: name)
            try Data().write(to: url)
            let sparse = try FileHandle(forWritingTo: url)
            try sparse.truncate(atOffset: 129 << 20)
            try sparse.close()
        }
        for name in ["k","l"] { try Data().write(to: f.folder.appending(path: name)) }
        let list = try await f.call("list")
        let tokens = try #require(list["data"]?["items"]?.list.compactMap { $0["handle"] })
        let result = try await f.call("duplicates", .object(["handles": .array(tokens)]))
        let rows = try #require(result["data"]?["items"]?.list)
        try #require(rows.count == 12)
        #expect(rows.map { $0["status"]?.text } == ["verified","verified","different","verified","verified","verified",
                                                     "different","uniqueSize","limit","limit","verified","verified"])
        #expect(rows[0]["group"] == rows[1]["group"])
        #expect(rows[3]["group"] == rows[4]["group"] && rows[4]["group"] == rows[5]["group"])
        #expect(rows[10]["group"] == rows[11]["group"])
        #expect(Set(rows.compactMap { $0["group"]?.intValue }).count == 3)
        #expect(rows[3]["digest"] == .string(ComponentAdapterHost.digest(body)))
        #expect(rows[6]["digest"] == .string(ComponentAdapterHost.digest(lastByte)))
        #expect(rows[7...9].allSatisfy { $0["digest"] == nil })
        #expect(rows.allSatisfy { $0["handle"] == nil && $0["directory"] == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).count == 12)
    }

    @Test func requiresLiveDistinctFilesAndReadPermission() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,_,_) = try await f.listing()
        let (again,_,_,_) = try await f.listing()
        let input = CJ.object(["handles": .array([a,b])])
        await #expect(throws: ComponentAdapterError.limit) { try await f.call("duplicates", .object(["handles": .array([a])])) }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await f.call("duplicates", .object(["handles": .array([a,again])]))
        }
        // The invocation gate must reject transfer requests before a profiled read reaches the file host.
        let unexpectedTransfer = ComponentDelivery(testHostHandler: { _ in
            Issue.record("A duplicate check requesting a transfer reached the file host")
            throw ComponentAdapterError.invalid
        })
        await #expect(throws: ComponentAdapterError.invalid) {
            try await f.call("duplicates", .object(["handles": .array([a,b]), "transfer": .bool(true)]),
                             delivery: unexpectedTransfer)
        }
        // Even when no transfer is requested, the duplicates profile rejects undeclared fields.
        await #expect(throws: ComponentAdapterError.invalid) {
            try await f.call("duplicates", .object(["handles": .array([a,b]), "transfer": .bool(false)]))
        }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("duplicates", input, device: f.first) }
        try Data("new".utf8).write(to: f.folder.appending(path: "b.txt"), options: .atomic)
        await #expect(throws: ComponentAdapterError.conflict) { try await f.call("duplicates", input) }
        let noRead = try await FileSaveFixture.make(root.appending(path: "list"), grants: ["list","move"])
        let (x,y,_,_) = try await noRead.listing()
        await #expect(throws: ComponentAdapterError.denied) {
            try await noRead.call("duplicates", .object(["handles": .array([x,y])]))
        }
    }

    @Test func withheldOnLateRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,_,_) = try await f.listing()
        let revoke = ComponentDelivery(testHostHandler: { request in
            let page = try await FileHost.execute(request)
            try await request.store.update { state in state.components.settings[request.binding.id] = nil }
            return page
        })
        await #expect(throws: ComponentAdapterError.denied) {
            try await f.call("duplicates", .object(["handles": .array([a,b])]), delivery: revoke)
        }
        await #expect(throws: (any Error).self) { try await f.listing() }
    }
}
#endif
