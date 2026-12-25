#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubAppAPITests {
    typealias Peer = AccountProbeTests.Peer

    func isolated(_ run: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/github_app.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: .init(loopbackTestAnchor: anchor, port: port))
        try peer.mode("ok")
        try await run(peer)
        #expect(!peer.events.contains("invalid"))
    }

    @Test func authenticatedChoicesIncludeOnlyMatchingInstallationsAcrossPages() async throws {
        try await isolated { peer in
            let api = GitHubAppAPI(access: "ghu_fixture-secret", transport: peer.transport, check: {})
            try peer.mode("pages")
            let choices = try await api.choices(appID: 518, subject: "17")
            #expect(choices.user == .init(id: 17, login: "fixture"))
            #expect(choices.repositories.count == 101)
            let first = try #require(choices.repositories.first)
            #expect(first == selection)
            #expect(peer.events.count == 5)
            #expect(try await api.verify(first, appID: 518, subject: "17", requiring: ["pulls.write"]) == first)
            #expect(try CJ.encoding(first)["scopes"] == .array([.string("checks.read"), .string("pulls.read"), .string("pulls.write")]))
            try peer.mode("public")
            #expect(try await api.repositories(appID: 518, subject: "17") == [first])
        }
    }

    var selection: GitHubAppRepository {
        .init(userID: 17, appID: 518, installationID: 81, ownerID: 24, repositoryID: 45,
              owner: "org", repo: "demo", scopes: ["pulls.read", "pulls.write", "checks.read"])
    }

    @Test func revalidateIdentityAndMembershipOnEveryUse() async throws {
        try await isolated { peer in
            let api = GitHubAppAPI(access: "ghu_fixture-secret", transport: peer.transport, check: {})
            for mode in ["other-user", "id-zero", "id-text", "id-large", "revoked", "uninstalled", "other-app",
                         "suspended", "missing-suspension", "bad-target", "other-installation", "unselected",
                         "denied", "rename", "reused"] {
                try peer.mode(mode)
                await #expect(throws: ComponentAdapterError.denied, Comment(rawValue: mode)) {
                    try await api.verify(selection, appID: 518, subject: "17", requiring: ["pulls.read"])
                }
            }
            for mode in ["transfer", "partial", "drift", "duplicate", "unsafe"] {
                try peer.mode(mode)
                await #expect(throws: ComponentAdapterError.conflict, Comment(rawValue: mode)) {
                    try await api.verify(selection, appID: 518, subject: "17", requiring: ["pulls.read"])
                }
            }
            #expect(!peer.events.contains { $0.contains("/82/") })
        }
    }

    @Test func reducedScopesDoNotBlockIndependentReads() async throws {
        try await isolated { peer in
            let api = GitHubAppAPI(access: "ghu_fixture-secret", transport: peer.transport, check: {})
            for mode in ["read-only", "lost-write", "archived", "no-checks", "disabled", "lost-read"] {
                try peer.mode(mode)
                let scope = mode == "no-checks" ? "checks.read" : "pulls.write"
                await #expect(throws: GitHubAppAPI.Failure.permission) {
                    try await api.verify(selection, appID: 518, subject: "17", requiring: [scope])
                }
                if !["lost-read", "disabled"].contains(mode) {
                    let row = try await api.verify(selection, appID: 518, subject: "17", requiring: ["pulls.read"])
                    #expect(!row.scopes.contains(scope))
                }
            }
        }
    }

    @Test func failuresAndLocalRevocationStopTheWalk() async throws {
        try await isolated { peer in
            let api = GitHubAppAPI(access: "ghu_fixture-secret", transport: peer.transport, check: {})
            for (mode, error) in [("limited", ComponentAdapterError.limit), ("too-many", .limit),
                                  ("busy", .unavailable), ("duplicate-id", .invalid)] {
                try peer.mode(mode)
                await #expect(throws: error) { try await api.repositories(appID: 518, subject: "17") }
            }
            try peer.mode("redirect")
            await #expect(throws: ServiceTransportError.redirect) { try await api.user() }
            try peer.mode("ok")
            let count = peer.events.count
            let abort = GitHubAppAPI(access: "ghu_fixture-secret", transport: peer.transport) {
                if peer.events.count > count { throw ComponentAdapterError.denied }
            }
            await #expect(throws: ComponentAdapterError.denied) { try await abort.repositories(appID: 518, subject: "17") }
            #expect(peer.events.count == count + 1)
        }
    }
}
#endif
