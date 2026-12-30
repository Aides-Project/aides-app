import AidesExecution
import Foundation
import SQLite3
import Testing
import struct Vapor.Abort
@testable import AidesCore
@testable import AidesServer

// The writer, HTTP bodies and rows in this suite come from a9990cd. In particular,
// never build the pre-upgrade input by encoding an instance of today's ServerState.
private struct FrozenRuns {
    typealias Store = StateStore<ServerState>
    typealias Object = [String: Any]
    static let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Fixtures/RunsV1")

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var directory: URL { root.appending(path: "data") }

    init(_ name: String = "workspace") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let dump = try String(contentsOf: Self.source.appending(path: name + ".sql"), encoding: .utf8)
        try execute(dump)
    }

    func startHost() async throws -> AidesService {
        for name in ["Components", "Context"] {
            try FileManager.default.copyItem(at: Self.source.appending(path: "assets/" + name),
                                             to: directory.appending(path: name))
        }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": directory.path,
                                                     "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        return try await AidesService(host: host)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    static func response<T: Decodable>(_ name: String) throws -> T {
        try AppJSON.decoder().decode(T.self, from: Data(contentsOf: source.appending(path: "http/" + name + ".json")))
    }

    func open() throws -> Store { try Store(directory: directory, defaultState: ServerState()) }
    func read() throws -> ServerState { try #require(try Store.readExisting(directory: directory)) }

    func database<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let result = sqlite3_open(directory.appending(path: "aides.sqlite3").path, &db)
        defer { sqlite3_close(db) }
        guard result == SQLITE_OK, let db else { throw StorageError("Cannot open fixture database.") }
        return try body(db)
    }

    func execute(_ sql: String) throws { try database { try Store.execute(sql, on: $0) } }

    func rows(_ sql: String) throws -> [Data] {
        try database { db in
            let tx = StoreTransaction(db)
            defer { tx.close() }
            return try tx.rows(sql)
        }
    }

    func mainBytes() throws -> Data { try #require(try rows("SELECT payload FROM state WHERE id=1").first) }

    func main() throws -> Object {
        let json = try JSONSerialization.jsonObject(with: mainBytes())
        return try #require(json as? Object)
    }

    // Compare all columns, including keys and sequence anchors. A decode/encode
    // round trip could conceal a changed checkpoint digest or an old grant.
    func sideTables() throws -> [[Data]] {
        try [
            "SELECT quote(key)||hex(payload) FROM context_v1 ORDER BY key",
            "SELECT id||':'||hex(payload) FROM sync_v1_head ORDER BY id",
            "SELECT pos||':'||hex(payload) FROM sync_v1_log ORDER BY pos",
            "SELECT task||':'||seq||':'||pos||':'||quote(transition)||hex(payload) FROM sync_v1_events ORDER BY task,seq",
            "SELECT task||hex(payload) FROM sync_v1_summary ORDER BY task",
            "SELECT task||hex(payload) FROM sync_v1_checkpoint ORDER BY task"
        ].map(rows)
    }
}

struct RunMigrationTests {
    private typealias Object = FrozenRuns.Object

    @Test func readOnlyThenTwoOpensPreserveAcceptedInputsAndEverySideRow() async throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let original = try db.mainBytes()
        let auxiliary = try db.sideTables()
        #expect(auxiliary.map(\.count) == [14, 1, 33, 14, 6, 1])
        let old = try db.main()
        let origins = try #require(old["replyMessages"] as? [String])
        let wire: AppState = try FrozenRuns.response("state")
        let inspected = try db.read()
        #expect(inspected.runs.map(\.id) == wire.tasks.map(\.id))
        #expect(try db.mainBytes() == original)
        #expect(try db.sideTables() == auxiliary)

