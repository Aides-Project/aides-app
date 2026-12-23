import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct LocalModelMigrationTests {
    @Test(arguments: [#"{"allowed":false}"#, #"{"allowed":true,"action":"unexpected"}"#,
                      #"{"allowed":"true"}"#, #"{"allowed":true}{"allowed":false}"#])
    func localReviewStillFailsClosed(_ output: String) {
        #expect(throws: StorageError.self) { try LocalReview.validateDecision(output) }
    }

    @Test func localReviewAcceptsOneExplicitApproval() throws {
        try LocalReview.validateDecision(#"{"allowed":true}"#)
    }

    @Test func upgradeKeepsReferencesAndNeverQueuesMigratedWork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "aides-upgrade-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path
        ])
        let old = ModelProfile(name: "Previous 27B", kind: .ollama, endpoint: "http://127.0.0.1:11434",
                               model: "previous-27b", contextLength: 32_768, keepLoaded: true)
        let cloud = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1)
        let draft = Message("Existing chat", role: .user)
        let project = Project(name: "Preserved project")
        var chat = Chat(title: "Secretary", role: .secretary)
        chat.messages = [draft]
        chat.modelID = old.id
        var app = AppState()
        app.chats = [chat, Chat(title: "秘书", role: .secretary), Chat(title: "Secretary", role: .task)]
        app.projects = [project]
        app.models = [old]
        app.settings.defaultModelID = old.id
        app.settings.reviewModelID = old.id
        app.settings.preference = "Preserve this preference"
        app.cloudConnections = [cloud]

        // Recreate the v1 payload without using the new ServerState encoder.
        let schedule = UUID(), pending = UUID(), retired = UUID(), completed = UUID()
        var previous = try #require(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(app)) as? [String: Any])
        let date = "2026-01-01T00:00:00Z"
        func record(_ id: UUID, title: String, kind: String, status: String, instruction: String) -> [String: Any] {
            ["id": id.uuidString, "title": title, "threadID": chat.id.uuidString, "modelID": old.id.uuidString,
             "kind": kind, "status": status, "instruction": instruction, "approvedCloud": false,
             "createdAt": date, "updatedAt": date]
        }
        var history = record(completed, title: "History", kind: "analysis", status: "completed", instruction: "History")
        history["result"] = "Original result"
        previous["tasks"] = [
            record(pending, title: "Pending", kind: "conversation", status: "queued", instruction: draft.text),
            history,
            record(retired, title: "Legacy worker", kind: "analysis", status: "queued", instruction: "Legacy worker")
        ]
        previous["schedules"] = [[
            "id": schedule.uuidString, "title": "Preserved schedule", "threadID": chat.id.uuidString,
            "modelID": old.id.uuidString, "kind": "analysis", "repeatRule": "once", "timeZone": "GMT",
            "firstRun": date, "nextRun": date, "paused": false
        ]]
        let original: [String: Any] = [
            "app": previous, "tokenOwners": [:], "replyMessages": [pending.uuidString, draft.id.uuidString],
            "memory": [["id": UUID().uuidString, "key": "Fixture", "value": "Preserve memory", "scope": "global",
                        "source": "Fixture", "sensitivity": "localOnly", "updatedAt": date]]
        ]
        let legacy = try JSONDecoder().decode(LegacyWorkspaceValue.self, from: JSONSerialization.data(withJSONObject: original))
        _ = try StateStore(directory: host.directory, defaultState: legacy)
        try host.saveAPIKey("fixture-key", for: cloud.id)

        let migrated = try await AidesService(host: host)
        let snapshot = await migrated.store.snapshot()
        #expect(snapshot.app.chats.map(\.title) == ["Chat", "Secretary"])
        #expect(snapshot.app.chats[0].messages.first?.id == draft.id)
        #expect(snapshot.app.chats[0].role == .task)
        let schedules = try #require(snapshot.legacy.fields["schedules"])
        let rows = try #require(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(schedules)) as? [[String: Any]])
        #expect(rows.first?["threadID"] as? String == snapshot.app.chats[0].id.uuidString)
        #expect(snapshot.app.chats[0].modelID == old.id)
        #expect(snapshot.app.projects.first?.id == project.id)
        #expect(rows.first?["id"] as? String == schedule.uuidString)
        #expect(rows.first?["modelID"] as? String == old.id.uuidString)
        let memory = try #require(snapshot.legacy.fields["memory"])
        let notes = try #require(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(memory)) as? [[String: String]])
        #expect(notes.first?["value"] == "Preserve memory")
        #expect(snapshot.app.settings.defaultModelID == old.id)
        #expect(snapshot.app.settings.reviewModelID == old.id)
        #expect(snapshot.app.settings.preference == "Preserve this preference")
        #expect(snapshot.app.cloudConnections?.first?.id == cloud.id)
        #expect(try host.apiKey(for: cloud.id) == "fixture-key")
        #expect(snapshot.app.models.first?.contextLength == 32_768)
        #expect(snapshot.app.models.first?.keepLoaded == true)
        #expect(snapshot.app.chatModels.isEmpty)
        #expect(snapshot.runs.map(\.id) == [pending])
        #expect(snapshot.runs.first?.status == .waiting)
        #expect(snapshot.runs.first?.inputMessageID == draft.id)
        let data = try AppJSON.encoder().encode(snapshot.legacy.tasks)
        let archived = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(archived.first { $0["id"] as? String == completed.uuidString }?["result"] as? String == "Original result")
        // The retired record stays byte-for-value intact outside the queue.
        #expect(archived.first { $0["id"] as? String == retired.uuidString }?["status"] as? String == "queued")
        #expect(snapshot.chatState.tasks.map(\.id) == [pending])
        #expect(snapshot.chatState.projects.map(\.id) == [project.id])
        let wire = try #require(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(snapshot.chatState)) as? [String: Any])
        #expect((wire["schedules"] as? [Any])?.isEmpty == true)
        #expect(try await migrated.store.claimQueuedReply() == nil)
        await #expect(throws: Abort.self) { try await migrated.resumeTask(pending) }

        let restarted = try await AidesService(host: host)
        #expect(await restarted.store.snapshot().app.revision == snapshot.app.revision)
        let mlx = ModelProfile(name: "Verified fixture profile", kind: .mlx, endpoint: "", model: "fixture",
                               supportsVision: false, downloadAvailable: true)
        try await restarted.store.update { $0.app.models.append(mlx) }
        let peer = try await restarted.pair(code: host.createInvite(), name: "Paired client")
        let rebound = try await restarted.rebindTaskModel(pending, to: mlx.id, deviceID: peer.deviceID)
        let task = try #require(rebound.tasks.first { $0.id == pending })
        #expect(task.modelID == mlx.id && task.status == .waiting)
        let after = await restarted.store.snapshot()
        let afterData = try AppJSON.encoder().encode(after.legacy.tasks)
        let unchanged = try #require(try JSONSerialization.jsonObject(with: afterData) as? [[String: Any]])
        #expect(unchanged.first { $0["id"] as? String == completed.uuidString }?["modelID"] as? String == old.id.uuidString)
    }
}
