import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct OAuthDeliveryTests {
    struct Signer {
        let key = Curve25519.Signing.PrivateKey()
        var keys: [String:String] { ["test": key.publicKey.rawRepresentation.base64EncodedString()] }

        func sign(_ fields: [String:CJ]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(fields)
            return try encoder.encode(["keyId": "test", "payload": bytes.base64EncodedString(),
                                       "signature": key.signature(for: bytes).base64EncodedString()])
        }

        func document(_ revision: Int, profile: Int? = nil, fields: [String:CJ] = [:],
                      age: TimeInterval = 0, omit: Bool = false) throws -> Data {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/OAuthService/payload.json")
            let original = try JSONDecoder().decode(CJ.self, from: Data(contentsOf: file))
            var payload = try #require(original.objectValue)
            var entry = try #require(original["profiles"]?.list.first?.objectValue)
            entry["revision"] = .int(profile ?? revision)
            entry.merge(fields) { _, new in new }
            payload["profiles"] = .array(omit ? [] : [.object(entry)])
            payload["revision"] = .int(revision)
            let clock = ISO8601DateFormatter()
            let issued = Date.now.addingTimeInterval(-age)
            payload["issuedAt"] = .string(clock.string(from: issued))
            payload["expiresAt"] = .string(clock.string(from: issued.addingTimeInterval(86400)))
            return try sign(payload)
        }
    }

    @Test func lifecyclePreservesOnlyUninterruptedGrants() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let signer = Signer()
        func publish(_ bytes: Data) async throws {
            try await store.acceptOAuthSnapshot(bytes, keys: signer.keys, workspace: workspace)
        }
        #expect(state.oauthProfileStatus == "missing")
        let first = try signer.document(1)
        try await publish(first)
        try await publish(first)
        #expect(state.oauthEpoch("demo") == 1)
        #expect(state.oauthReservedOrigins == ["https://api.example.com"])
        let renamed = try signer.document(2, fields: ["name": .string("Updated")])
        try await publish(renamed)
        #expect(state.oauthIdentity("demo")?.profile.name == "Updated")
        #expect(state.oauthEpoch("demo") == 1)
        for rejected in try [first, signer.document(2, profile: 3), signer.document(3, profile: 1),
                             signer.document(3, profile: 2), signer.document(3, omit: true),
                             signer.document(3, age: 90000), signer.document(3, age: -600),
                             Signer().document(3), signer.document(3, fields: ["secret": .string("forbidden")])] {
            await #expect(throws: StorageError.self) { try await publish(rejected) }
            #expect(state.oauthIdentity("demo")?.profile.name == "Updated")
        }
        try await publish(signer.document(3, fields: ["clientID": .string("new")]))
        #expect(state.oauthEpoch("demo") == 3)
        try await publish(signer.document(4, fields: ["status": .string("withdrawn")]))
        #expect(state.oauthProfiles.isEmpty)
        #expect(state.oauthReservedIDs == ["demo"])
        #expect(state.oauthReservedOrigins.contains("https://api.example.com"))
        await #expect(throws: StorageError.self) { try await publish(renamed) }
        await #expect(throws: StorageError.self) { try await publish(signer.document(5, profile: 4)) }
        try await publish(signer.document(5))
        #expect(state.oauthEpoch("demo") == 5)
        try await publish(signer.document(6, fields: ["status": .string("disabled")]))
        #expect(state.oauthProfiles.isEmpty)
        try await publish(signer.document(7, fields: ["minimumCapability": .int(2)]))
        #expect(state.oauthProfiles.isEmpty)
        try await publish(signer.document(8, fields: ["origin": .string("https://new.example.com")]))
        #expect(state.oauthEpoch("demo") == 8)
        #expect(state.oauthReservedOrigins == ["https://api.example.com", "https://new.example.com"])
        #expect(await store.snapshot().contextRevision == state.contextRevision)
        #expect(await store.snapshot().app.revision == state.app.revision)
        let payload = try state.workspaceSnapshot()
        #expect(!String(decoding: payload, as: UTF8.self).contains("oauthDelivery"))
    }

    @Test func independentChannelsOfflineRecoveryAndTampering() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let service = f.service
        let signer = Signer()
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let active = try signer.document(1)
        let withdrawn = try signer.document(2, fields: ["status": .string("withdrawn")])
        await #expect(throws: (any Error).self) {
            try await service.store.acceptOAuthSnapshot(active, keys: signer.keys, workspace: UUID())
        }
        await #expect(throws: (any Error).self) {
            try await service.store.acceptOAuthSnapshot(active, keys: signer.keys, workspace: workspace, device: UUID())
        }
        await #expect(throws: StorageError.self) {
            try await service.store.acceptOAuthSnapshot(active, keys: OfficialCatalog.trustedKeys, workspace: workspace)
        }
        #expect(throws: StorageError.self) { try OfficialCatalog(active, keys: signer.keys) }
        try await f.remote.publish(revision: 100)
        _ = try await f.perform("index")
        let catalog = try await f.remote.fetch(OfficialCatalog.url)
        await #expect(throws: StorageError.self) {
            try await service.store.acceptOAuthSnapshot(catalog, keys: f.distribution.keys, workspace: workspace)
        }
        try await service.store.acceptOAuthSnapshot(active, keys: signer.keys, workspace: workspace)
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            let reopened = try await AidesService(host: service.host)
            let state = await reopened.store.snapshot()
            #expect(state.oauthEpoch("demo") == 1)
            try await reopened.store.acceptOAuthSnapshot(withdrawn, keys: signer.keys, workspace: workspace)
            try await reopened.store.update { $0.contextRevision = 12 }
            let restart = try await AidesService(host: service.host)
            let restored = await restart.store.snapshot()
            #expect(restored.oauthProfiles.isEmpty)
            #expect(restored.oauthProfileStatus == "available")
            await #expect(throws: StorageError.self) {
                try await restart.store.acceptOAuthSnapshot(active, keys: signer.keys, workspace: workspace)
            }
            try await restart.store.auxiliary { _, tx in
                try tx.write("UPDATE signed_oauth_v1 SET envelope=? WHERE id=1", [.blob(active)])
            }
            let damaged = try await AidesService(host: service.host)
            let cache = await damaged.store.snapshot()
            #expect(cache.oauthProfileStatus == "invalid")
            #expect(cache.oauthReservedIDs == ["demo"])
            #expect(cache.oauthProfiles.isEmpty)
            try await damaged.store.acceptOAuthSnapshot(withdrawn, keys: signer.keys, workspace: workspace)
            #expect(cache.oauthProfileStatus == "available")
            #expect(cache.oauthProfiles.isEmpty)
            let other = try await ComponentUpdateTests.Fixture()
            defer { other.dispose() }
            #expect(await other.service.store.snapshot().oauthProfileStatus == "missing")
        }
        let untrusted = try await AidesService(host: service.host)
        #expect(await untrusted.store.snapshot().oauthProfileStatus == "invalid")
    }

    @Test func rejectionIsAtomicAndWithdrawalOnlyFencesAffectedServices() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let signer = Signer()
        func pair(_ revision: Int, status: String) throws -> Data {
            let bytes = try OfficialCatalog.verifiedPayload(signer.document(revision, fields: ["status": .string(status)]),
                                                            keys: signer.keys)
            var payload = try JSONDecoder().decode([String:CJ].self, from: bytes)
            let first = try #require(payload["profiles"]?.list.first)
            var second = try #require(first.objectValue)
            second["status"] = .string("active")
            second["revision"] = .int(1)
            for key in ["id", "entry", "declaration"] { second[key] = .string("sibling") }
            second["callbackPath"] = .string("/oauth/sibling")
            payload["profiles"] = .array([first, .object(second)])
            return try signer.sign(payload)
        }
        try await store.acceptOAuthSnapshot(pair(1, status: "active"), keys: signer.keys, workspace: workspace)
        let withdrawal = try pair(2, status: "withdrawn")
        try await store.auxiliary { _, tx in
            try tx.write("""
                CREATE TRIGGER reject_oauth BEFORE INSERT ON signed_oauth_v1
                BEGIN SELECT RAISE(ABORT, 'synthetic interrupted write'); END
                """)
        }
        await #expect(throws: StorageError.self) {
            try await store.acceptOAuthSnapshot(withdrawal, keys: signer.keys, workspace: workspace)
        }
        #expect(state.oauthProfiles.map(\.id) == ["demo", "sibling"])
        try await store.auxiliary { _, tx in try tx.write("DROP TRIGGER reject_oauth") }
        try await store.acceptOAuthSnapshot(withdrawal, keys: signer.keys, workspace: workspace)
        #expect(state.oauthProfiles.map(\.id) == ["sibling"])
        try await store.acceptOAuthSnapshot(pair(3, status: "active"), keys: signer.keys, workspace: workspace)
        #expect(state.oauthEpoch("demo") == 3)
        #expect(state.oauthEpoch("sibling") == 1)
    }

    @Test func expiredCacheCannotAuthorizeOrForgetItsWatermark() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let signer = Signer()
        let short = try signer.document(2, age: 86_397)
        try await store.acceptOAuthSnapshot(short, keys: signer.keys, workspace: workspace)
        #expect(state.oauthEpoch("demo") == 2)
        try await Task.sleep(for: .seconds(3))
        #expect(state.oauthProfileStatus == "expired")
        #expect(state.oauthIdentity("demo") == nil)
        #expect(state.oauthReservedOrigins == ["https://api.example.com"])
        await #expect(throws: StorageError.self) {
            try await store.acceptOAuthSnapshot(signer.document(1), keys: signer.keys, workspace: workspace)
        }
        try await store.acceptOAuthSnapshot(signer.document(3), keys: signer.keys, workspace: workspace)
        #expect(state.oauthEpoch("demo") == 2)
    }
}