        let store = try db.open()
        let state = await store.snapshot()
        let disk = try db.main()
        let app = try #require(disk["app"] as? Object)
        let records = try #require(disk["runs"] as? [Object])
        #expect(disk["schemaVersion"] as? Int == ServerState.currentSchema)
        #expect(app["tasks"] == nil && app["schedules"] == nil)
        #expect(records.count == wire.tasks.count)
        #expect(records.allSatisfy { $0["instruction"] == nil && $0["result"] == nil })
        #expect(state.runs.map(\.id) == wire.tasks.map(\.id))
        #expect(state.runs.map(\.status) == [.completed, .waiting, .cancelled, .running, .queued, .queued])
        #expect(state.app.chats.map(\.id) == wire.chats.map(\.id))
        #expect(state.app.projects.map(\.id) == wire.projects.map(\.id))
        #expect(state.app.areas.map(\.id) == wire.areas.map(\.id))
        #expect(state.app.models.map(\.id) == wire.models.map(\.id))
        #expect(state.app.devices.map(\.id) == wire.devices.map(\.id))
        #expect(state.app.settings.defaultModelID == wire.settings.defaultModelID)
        #expect(state.app.settings.preference == wire.settings.preference)
        #expect(state.app.metrics.requests == wire.metrics.requests)
        #expect(state.tokenOwners.mapValues(\.uuidString) == old["tokenOwners"] as? [String: String])
        #expect(state.pendingChatAttachments?.keys.first == wire.tasks[4].id)
        for (run, task) in zip(state.runs, wire.tasks) {
            let index = try #require(origins.firstIndex(of: task.id.uuidString))
            #expect(run.inputMessageID.uuidString == origins[index + 1])
            #expect(run.chatID == task.chatID && run.modelID == task.modelID)
            let chat = try #require(state.app.chats.first { $0.id == run.chatID })
            let expected = try #require(wire.chats.first { $0.id == run.chatID })
            #expect(chat.messages.map(\.id) == expected.messages.map(\.id))
            #expect(chat.messages.map(\.text) == expected.messages.map(\.text))
            let input = try run.acceptedInput(in: chat, request: state.context.requests[run.id])
            #expect(input.message.id == run.inputMessageID)
            let answers = chat.messages.filter { $0.role == .assistant }
            #expect(answers.map(\.id) == (run.status == .completed ? [run.id] : []))
        }
        #expect(try db.sideTables() == auxiliary)
        let upgraded = try db.mainBytes()
        let reopened = try await db.open().snapshot()
        #expect(reopened.runs.map(\.id) == state.runs.map(\.id))
        #expect(try db.mainBytes() == upgraded)
        #expect(try db.sideTables() == auxiliary)
    }

    @Test func inconsistentLegacyCursorCannotTriggerDestructiveRebuildDuringUpgrade() throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        try db.execute("UPDATE sync_v1_head SET payload=CAST(json_set(CAST(payload AS TEXT), '$.revision', 0) AS BLOB)")
        let original = try db.mainBytes()
        let auxiliary = try db.sideTables()
        #expect(throws: StorageError.self) { _ = try db.open() }
        #expect(try db.mainBytes() == original)
        #expect(try db.sideTables() == auxiliary)
        #expect(try db.read().runs.count == 6)
    }

    @Test func migrationFailureLeavesOldDatabaseReadableAndRetryable() throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let original = try db.mainBytes()
        let auxiliary = try db.sideTables()
        try db.execute("""
            CREATE TRIGGER reject_upgrade AFTER UPDATE ON state
            BEGIN SELECT RAISE(ABORT, 'injected migration failure'); END;
            """)
        #expect(throws: StorageError.self) { _ = try db.open() }
        #expect(try db.mainBytes() == original)
        #expect(try db.sideTables() == auxiliary)
        #expect(try db.read().runs.count == 6)
        try db.execute("DROP TRIGGER reject_upgrade")
        _ = try db.open()
        #expect(try db.main()["schemaVersion"] as? Int == ServerState.currentSchema)
        #expect(try db.sideTables() == auxiliary)
    }

    @Test func onlyExactPairsBecomeRunsAndOtherRecordsRemainLossless() async throws {
        let db = try FrozenRuns("legacy")
        defer { db.cleanup() }
        let ids = try JSONDecoder().decode([String: [String: UUID]].self,
            from: Data(contentsOf: FrozenRuns.source.appending(path: "ids.json")))
        let cases = try #require(ids["legacy"])
        let direct = try #require(cases["completed"])
        let waiting = try #require(cases["noRequest"])
        let before = try db.main()
        let oldApp = try #require(before["app"] as? Object)
        let oldTasks = try #require(oldApp["tasks"] as? [Object])
        let auxiliary = try db.sideTables()
        let state = try await db.open().snapshot()
        #expect(state.runs.map(\.id) == [direct, waiting])
        #expect(state.runs.map(\.status) == [.completed, .waiting])
        #expect(state.context.requests[waiting] == nil)
        #expect(try db.sideTables() == auxiliary)

        let disk = try db.main()
        let app = try #require(disk["app"] as? Object)
        #expect((app["threads"] as? NSArray) == (oldApp["threads"] as? NSArray))
        let archive = try #require(disk["legacy"] as? Object)
        let retained = try #require(archive["tasks"] as? [Object])
        #expect(retained.count == cases.count - 2)
        for (label, id) in cases where id != direct && id != waiting {
            let old = try #require(oldTasks.first { $0["id"] as? String == id.uuidString })
            let saved = try #require(retained.first { $0["id"] as? String == id.uuidString })
            #expect(NSDictionary(dictionary: saved).isEqual(to: old), "Lost retired fields or historical text in \(label)")
        }
        let reopened = try await db.open().snapshot()
        #expect(reopened.runs.map(\.id) == [direct, waiting])
        #expect(reopened.chatState.tasks.map(\.id) == [direct, waiting])
    }

    @Test(arguments: ["request", "basis", "basisAndVersion", "schema"])
    func damagedV2CannotBecomeLegacy(_ fault: String) async throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let state = try await db.open().snapshot()
        // A queued turn has no delivered calls. Missing-request detection must be
        // independent of receipt counts or a coincidental checkpoint.
        let queued = try #require(state.runs.last)
        let key = "request:" + queued.id.uuidString
        switch fault {
        case "request":
            try db.execute("DELETE FROM context_v1 WHERE key='\(key)'")
        case "schema":
            try db.execute("UPDATE state SET payload=CAST(json_set(CAST(payload AS TEXT),'$.schemaVersion',99) AS BLOB)")
        default:
            let keys = fault == "basis" ? "'$.basis'" : "'$.basis','$.basisVersion'"
            try db.execute("""
                UPDATE context_v1 SET payload=CAST(json_remove(CAST(payload AS TEXT),\(keys)) AS BLOB)
                WHERE key='\(key)'
                """)
        }
        let main = try db.mainBytes()
        let auxiliary = try db.sideTables()
        #expect(throws: (any Error).self) { _ = try db.read() }
        #expect(throws: (any Error).self) { _ = try db.open() }
        #expect(try db.mainBytes() == main)
        #expect(try db.sideTables() == auxiliary)
    }

    @Test(arguments: ["empty", "tasks", "schedules", "memory", "computerRuns", "toolkitAudit"])
    func onlyRetiredRecordsStillRequireDeletionConfirmation(_ field: String) async throws {
        let source = try FrozenRuns("legacy")
        defer { source.cleanup() }
        let old = try source.main()
        let app = try #require(old["app"] as? Object)
        var empty = try #require(try JSONSerialization.jsonObject(with: Data("""
            {"tokenOwners":{},"replyMessages":[],"memory":[],"app":{"revision":0,
             "threads":[],"areas":[],"projects":[],"tasks":[],"models":[],"devices":[],"schedules":[],
             "settings":{"preference":"","preferenceRevision":0},
             "metrics":{"requests":0,"inputTokens":0,"outputTokens":0,"storageBytes":0,
                        "networkBytes":0,"processMemoryBytes":0}}}
            """.utf8)) as? Object)
        var cleanApp = try #require(empty["app"] as? Object)
        switch field {
        case "empty": break
        case "tasks":
            let tasks = try #require(app["tasks"] as? [Object])
            cleanApp["tasks"] = [try #require(tasks.first { $0["toolkitGrant"] != nil })]
        case "schedules": cleanApp[field] = app[field]
        default: empty[field] = old[field]
        }
        empty["app"] = cleanApp
        // A second database without pairings, context, logs, resources or even
        // chat history prevents unrelated records from satisfying the guard.
        let directory = source.root.appending(path: "retired")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        let result = sqlite3_open(directory.appending(path: "aides.sqlite3").path, &handle)
        defer { sqlite3_close(handle) }
        try #require(result == SQLITE_OK)
        let tx = StoreTransaction(try #require(handle))
        defer { tx.close() }
        try tx.write("CREATE TABLE state (id INTEGER PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("INSERT INTO state VALUES (1, ?)", [.blob(try JSONSerialization.data(withJSONObject: empty))])
        let workspace = HostWorkspace(directory: directory)
        let expected = field != "empty"
        let original = try #require(try FrozenRuns.Store.readExisting(directory: directory))
        #expect(original.containsUserData(ignoringLocalDevice: nil) == expected)
        #expect(workspace.containsUserData(ignoringLocalDevice: nil) == expected)
        let migrated = try await FrozenRuns.Store(directory: directory, defaultState: ServerState()).snapshot()
        #expect(migrated.containsUserData(ignoringLocalDevice: nil) == expected)
        #expect(workspace.containsUserData(ignoringLocalDevice: nil) == expected)
    }

    @Test func legacyResponsesJournalAndWaitingCheckpointRemainUsable() async throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let first: SyncBootstrap = try FrozenRuns.response("baseline")
        let last: SyncBootstrap = try FrozenRuns.response("bootstrap")
        let page: SyncPage = try FrozenRuns.response("changes")
        let progress: TaskProgressPage = try FrozenRuns.response("progress")
        let preview: ReplyPreviewUpdate = try FrozenRuns.response("preview")
        let draft = try #require(preview.preview)
        let running = try #require(last.progress.first { $0.taskID == draft.id })
        #expect(running.attemptID == draft.ownerAttemptID)
        #expect(running.originMessageID == draft.originMessageID && draft.streamGeneration == 1)
        let service = try await db.startHost()
        let state = await service.store.snapshot()
        #expect(state.runs.first { $0.id == draft.id }?.status == .waiting)
        let peer = try #require(last.state.devices.first?.id)
        let current = try await service.changes(after: first.cursor, deviceID: peer, timeout: .zero)
        #expect(!current.reset)
        let before = page.commits.flatMap(\.patches)
        let after = current.commits.filter { $0.position <= page.cursor.position }.flatMap(\.patches)
        #expect(after.compactMap(\.task?.id) == before.compactMap(\.task?.id))
        #expect(after.compactMap(\.message?.id) == before.compactMap(\.message?.id))
        #expect(after.compactMap(\.message?.text) == ["Hello fixture", "模拟回复 · Hello fixture"])
        let wait = try #require(progress.summary)
        let request = try #require(state.context.requests[wait.taskID])
        #expect(request.lookupCount == 2 && request.origin == wait.originMessageID)
        let latest = try await service.store.inspect { _, tx in try TaskLedger(tx).summary(wait.taskID)?.display }
        #expect(latest == wait && wait.reason == .deliveryUnknown)
        let basis = try #require(request.basis)
        #expect(request.basisVersion == 1 && basis.selectionPolicy == nil)
        #expect(basis.ordinaryToolsVersion == nil && !basis.defaultTools)
        let work = try #require(state.runs.first { $0.id == wait.taskID })
        let owner = AttemptToken(workspaceID: wait.workspaceID, taskID: wait.taskID,
                                 attemptID: try #require(wait.attemptID))
        let claim = ClaimedReply(owner: owner, run: work, reviewModelID: state.app.settings.reviewModelID)
        let checkpoint = try await service.store.inspect { saved, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: saved)
        }
        #expect(checkpoint?.origin == wait.originMessageID && checkpoint?.attempt == wait.attemptID)
        #expect(checkpoint?.step == 1 && checkpoint?.accounted == 1)
        let calls = state.context.calls.values.filter { $0.taskID == wait.taskID }
        #expect(calls.count == 2 && calls.allSatisfy { $0.purpose == .lookup && $0.dispatchedAt != nil })
        #expect(calls.filter { $0.receivedAt != nil }.count == 1)

        // The checkpoint can still be inspected. Replaying it under today's
        // tool policy would use authority that the original client never gave.
        let main = try db.mainBytes()
        let journal = try db.sideTables()
        for _ in 0..<2 {
            do {
                _ = try await service.resumeTask(wait.taskID, after: wait.sequence, deviceID: peer)
                Issue.record("A legacy selection was requeued under the current policy")
            } catch let error as Abort {
                #expect(error.status == .conflict)
                #expect(error.reason == "Context or authorization changed. Review your selection and send a new message.")
            }
        }
        let unchanged = await service.store.snapshot()
        #expect(unchanged.runs.first { $0.id == wait.taskID }?.status == .waiting)
        #expect(unchanged.attemptID(for: wait.taskID) == wait.attemptID)
        #expect(unchanged.context.requests[wait.taskID]?.lookupCount == 2)
        #expect(try db.mainBytes() == main)
        #expect(try db.sideTables() == journal)
    }

    @Test func prePolicyQueueStopsBeforeDeliveryAndStaysReadableOnReopen() async throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let original: SyncBootstrap = try FrozenRuns.response("bootstrap")
        let ids = original.state.tasks.map(\.id)
        try #require(original.state.devices.count == 2)
        try #require(original.state.tasks.map(\.status) == [.completed, .waiting, .cancelled, .running, .queued, .queued])
        let service = try await db.startHost()
        let before = await service.store.snapshot()
        try #require(before.runs.map(\.id) == ids)
        #expect(before.runs.map(\.status) == [.completed, .waiting, .cancelled, .waiting, .queued, .queued])
        try #require(before.app.models.allSatisfy { $0.kind == .mock })
        let callRows = "SELECT key||hex(payload) FROM context_v1 WHERE key LIKE 'call:%' ORDER BY key"
        let ledger = try db.rows(callRows)
        try #require(ledger.count == 5)
        let attachment = try #require(before.pendingChatAttachments?[ids[4]])
        let file = try #require(attachment.files.first)
        try #require(file.text?.contains("LOCAL-FILE-78") == true)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let registry = ComponentRegistry(workspace: db.directory, onDocumentRead: { _ in
            Issue.record("A pre-policy task opened a document")
        })
        for id in ids.suffix(2) {
            let claim = try #require(try await service.store.claimQueuedReply())
            try #require(claim.run.id == id)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
            #expect(await runtime.run() == .waiting)
            let stopped = await service.store.snapshot()
            #expect(stopped.context.requests[id]?.needsNewApproval == true)
            #expect(Set(stopped.context.calls.keys) == Set(before.context.calls.keys))
        }

        let reopened = try await AidesService(host: service.host)
        try #require(try await reopened.store.claimQueuedReply() == nil)
        let after = await reopened.store.snapshot()
        #expect(after.runs.map(\.status) == [.completed, .waiting, .cancelled, .waiting, .waiting, .waiting])
        #expect(try db.rows(callRows) == ledger)
        #expect(after.app.metrics.requests == before.app.metrics.requests)
        #expect(after.pendingChatAttachments?[ids[4]]?.files.first?.id == file.id)
        #expect(after.pendingChatAttachments?[ids[4]]?.files.first?.text == file.text)
        #expect(after.app.chats.flatMap(\.messages).map(\.id) == original.state.chats.flatMap(\.messages).map(\.id))
        for device in original.state.devices {
            let view = try await reopened.bootstrap(deviceID: device.id)
            let reasons = Dictionary(uniqueKeysWithValues: view.progress.map { ($0.taskID, $0.reason) })
            #expect(view.progress.count == 4)
            #expect(reasons[ids[1]] == .deliveryUnknown && reasons[ids[3]] == .deliveryUnknown)
            #expect(reasons[ids[4]] == .approvalChanged && reasons[ids[5]] == .approvalChanged)
            for task in view.progress {
                do {
                    _ = try await reopened.resumeTask(task.taskID, after: task.sequence, deviceID: device.id)
                    Issue.record("Reopened pre-policy task was requeued")
                } catch let error as Abort {
                    #expect(error.status == .conflict)
                }
            }
            let answers = view.state.chats.flatMap(\.messages).filter { $0.role == .assistant }
            #expect(answers.map(\.id) == [ids[0]] && answers.first?.text == "模拟回复 · Hello fixture")
            let delta = try await reopened.changes(after: original.cursor, deviceID: device.id, timeout: .zero)
            #expect(!delta.reset && !delta.hasMore)
            #expect(delta.commits.flatMap(\.patches).compactMap(\.message).isEmpty)
            for bytes in [try JSONEncoder().encode(view), try JSONEncoder().encode(delta)] {
                #expect(!String(decoding: bytes, as: UTF8.self).contains("LOCAL-FILE-78"))
            }
        }
        #expect(try db.rows(callRows) == ledger)
        #expect(try await reopened.store.claimQueuedReply() == nil)
    }

    @Test func retiredToolkitMessageIsRejectedBeforeAndAfterPolicyNegotiation() async throws {
        let db = try FrozenRuns()
        defer { db.cleanup() }
        let service = try await db.startHost()
        let state = await service.store.snapshot()
        let peer = try #require(state.app.devices.first?.id)
        let chat = try #require(state.runs.first?.chatID)
        let input = try JSONEncoder().encode(["text": "Retired tool", "toolkitResourceID": UUID().uuidString])
        var legacy = try JSONDecoder().decode(NewMessage.self, from: input)
        try #require(legacy.inputPolicyVersion == nil && legacy.toolkitResourceID != nil)
        do {
            _ = try await service.message(in: chat, input: legacy, deviceID: peer)
            Issue.record("Accepted an unversioned retired tool request")
        } catch let error as Abort { #expect(error.status == .conflict) }
        legacy.inputPolicyVersion = state.chatState(for: peer).inputPolicyVersion
        try #require(legacy.inputPolicyVersion == AppState.currentInputPolicy)
        do {
            _ = try await service.message(in: chat, input: legacy, deviceID: peer)
            Issue.record("Accepted a current request containing a retired field")
        } catch let error as Abort {
            #expect(error.status == .badRequest)
            #expect(error.reason == "Toolkit resources and window snapshots are no longer supported.")
        }
        #expect(await service.store.snapshot().runs.map(\.id) == state.runs.map(\.id))
    }

    @Test func currentWaitingCheckpointResumesExactlyOnceAfterRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let old = try await ContinuityConversation(fixture: f).submit("Check the selected sources.")
        let id = old.run.id
        _ = try await f.service.store.recordProgress(old, stepID: UUID(), expectedStep: 0,
            phase: .searching, checkpoint: .init(claim: old, step: 1))
        try await f.service.store.update { state in
            try state.stopReply(old, status: .waiting, reason: "interrupted")
        }
        let service = try await AidesService(host: f.service.host)
        let state = await service.store.snapshot()
        #expect(state.context.requests[id]?.basis?.selectionPolicy == AppState.currentInputPolicy)
        let page = try await service.taskProgress(id, after: 0, deviceID: f.peer)
        let wait = try #require(page.summary)
        try #require(wait.status == .waiting && wait.attemptID == old.owner.attemptID)
        _ = try await service.resumeTask(id, after: wait.sequence, deviceID: f.peer)
        do {
            _ = try await service.resumeTask(id, after: wait.sequence, deviceID: f.peer)
            Issue.record("Duplicate resume was accepted")
        } catch let error as Abort { #expect(error.status == .conflict) }
        let claim = try #require(try await service.store.claimQueuedReply())
        #expect(claim.owner.taskID == id && claim.owner.attemptID != old.owner.attemptID)
        #expect(claim.origin == old.origin)
        let checkpoint = try await service.store.inspect { saved, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: saved)
        }
        #expect(checkpoint?.origin == old.origin && checkpoint?.attempt == old.owner.attemptID)
        #expect(try await service.store.claimQueuedReply() == nil)
    }
}
