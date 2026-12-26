import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LocalOwnerPairingTests {
    private var root: URL {
        URL(fileURLWithPath: "/private/tmp").appending(path: "aides-owner-" + UUID().uuidString)
    }

    @Test func firstCreationIsUniqueAndRecoveryAfterLastRevocationStartsANewIdentity() async throws {
        let url = root
        defer { try? FileManager.default.removeItem(at: url) }
        let workspace = HostWorkspace(directory: url)
        let created = try #require(try workspace.initializeIfNew())
        #expect(try workspace.initializeIfNew() == nil)
        let host = try Host(environment: ["AIDES_DATA_DIR": url.path])
        let server = try await AidesService(host: host)
        #expect(try workspace.identity() == created)
        let code = try workspace.localInvitation(host: host, proof: created.proof)
        let first = try await server.pair(code: code, name: "Studio")
        let b = try await server.pair(code: server.createInvite(deviceID: first.deviceID).code, name: "Laptop")
        let previousCode = try await server.createInvite(deviceID: first.deviceID).code
        _ = try await server.revoke(first.deviceID, deviceID: b.deviceID)
        #expect(try workspace.initializeIfNew() == nil)
        _ = try await server.revoke(b.deviceID, deviceID: b.deviceID)
        let restarted = try await AidesService(host: host)
        #expect(try workspace.initializeIfNew() == nil)
        #expect(await restarted.store.snapshot().app.devices.isEmpty)
        #expect(throws: StorageError.self) { try workspace.localInvitation(host: host, proof: "stale") }
        let replacement = try await restarted.pair(code: workspace.localInvitation(host: host, proof: created.proof),
                                                   name: "Studio")
        #expect(replacement.deviceID != first.deviceID)
        let state = await restarted.store.snapshot()
        #expect(state.workspaceID == created.id)
        #expect(state.tokenOwners == [Host.digest(replacement.token): replacement.deviceID])
        #expect(state.app.devices.map(\.id) == [replacement.deviceID])
        for invalid in [code, previousCode] {
            await #expect(throws: (any Error).self) { try await restarted.pair(code: invalid, name: "Replay") }
        }
    }

    @Test func rejectLinkedParentBeforeCreatingAnyDatabase() throws {
        let url = root
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = url.appending(path: "physical/workspace")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let link = url.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination.deletingLastPathComponent())
        let target = HostWorkspace(directory: link.appending(path: "workspace"))
        #expect(throws: (any Error).self) { try target.initializeIfNew() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func interruptedCreationAndExistingLegacyDatabaseNeverCountAsFirstCreation() throws {
        let url = root
        defer { try? FileManager.default.removeItem(at: url) }
        let host = try Host(environment: ["AIDES_DATA_DIR": url.path])
        let workspace = HostWorkspace(directory: url)
        let marker = host.directory.appending(path: "credentials")
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        #expect(try workspace.initializeIfNew() == nil)
        try FileManager.default.removeItem(at: marker)
        _ = try StateStore(directory: url, defaultState: ServerState())
        #expect(try workspace.initializeIfNew() == nil)
        #expect(try StateStore<ServerState>.readExisting(directory: url)?.workspaceID == nil)
    }
}
