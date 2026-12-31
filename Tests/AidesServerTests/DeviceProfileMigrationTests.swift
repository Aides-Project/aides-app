import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DeviceProfileMigrationTests {
    enum Legacy: CaseIterable, Sendable {
        case neither, samplingOnly, folderOnly, both, missing
        var sampling: Bool { self == .samplingOnly || self == .both }
        var folder: Bool { self == .folderOnly || self == .both }
    }

    private typealias Object = [String: Any]
    private typealias Store = StateStore<ServerState>

    private struct Seed: Sendable {
        let target: WorkspaceSession
        let peer: WorkspaceSession
        let chat: Chat
        let profile: DeviceProfile
        let original: FolderGrant
    }

    private func call(_ service: AidesService, _ input: DeviceCall, as session: WorkspaceSession) async throws -> DeviceReply {
        try await WorkspaceSession.$current.withValue(session) {
            try await session.validate(in: service.store.snapshot())
            return try await service.deviceCall(input, device: session.device)
        }
    }

    // Seed real pairing credentials and an explicitly selected folder. No worker or listener starts.
    private func seed(_ host: AidesServer.Host, _ old: Legacy) async throws -> Seed {
        let service = try await AidesService(host: host)
        let workspace = try #require(await service.store.snapshot().workspaceID)
        func pair(_ code: String, _ name: String) async throws -> WorkspaceSession {
            let paired = try await service.pair(code: code, name: name)
            return WorkspaceSession(workspace: workspace, device: paired.deviceID, credential: AidesServer.Host.digest(paired.token))
        }
        let target = try await pair(host.createInvite(), "Desk")
        let invitation = try await service.createInvite(deviceID: target.device)
        let peer = try await pair(invitation.code, "Laptop")
        let input = NewChat(title: "Files", role: .task, projectID: nil, areaID: nil, id: UUID())
        let app = try await service.createChat(input, deviceID: peer.device)
        let chat = try #require(app.chats.first { $0.id == input.id })
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = DeviceProfile(target.device, alias: "Desk")
        let reply = try await call(service, register, as: target)
        let current = try #require(reply.board.uniqueProfile(target.device))
        let folder = FolderGrant(version: current.folderRevision, workspace: workspace, device: target.device,
                                 area: nil, project: nil, label: "Original", listing: [])
        var publish = DeviceCall(.access, workspace: workspace)
        publish.edit = .init(.publishFolder, target: target.device, revision: current.folderRevision, chat: chat, folder: folder)
        var result = try await call(service, publish, as: target)
        if !old.folder {
            let selected = try #require(result.board.uniqueProfile(target.device))
            var clear = DeviceCall(.access, workspace: workspace)
            clear.edit = .init(.clearFolder, target: target.device, revision: selected.folderRevision)
            result = try await call(service, clear, as: peer)
        }
        let profile = try #require(result.board.uniqueProfile(target.device))
        return Seed(target: target, peer: peer, chat: chat, profile: profile, original: folder)
    }

    private func rawProfile(_ store: Store) async throws -> Object {
        let data = try await store.inspect { _, tx in try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first) }
        let root = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        let devices = try #require(root["devices"] as? Object)
        return try #require((devices["profiles"] as? [Object])?.first)
    }

    // The seed service is out of scope. Replace only the synthetic device row, never the
    // authentication records. Inspect committed bytes without decoding a DeviceProfile.
    private func writeLegacyProfile(_ host: AidesServer.Host, _ seed: Seed, _ old: Legacy) async throws {
        let store = try Store(directory: host.directory, defaultState: ServerState.newWorkspace())
        try await store.auxiliary { _, tx in
            let bytes = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            var root = try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
            var devices = try #require(root["devices"] as? Object)
            var row = try #require((devices["profiles"] as? [Object])?.first)
            try #require(row["id"] as? String == seed.target.device.uuidString)
            row["samplingID"] = nil
            row["folderRevision"] = nil
            row["lastSeen"] = "2020-01-01T00:00:00Z"
            if old != .missing {
                row["enabled"] = old.folder
                if old.sampling { row["systemGrant"] = seed.profile.samplingID.uuidString }
                row["access"] = ["managed": true, "monitorVersion": UUID().uuidString,
                                 "fileVersion": seed.profile.folderRevision.uuidString] as Object
            }
            // Even a stale inventory left behind by an old writer cannot undo revocation.
            if old == .neither {
                row["grant"] = try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(seed.original))
            }
            devices["profiles"] = [row]
            root["devices"] = devices
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(try JSONSerialization.data(withJSONObject: root))])
        }
        let disk = try await rawProfile(store)
        try #require(disk["samplingID"] == nil && disk["folderRevision"] == nil && disk["folderRequest"] == nil)
        let enabled: Bool? = old == .missing ? nil : old.folder
        let sampling: String? = old.sampling ? seed.profile.samplingID.uuidString : nil
        let revision: String? = old == .missing ? nil : seed.profile.folderRevision.uuidString
        #expect(disk["enabled"] as? Bool == enabled)
        #expect(disk["systemGrant"] as? String == sampling)
        #expect((disk["access"] as? Object)?["fileVersion"] as? String == revision)
        #expect((disk["grant"] != nil) == (old.folder || old == .neither))
    }

    private func select(_ profile: DeviceProfile, in state: ServerState) throws -> SystemSelection {
        let choice = SystemSelection(device: profile.id, grant: profile.samplingID, cloud: false)
        return try SystemSamplingHost.selection(.object(["resources": .array([.string(choice.selector)])]),
                                                state: state, target: profile.id)
    }

    private func reconnect(_ service: AidesService, _ seed: Seed) async throws -> DeviceProfile {
        var call = DeviceCall(.register, workspace: seed.target.workspace)
        // A reconnect tries to post the exact pre-revocation inventory and old sampling identity.
        call.profile = seed.profile
        call.profile?.grant = seed.original
        let result = try await self.call(service, call, as: seed.target)
        let current = try #require(result.board.uniqueProfile(seed.target.device))
        #expect(current.online && result.systemProbe == nil)
        return current
    }

    private func migrateAndReselect(_ host: AidesServer.Host, _ seed: Seed, _ old: Legacy) async throws -> DeviceProfile {
        let service = try await AidesService(host: host)
        let before = await service.store.snapshot()
        let migrated = try #require(before.devices?.uniqueProfile(seed.target.device))
        #expect(!migrated.online && migrated.folderRequest == nil)
        #expect(migrated.grant == (old.folder ? seed.original : nil))
        #expect((migrated.samplingID == seed.profile.samplingID) == old.sampling)
        #expect((migrated.folderRevision == seed.profile.folderRevision) == (old != .missing))
        #expect(throws: ComponentAdapterError.unavailable) { try select(migrated, in: before) }
        let disk = try await rawProfile(service.store)
        #expect(Set(disk.keys).isDisjoint(with: ["enabled", "systemGrant", "access"]))
        #expect(disk["samplingID"] as? String == migrated.samplingID.uuidString)
        #expect(disk["folderRevision"] as? String == migrated.folderRevision.uuidString)
        #expect((disk["grant"] != nil) == old.folder)

        let active = try await reconnect(service, seed)
        #expect(active.grant == migrated.grant && active.folderRevision == migrated.folderRevision)
        #expect(active.samplingID == migrated.samplingID)
        let state = await service.store.snapshot()
        #expect(try select(active, in: state).grant == migrated.samplingID)
        if old.sampling {
            #expect(try select(seed.profile, in: state).grant == active.samplingID)
        } else {
            #expect(throws: ComponentAdapterError.denied) { try select(seed.profile, in: state) }
        }

        var replay = DeviceCall(.access, workspace: seed.target.workspace)
        replay.edit = .init(.publishFolder, target: active.id, revision: seed.original.version,
                            chat: seed.chat, folder: seed.original)
        await #expect(throws: (any Error).self) { try await call(service, replay, as: seed.target) }

        var request = DeviceCall(.access, workspace: seed.peer.workspace)
        request.edit = .init(.requestFolder, target: active.id, revision: active.folderRevision, chat: seed.chat)
        let pending = try await call(service, request, as: seed.peer)
        let waiting = try #require(pending.board.uniqueProfile(active.id))
        #expect(waiting.folderRequest?.requester == seed.peer.device)
        let next = FolderGrant(version: waiting.folderRevision, workspace: seed.target.workspace, device: active.id,
                               area: nil, project: nil, label: "New", listing: [])
        var publish = DeviceCall(.access, workspace: seed.target.workspace)
        publish.edit = .init(.publishFolder, target: active.id, revision: waiting.folderRevision, chat: seed.chat, folder: next)
        let result = try await call(service, publish, as: seed.target)
        let saved = try #require(result.board.uniqueProfile(active.id))
        #expect(saved.grant == next && saved.folderRequest == nil && saved.folderRevision != waiting.folderRevision)
        #expect(saved.samplingID == migrated.samplingID)
        return saved
    }

    @Test(arguments: Legacy.allCases)
    func oldDiskProfileMigratesBeforeReconnectAndRemainsStableAfterRestart(_ old: Legacy) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path],
                            deviceDescription: .init(family: .mini))
        let paired = try await seed(host, old)
        try await writeLegacyProfile(host, paired, old)
        let saved = try await migrateAndReselect(host, paired, old)
        let reopened = try await AidesService(host: host)
        let poll = try await call(reopened, .init(.poll, workspace: paired.peer.workspace), as: paired.peer)
        let disk = try #require(poll.board.uniqueProfile(saved.id))
        #expect(disk.grant == saved.grant && disk.folderRevision == saved.folderRevision)
        #expect(disk.samplingID == saved.samplingID && poll.systemProbe == nil)
        let active = try await reconnect(reopened, paired)
        #expect(active.grant == saved.grant && active.samplingID == saved.samplingID)
        let state = await reopened.store.snapshot()
        #expect(try select(saved, in: state).grant == saved.samplingID)
        if !old.sampling {
            #expect(throws: ComponentAdapterError.denied) { try select(paired.profile, in: state) }
        }
    }
}
