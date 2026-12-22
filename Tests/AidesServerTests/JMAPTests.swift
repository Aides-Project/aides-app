#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct JMAPTests {
    private struct Peer {
        let root: URL
        let transport: ServiceTransport

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }

        var posts: Int {
            let text = try? String(contentsOf: root.appending(path: "hits"), encoding: .utf8)
            return text?.split(separator: "\n").filter { $0.hasPrefix("POST ") }.count ?? 0
        }
    }

    private func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/jmap.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.scenario("normal")
        try await body(peer)
    }

    @Test func discovery() async throws {
        try await loopback { peer in
            let subject = try await JMAPClient.verify(access: "fixture", transport: peer.transport, submission: true)
            #expect(subject == "A")
            await #expect(throws: ComponentAdapterError.denied) {
                try await JMAPClient.fixture(subject: "B", action: "read", scopes: ["mail.list"], transport: peer.transport)
            }
            for scenario in ["endpoint", "upload", "download", "shared", "scope", "submission"] {
                try peer.scenario(scenario)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await JMAPClient.verify(access: "fixture", transport: peer.transport, submission: true)
                }
            }
            #expect(peer.posts == 0)
        }
    }

    @Test func readAndReferences() async throws {
        try await loopback { peer in
            let reader = try await JMAPClient.fixture(subject: "A", action: "read", scopes: ["mail.list"],
                                                      transport: peer.transport)
            let folders = try await reader.get(.mailbox, ids: nil, properties: ["id"])
            #expect(folders["list"] == .array([.object(["id": .string("m")])]))
            let pair = try await reader.queryAndGet(filter: ["inMailbox":.string("mail"), "notKeyword":.string("$seen")],
                                                     position: 2, limit: 50, properties: ["id","subject"])
            #expect(pair.0["queryState"] == .string("Q"))
            #expect(pair.1["list"] == .array([.object(["id":.string("m"),"subject":.string("Demo")])]))
            for mode in ["account","tag","extra","id"] {
                try peer.scenario(mode)
                await #expect(throws: ComponentAdapterError.invalid) {
                    try await reader.queryAndGet(filter: [:], position: 0, limit: 1, properties: ["id"])
                }
            }
            let count = peer.posts
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.get(.email, ids: ["m"], properties: ["id","bodyValues"], bodyBytes: 128)
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.get(.identity, ids: nil, properties: ["id"])
            }
            for key in ["accountId","#ids","methodCalls","onSuccessDestroyEmail"] {
                await #expect(throws: ComponentAdapterError.denied) {
                    try await reader.query(filter: [key:.string("B")], position: 0, limit: 1)
                }
            }
            #expect(peer.posts == count)
        }
    }

    @Test func changes() async throws {
        try await loopback { peer in
            let reader = try await JMAPClient.fixture(subject: "A", action: "refresh",
                scopes: ["mail.sync","mail.list"], transport: peer.transport)
            for kind in [JMAPKind.mailbox, .email, .thread] {
                let result = try await reader.changePages(kind, since: "S")
                #expect(result.map { $0["newState"] } == [.string("T"), .string("U")])
            }
            try peer.scenario("expired")
            await #expect(throws: JMAPError.cannotCalculateChanges) {
                try await reader.changes(.email, since: "S")
            }
            try peer.scenario("loop")
            await #expect(throws: ServiceTransportError.pagination) {
                try await reader.changePages(.thread, since: "S")
            }
        }
    }
}
#endif
