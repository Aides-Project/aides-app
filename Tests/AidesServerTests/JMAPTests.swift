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
}
#endif
