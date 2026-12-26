import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreStorageTests {
    @Test func preInboxWorkspaceRestartsAndRejectsCorruptOrMissingRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        var state = ServerState()
        state.workspaceID = id
        let original = try state.workspaceSnapshot()
        #expect(!String(decoding: original, as: UTF8.self).contains("botInbox"))
        let store = try StateStore(directory: directory, defaultState: state)
        let vault = BotVault(directory: directory, workspace: id)
        #expect(try vault.read(nil).seen.isEmpty)
        let row = try vault.seal(BotVault.encode(BotLedger()), initial: true)
        try await store.update {
            $0.context.sealedBotInbox = row
            $0.botInboxDigest = Data(SHA256.hash(data: row))
        }
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory: directory))
        #expect(reopened.context.sealedBotInbox == row)
        let snapshot = try reopened.workspaceSnapshot()
        var missing = try AppJSON.decoder().decode(ServerState.self, from: snapshot)
        #expect(throws: (any Error).self) { try missing.restoreRows([:]) }
        #expect(throws: (any Error).self) { try missing.restoreRows(["botInbox:" + id.uuidString: row + Data([1])]) }
        #expect(reopened.chatState.chats.isEmpty)
    }
}

#if DEBUG
extension GroupH04CoreStorageTests {
    /// Resolve real service routes and the host's connection lease. No token,
    /// network, authored content or scheduler is required to seed this fixture.
    @Test(arguments: ["telegram", "discord"])
    func workspaceCommitsBatchOrNothingAndPurgesOnWithdrawal(_ profile: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let host = fixture.service.host, store = fixture.service.store
        let installation = UUID(), connection = UUID()
        let origin = profile == "telegram" ? "https://api.telegram.org" : "https://discord.com"
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data("""
        {"id":"bot-channels","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"\(profile)","name":"Source","entry":"connector/source.json"}]}
        """.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data("""
        {"connections":[{"id":"\(profile)","origin":"\(origin)"}],"resources":[{"id":"bot","type":"resource"}],
         "operations":[{"id":"inbox","name":"Inbox","effects":["read","outbound"],"availability":["view"],
            "resources":["bot"],"connection":"\(profile)","input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"host","capability":"service","action":"read","version":1,
                         "profile":{"id":"\(profile)"}}}]}
        """.utf8))
        let package = InstalledComponent(manifest: manifest, source: "sample", hashes: [:],
            installation: installation, definitions: ["connector/source.json": definition])
        let id = try await store.update { state in
            let area = fixture.area.id
            var binding = ComponentBinding(area: area, component: package.storageKey, kind: .connector, entry: profile)
            binding.generation = UUID()
            state.installed?[package.storageKey] = package
            state.bindings = [binding]
            state.components.areaMembers?[area, default: []].append(package.storageKey)
            state.components.connections[connection] = .object([
                "id": .id(connection), "generation": .id(UUID()), "workspace": .id(try #require(state.workspaceID)),
                "owner": .id(try HostAccount.custodian(in: state)), "installation": .id(installation),
                "entry": .string(profile), "declaration": .string(profile), "origin": .string(origin),
                "name": .string("Fixture"), "subject": .string("1000000000001"), "method": .string("token"),
                "privateNetwork": .bool(false), "permissions": .array([.string("bot.receive")])
            ])
            state.components.settings[binding.id] = .object([
                "operations": .array([.string("inbox")]), "resources": .array([.string(profile)]),
                "connection": .id(connection)
            ])
            return binding.id
        }
        let (scope, account) = try BotScope.resolve(id, in: await store.snapshot())
        let peer = BotPeer(sender: "71", chat: "71", guild: nil)
        let cut = Date.now.addingTimeInterval(-10)
        let binding = UUID()
        try await BotChannel.update(host: host, store: store) { ledger, _ in
            ledger.bindings[binding] = .init(id: binding, scope: scope, peer: peer, since: cut, muted: false, consent: true)
        }
        #expect(try await BotChannel.active(host: host, store: store) == [account])
        let item = BotEvent(id: "11", peer: peer, sentAt: cut.addingTimeInterval(2), command: .deliver("private-source"))
        try await BotChannel.consume(host: host, store: store, account: account) { receiver in
            try await receiver.status("connecting")
            let before = await store.snapshot().botInboxDigest
            await #expect(throws: (any Error).self) {
                try await BotChannel.update(host: host, store: store) { ledger, _ -> Void in
                    let stream = try #require(ledger.streams[scope.key])
                    _ = try ledger.commit([item], stream: stream, checkpoint: .init(value: "12", gap: false), now: .now)
                    throw ComponentAdapterError.unavailable
                }
            }
            #expect(await store.snapshot().botInboxDigest == before)
            #expect(try await receiver.checkpoint().value == nil)
            let receipt = try await receiver.commit([item], checkpoint: .init(value: "12", gap: false))
            #expect(receipt.first?.status == "received")
            let restored = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
            let disk = try BotChannel.read(restored, host: host)
            #expect(disk.messages.count == 1)
            #expect(disk.streams[scope.key]?.checkpoint.value == "12")
            #expect(restored.context.sealedBotInbox?.range(of: Data("private-source".utf8)) == nil)
            #expect(try restored.workspaceSnapshot().range(of: Data("private-source".utf8)) == nil)
            // Simulate an approved two-device result, then race a second
            // completion carrying the same pre-dismissal authorization.
            let page = UUID(), otherPage = UUID(), message = try #require(receipt.first?.id)
            let operation = try #require(definition["operations"]?.list.first)
            let input = CJ.object(["resource": .string(profile)])
            let content = CJ.object(["messages": .array([.object([
                "id": .id(message), "text": .string("private-source"),
                "expires": .int(Int(Date.now.timeIntervalSince1970) + 60)
            ])])])
            let display = try await store.update { state in
                let display = try ServiceDisplayUse(operation, binding: state.activeBinding(id), input: input, in: state)
                let receipt = CJ.object(["status": .string("ok"), "page": .id(UUID()),
                    "device": .id(fixture.owner.id), "approver": .id(fixture.remote.id), "serviceView": .bool(true)])
                state.components.receipts[page] = receipt
                state.keepPageResult(content, id: page, serviceView: display)
                state.context.pageResults[otherPage] = .init(data: .string("unrelated"), device: fixture.owner.id,
                    expires: .now.addingTimeInterval(60))
                let result = try #require(state.context.pageResults[page])
                #expect(result.expires <= Date.now.addingTimeInterval(60))
                return display
            }
            try await BotChannel.update(host: host, store: store, publish: false) { ledger, _ in
                _ = try ledger.view("dismiss", scope: scope, input: .object(["message": .id(message)]), now: .now)
            }
            try await store.update { state in
                #expect(state.context.pageResults[page] == nil)
                #expect(!display.valid(in: state))
                state.keepPageResult(content, id: page, serviceView: display)
                #expect(state.context.pageResults[page] == nil)
                #expect(state.context.pageResults[otherPage]?.data == .string("unrelated"))
                let fresh = try ServiceDisplayUse(operation, binding: state.activeBinding(id), input: input, in: state)
                #expect(fresh.valid(in: state))
                let expired = CJ.object(["messages": .array([.object(["expires": .int(1)])])])
                state.keepPageResult(expired, id: page, serviceView: fresh)
                #expect(state.context.pageResults[page] == nil)
            }
            try await receiver.status("conflict")
            #expect(try await BotChannel.active(host: host, store: store).isEmpty)
            await #expect(throws: (any Error).self) { try await receiver.check() }
        }
        try await store.update { state in
            state.retireAccount(connection)
            state.revise()
        }
        try await BotChannel.prune(host: host, store: store)
        let current = await store.snapshot()
        let revoked = try BotChannel.read(current, host: host)
        #expect(revoked.bindings.isEmpty && revoked.messages.isEmpty && revoked.streams.isEmpty)
        #expect(revoked.seen.count == 1)
        try await BotChannel.prune(host: host, store: store)
        #expect(await store.snapshot().botInboxDigest == current.botInboxDigest)
    }
}
#endif
