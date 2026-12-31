import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct RemoteProjectEditBridgeTests {
    @MainActor private final class Peer {
        let fixture: RemoteProjectEditFixture
        var job: RemoteEditJob
        var calls = [RemoteEditCall]()
        var revision: UUID? = UUID()
        var onPermit: ((UUID, UUID, String) async throws -> RemoteEditReply)?
        var current: RemoteProjectEditBridge.Session? {
            revision.map { .init(scope: fixture.scope, revision: $0) }
        }

        init(_ fixture: RemoteProjectEditFixture) {
            self.fixture = fixture
            job = fixture.job()
        }

        func send(_ request: RemoteEditCall) async throws -> RemoteEditReply {
            calls.append(request)
            switch request {
            case .inventory(let workspace, let known, let available):
                #expect(workspace == fixture.workspace && known == [fixture.selection] && known == available)
                return .job(job)
            case .permit(let id, let item, let seal):
                if let onPermit { return try await onPermit(id, item, seal) }
                return .authorized(id, item, seal)
            case .deliver(let id, _): return .accepted(id)
            default: throw ServerError.invalidResponse
            }
        }

        func bridge(_ execute: @escaping RemoteProjectEditBridge.Execute) -> RemoteProjectEditBridge {
            RemoteProjectEditBridge(vault: fixture.vault(), current: { self.current }, send: send, execute: execute)
        }
    }

    @Test func scopeNeverLeavesMacAndSingleUsePermitCannotBeReplayed() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        _ = try await f.save()
        let peer = Peer(f), item = UUID(), seal = String(repeating: "a", count: 64), result = Data("[]".utf8)
        let bridge = peer.bridge { request, permit in
            #expect(request.root.root.path == f.root.path && request.target == f.target)
            let id = request.job.id
            let reply = try await permit(id, item, seal)
            #expect(reply == .authorized(id, item, seal))
            for (candidate, digest) in [(id, seal), (UUID(), seal), (id, "invalid")] {
                do {
                    _ = try await permit(candidate, item, digest)
                    Issue.record("Unexpected second authorization")
                } catch {}
            }
            return result
        }
        let worked = try await bridge.poll()
        #expect(worked)
        #expect(peer.calls == [.inventory(f.workspace, [f.selection], [f.selection]),
                               .permit(peer.job.id, item, seal), .deliver(peer.job.id, result)])
        do { _ = try await bridge.poll(); Issue.record("Replayed job") } catch {}
        #expect(peer.calls.count == 4)
        bridge.stop()
        do { _ = try await bridge.poll(); Issue.record("Stopped bridge polled") } catch {}
        #expect(peer.calls.count == 4)
    }

    @Test func noAuthorityAfterReadOnlyDowngradeMismatchedSealTimeoutOrSessionChange() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        _ = try await f.save()
        let peer = Peer(f), seal = String(repeating: "a", count: 64), result = Data("[]".utf8)
        let bridge = peer.bridge { request, permit in
            _ = try await permit(request.job.id, UUID(), seal)
            Issue.record("Stale or mismatching permit reached worker")
            return result
        }
        peer.job = f.job(access: .init(mode: .readOnly, recursive: false, exclusions: ["private"]))
        _ = try await bridge.poll()
        #expect(peer.calls.count == 2 && peer.calls.last == .deliver(peer.job.id, nil))
        peer.job = f.job()
        peer.onPermit = { id, item, _ in .authorized(id, item, String(repeating: "b", count: 64)) }
        _ = try await bridge.poll()
        #expect(peer.calls.last == .deliver(peer.job.id, nil))
        peer.job = f.job()
        peer.onPermit = { id, item, digest in
            try await Task.sleep(for: .milliseconds(2050))
            return .authorized(id, item, digest)
        }
        _ = try await bridge.poll()
        #expect(peer.calls.last == .deliver(peer.job.id, nil))
        peer.job = f.job()
        peer.onPermit = { [weak peer] id, item, digest in
            peer?.revision = UUID()
            return .authorized(id, item, digest)
        }
        let count = peer.calls.count
        do { _ = try await bridge.poll(); Issue.record("Lost session returned a result") } catch {}
        #expect(peer.calls.count == count + 2)
    }

    @Test func unavailableFolderCanBeRevokedOnlyDuringALiveSession() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        _ = try await f.save()
        try FileManager.default.moveItem(at: f.root, to: f.base.appending(component: "moved"))
        let vault = f.vault(), peer = Peer(f)
        let bridge = RemoteProjectEditBridge(vault: vault, current: { peer.current }, send: { call in
            peer.calls.append(call)
            #expect(call == .inventory(f.workspace, [f.selection], []))
            if peer.calls.count == 1 { peer.revision = nil }
            return .revoked([f.selection])
        }, execute: { _, _ in
            Issue.record("Unavailable directory reached the executor")
            throw ServerError.invalidResponse
        })

        peer.revision = nil
        do { _ = try await bridge.poll(); Issue.record("Polled without a session") }
        catch is CancellationError {}
        #expect(peer.calls.isEmpty)
        peer.revision = UUID()
        do { _ = try await bridge.poll(); Issue.record("Revocation crossed a disconnect") }
        catch is CancellationError {}
        let stale = try await vault.inventory(f.scope)
        #expect(stale.known == [f.selection] && stale.available.isEmpty)
        #expect(f.keys.withLock { $0[f.scope.account(f.selection)] != nil })

        peer.revision = UUID()
        let revoked = try await bridge.poll()
        #expect(revoked)
        #expect(peer.calls.count == 2)
        #expect(try await vault.inventory(f.scope).known.isEmpty)
        #expect(f.keys.withLock { $0[f.scope.account(f.selection)] == nil })
    }

    @Test func revokingDuringMultipartFetchOrUploadStopsTheExchange() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        _ = try await f.save()
        let peer = Peer(f), data = Data(repeating: 65, count: 2 * RemoteEditFragment.size + 1)
        let source = try RemoteEditFragment.Source(job: peer.job.id, data: data)
        let vault = f.vault()
        for fetch in [true, false] {
            var frames = 0
            let bridge = RemoteProjectEditBridge(vault: vault, current: { peer.current }, send: { call in
                switch call {
                case .inventory:
                    if fetch {
                        return .start(peer.job.replacingPayload(Data()), try source.fragment(at: 0))
                    }
                    return .job(peer.job)
                case .fetch(let id, let offset):
                    #expect(fetch && id == peer.job.id)
                    frames += 1
                    peer.revision = UUID()
                    return .fragment(try source.fragment(at: offset))
                case .upload(let part):
                    #expect(!fetch && part.job == peer.job.id)
                    frames += 1
                    peer.revision = UUID()
                    return .progress(part.job, part.bytes.count)
                default:
                    Issue.record("Cancelled transfer reached another operation")
                    throw ServerError.invalidResponse
                }
            }, execute: { _, _ in
                #expect(!fetch)
                return data
            })
            do { _ = try await bridge.poll(); Issue.record("Cancelled transfer was accepted") }
            catch is CancellationError {}
            #expect(frames == 1)
        }
    }
}
