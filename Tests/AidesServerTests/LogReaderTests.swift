import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LogReaderTests {
    struct Fixture {
        let file: URL
        let scope: HostFileScope
        let grant: ComponentFileGrant
        let reader: LogReader
        let handle: CJ

        init(_ root: URL, _ bytes: Data, directory: Bool = false) throws {
            try LocalImport.makeDirectory(root)
            let device = UUID()
            scope = HostFileScope(workspace: UUID(), installation: "sample", package: "1", area: UUID(),
                epoch: UUID(), binding: UUID(), generation: UUID(), version: 1, device: device, target: device,
                resource: "source", caller: "view")
            file = root.appending(path: "test.log")
            try bytes.write(to: file)
            grant = ComponentFileGrant(pin: try .choose(directory ? root : file, directory: directory),
                actions: directory ? ["list","read"] : ["read"], resource: "source", installation: "sample",
                area: scope.area, entry: "files", binding: scope.binding)
            reader = try LogReader(scope: scope, grant: grant)
            handle = try #require(reader.list(.object([:]))["items"]?.list.first?["handle"])
        }

        func read(_ cursor: CJ? = nil, mode: String = "first", limit: Int = 50) throws -> CJ {
            var args: [String:CJ] = ["mode": .string(cursor == nil ? mode : "next"), "handle": handle, "limit": .int(limit)]
            args["cursor"] = cursor
            return try reader.page(.object(args))
        }

        func append(_ text: String) throws {
            let fd = try FileHandle(forWritingTo: file)
            defer { try? fd.close() }
            try fd.seekToEnd()
            try fd.write(contentsOf: Data(text.utf8))
        }
    }

    @Test func largeFilePausesAndFollowsAcrossAppendsWithoutOverlapping() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = Data(String(repeating: "INFO seed\n", count: 200_000).utf8)
        let f = try Fixture(root, seed)
        let first = try f.read(mode: "tail", limit: 3)
        #expect(first["items"]?.list.count == 3)
        var cursor = try #require(first["cursor"])
        for i in 0..<20 {
            try f.append("ERROR failure \(i)\nINFO token=pri")
            let page = try f.read(cursor, limit: 3)
            #expect(page["items"]?.list.first?["message"] == .string("failure \(i)"))
            #expect(page["items"]?.list.count == 1 && page["partial"] == .bool(true))
            let waiting = try f.read(page["cursor"], limit: 3)
            #expect(waiting["items"]?.list.isEmpty == true)
            try f.append("vate\n")
            let resumed = try f.read(waiting["cursor"], limit: 3)
            #expect(resumed["items"]?.list.first?["message"] == .string("[redacted]"))
            #expect(resumed["items"]?.list.count == 1 && resumed["partial"] == .bool(false))
            cursor = try #require(resumed["cursor"])
        }
        let snapshot = try f.reader.summary(.object(["window": .int(10)]))
        #expect(snapshot["items"]?.list.first?["errors"] == .int(5))
        #expect(snapshot["items"]?.list.first?.objectValue?.count == 2)
        #expect(throws: ComponentAdapterError.denied) { try f.read(cursor, limit: 4) }
        #expect(throws: ComponentAdapterError.denied) { try f.read(.string("fake")) }
    }

    @Test func incompleteSensitiveValuesNeverReceiveReferencesOnFollow() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root,Data("INFO token=\n".utf8))
        let first = try f.read()
        try f.append("tiny")
        let partial = try f.read(first["cursor"])
        #expect(partial["partial"] == .bool(true) && partial["items"]?.list.isEmpty == true)
        try f.append("Value\nINFO monkey\n")
        let page = try f.read(partial["cursor"])
        let rows = try #require(page["items"]?.list)
        #expect(rows.first?["reference"] == .string("") && rows.first?["message"] == .string("[redacted]"))
        let ref = try #require(rows.last?["reference"])
        #expect(try f.reader.excerpt(.object(["reference":ref]))["message"] == .string("monkey"))
        try f.append("INFO next\n")
        #expect(throws: ComponentAdapterError.conflict) { try f.reader.excerpt(.object(["reference":ref])) }
    }

    @Test func growingLogCanBeFollowedUnderConcurrentAppend() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root, Data("INFO start\n".utf8))
        var cursor = try #require(f.read(mode: "tail")["cursor"])
        async let appending: Void = {
            for index in 0..<32 {
                try f.append("ERROR tick \(index)\n")
                try await Task.sleep(for: .milliseconds(4))
            }
        }()
        var lines = [String]()
        for _ in 0..<60 {
            let page = try f.read(cursor)
            lines += page["items"]?.list.compactMap { $0["message"]?.stringValue } ?? []
            cursor = try #require(page["cursor"])
            try await Task.sleep(for: .milliseconds(2))
        }
        try await appending
        let last = try f.read(cursor)
        lines += last["items"]?.list.compactMap { $0["message"]?.stringValue } ?? []
        #expect(lines == (0..<32).map { "tick \($0)" })
    }

    @Test func revocationSelectionAndExactVersion() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root, Data("INFO first\nERROR failed to build\nINFO token=example\n".utf8))
        let first = try f.read(limit: 1)
        #expect(first["more"] == .bool(true))
        let page = try f.read(first["cursor"], limit: 1)
        let token = try #require(page["items"]?.list.first?["reference"])
        let third = try f.read(page["cursor"], limit: 1)
        #expect(third["items"]?.list.first?["reference"] == .string(""))
        var scope = f.scope
        scope.caller = "agent"
        let reader = try LogReader(scope: scope, grant: f.grant)
        let args = CJ.object(["reference": token])
        #expect(try reader.excerpt(args) == .object(["line": .int(2), "message": .string("failed to build")]))
        #expect(throws: ComponentAdapterError.denied) { try reader.excerpt(.object(["reference": f.handle])) }
        #expect(throws: ComponentAdapterError.invalid) { try reader.excerpt(.object(["reference": token, "path": .string("/")])) }
        scope.epoch = UUID()
        #expect(throws: ComponentAdapterError.denied) { try LogReader(scope: scope, grant: f.grant).excerpt(args) }
        scope = f.scope
        scope.generation = UUID()
        #expect(throws: ComponentAdapterError.denied) { try LogReader(scope: scope, grant: f.grant).excerpt(args) }
        scope = f.scope
        scope.device = UUID()
        let peer = try LogReader(scope: scope, grant: f.grant)
        #expect(throws: ComponentAdapterError.denied) { try peer.excerpt(args) }
        #expect(throws: ComponentAdapterError.denied) { try peer.page(.object(["handle": f.handle])) }
        #expect(try peer.list(.object([:]))["items"]?.list.count == 1)
        try f.append("INFO new\n")
        #expect(throws: ComponentAdapterError.conflict) { try reader.excerpt(args) }
    }

    @Test func truncateRotateAndLinksStopAtThePinnedLeaf() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let f = try Fixture(root.appending(path: "folder"), Data("INFO old\n".utf8), directory: true)
        #expect(throws: ComponentAdapterError.denied) { try f.reader.summary(.object([:])) }
        let cursor = try #require(f.read()["cursor"])
        let fd = try FileHandle(forWritingTo: f.file)
        try fd.truncate(atOffset: 0)
        #expect(try f.read(cursor)["status"] == .string("truncated"))
        try fd.write(contentsOf: Data("ERROR new and longer text\n".utf8))
        try fd.close()
        #expect(try f.read(cursor)["status"] == .string("truncated"))
        let outside = root.appending(path: "outside")
        try Data("ERROR outside\n".utf8).write(to: outside)
        try fm.moveItem(at: f.file, to: root.appending(path: "old.log"))
        try Data("ERROR replacement\n".utf8).write(to: f.file)
        #expect(try f.read(cursor)["status"] == .string("rotated"))
        #expect(try f.read()["items"] == .array([]))
        try fm.removeItem(at: f.file)
        try fm.createSymbolicLink(at: f.file, withDestinationURL: outside)
        #expect(throws: ComponentAdapterError.conflict) { try f.read(cursor) }
        #expect(try f.reader.list(.object([:]))["items"] == .array([]))
        try fm.removeItem(at: f.file)
        try fm.linkItem(at: outside, to: f.file)
        #expect(throws: ComponentAdapterError.conflict) { try f.read(cursor) }
    }
}
