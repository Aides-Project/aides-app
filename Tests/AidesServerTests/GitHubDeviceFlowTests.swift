#if DEBUG
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct GitHubDeviceFlowTests {
    typealias Flow = GitHubDeviceFlow
    typealias Failure = Flow.Failure

    private struct Peer: Sendable {
        let root: URL
        let transport: ServiceTransport
        var sent: Int { (try? Data(contentsOf: root.appending(path:"calls")).count) ?? 0 }

        func begin(_ scenario: String) async throws -> Flow {
            try await Flow.begin(clientID: "Iv1." + scenario, transport: transport, check: {})
        }

        func renew(_ scenario: String, beforeWrite: @escaping @Sendable () async throws -> Void = {}) async throws -> Flow.Tokens {
            try await Flow.refresh(clientID: "Iv1." + scenario, previous: "ghr_first", transport: transport,
                                   beforeWrite: beforeWrite, check: {})
        }
    }

    private func withPeer(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/github_device.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        try await body(Peer(root: root, transport: .init(loopbackTestAnchor: anchor, port: port)))
    }

    @Test func deviceGrantBacksOffAndCanBeRedeemedOnlyOnce() async throws {
        try await withPeer { peer in
            let flow = try await peer.begin("throttle")
            defer { flow.close() }
            #expect(!flow.userCode.isEmpty)
            #expect(Mirror(reflecting: flow).children.isEmpty)
            #expect(try await flow.poll(check: {}) == nil)
            #expect(peer.sent == 0)
            try await Task.sleep(for: .milliseconds(1050))
            try await withThrowingTaskGroup(of: Bool.self) { requests in
                for _ in 0..<12 {
                    requests.addTask { try await flow.poll(check: {}) == nil }
                }
                for try await pending in requests { #expect(pending) }
            }
            #expect(peer.sent == 1)
            try await Task.sleep(for: .milliseconds(1050))
            #expect(try await flow.poll(check: {}) == nil)
            try await Task.sleep(for: .milliseconds(2100))
            #expect(try await flow.poll(check: {}) == nil)
            #expect(peer.sent == 2)
            try await Task.sleep(for: .seconds(4))
            let tokens = try #require(try await flow.poll(check: {}))
            #expect(peer.sent == 3)
            #expect(tokens.refreshExpiresAt - tokens.expiresAt == 15_897_600 - 28_800)
            #expect(Mirror(reflecting: tokens).children.isEmpty)
            #expect(String(reflecting: tokens) == "GitHubDeviceFlow.Tokens(redacted)")
            #expect(flow.userCode.isEmpty)
            try flow.checkActive()
            await #expect(throws: Failure.denied) { try await flow.poll(check: {}) }
            #expect(peer.sent == 3)
            flow.close()
            #expect(throws: Failure.denied) { try flow.checkActive() }
        }
    }

    @Test func rejectsMalformedOffersAndUntrustedDestinations() async throws {
        try await withPeer { peer in
            for scenario in ["link", "device", "user", "negative", "long", "media", "duplicate", "fraction"] {
                await #expect(throws: Failure.invalid) { try await peer.begin(scenario) }
            }
            let implicit = try await peer.begin("default")
            #expect(try await implicit.poll(check: {}) == nil)
            implicit.close()
            await #expect(throws: Failure.rateLimited) { try await peer.begin("secondary") }
            await #expect(throws: Failure.disabled) { try await peer.begin("disabled") }
            await #expect(throws: Failure.rateLimited) { try await peer.begin("limit") }
            await #expect(throws: Failure.unavailable) { try await peer.begin("redirect") }
            #expect(peer.sent == 0)
        }
    }

    @Test func cancelsExpiredDeniedAndLateGrants() async throws {
        try await withPeer { peer in
            let cancelled = try await peer.begin("cancelled")
            let local = try await peer.begin("short")
            let denied = try await peer.begin("deny")
            let expired = try await peer.begin("expired")
            let late = try await peer.begin("late")
            let revoked = try await peer.begin("revoked")
            let interrupted = try await peer.begin("interrupted")
            cancelled.close()
            try await Task.sleep(for: .milliseconds(1050))
            await #expect(throws: Failure.denied) { try await cancelled.poll(check: {}) }
            await #expect(throws: Failure.expired) { try await local.poll(check: {}) }
            await #expect(throws: ComponentAdapterError.denied) {
                try await revoked.poll { throw ComponentAdapterError.denied }
            }
            #expect(peer.sent == 0)
            await #expect(throws: Failure.denied) { try await denied.poll(check: {}) }
            await #expect(throws: Failure.expired) { try await expired.poll(check: {}) }
            let response = Task { try await late.poll(check: {}) }
            for _ in 0..<100 where peer.sent < 3 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(peer.sent == 3)
            late.close()
            await #expect(throws: Failure.denied) { try await response.value }
            await #expect(throws: CancellationError.self) {
                try await interrupted.poll { throw CancellationError() }
            }
            for flow in [cancelled, local, revoked, denied, expired, late, interrupted] {
                #expect(flow.userCode.isEmpty)
            }
            #expect(peer.sent == 3)
        }
    }

    @Test func refreshIsClaimedOnceAndValidatesBothNewTokens() async throws {
        try await withPeer { peer in
            let claims = Mutex(0)
            let tokens = try await peer.renew("valid") { claims.withLock { $0 += 1 } }
            #expect(tokens.refreshExpiresAt - tokens.expiresAt == 99_000 - 700)
            #expect(claims.withLock { $0 } == 1)
            await #expect(throws: ComponentAdapterError.conflict) {
                try await peer.renew("unclaimed") { throw ComponentAdapterError.conflict }
            }
            #expect(peer.sent == 1)
            for scenario in ["replay", "old"] {
                await #expect(throws: Failure.denied) { try await peer.renew(scenario) }
            }
            for scenario in ["empty", "scope", "pat", "long", "hybrid"] {
                await #expect(throws: Failure.invalid) { try await peer.renew(scenario) }
            }
            #expect(peer.sent == 8)
        }
    }
}
#endif
