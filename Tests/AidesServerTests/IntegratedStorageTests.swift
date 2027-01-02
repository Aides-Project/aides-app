import AidesCore
import AidesExecution
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct IntegratedStorageTests {
    enum Clear: String, CaseIterable, Sendable { case aboutMe, homeHistory, projectAccess }

    // Inspect the persisted header, not the permission version normalized at open.
    private func disk(_ service: AidesService, id: UUID, version: Int, cleared: Bool = false) async throws -> Data {
        struct Header: Decodable { let schemaVersion: Int }
        let key = "aboutMe:" + id.uuidString
        let marker = Data("OrchidPrivate".utf8)
        return try await service.store.inspect { _, tx in
            let data = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            #expect(try AppJSON.decoder().decode(Header.self, from: data).schemaVersion == version)
            #expect(data.range(of: marker) == nil)
            let details = try #require(try tx.rows("SELECT payload FROM context_v1 WHERE key=?", [.text(key)]).first)
            #expect((details.range(of: marker) == nil) == cleared)
            let other = try tx.rows("SELECT payload FROM context_v1 WHERE key<>?", [.text(key)])
            #expect(other.allSatisfy { $0.range(of: marker) == nil })
            return data
        }
    }

    // Matches HomeStorageTests. Supply the pre-Home, pre-AboutMe executable explicitly.
    private func legacyInspection(_ f: OperationFixture, reason: String?) throws {
        guard let binary = ProcessInfo.processInfo.environment["AIDES_HOME_LEGACY_HOST"] else { return }
        let path = try #require(realpath(f.service.host.directory.path, nil))
        defer { free(path) }
        let old = Process()
        old.executableURL = URL(fileURLWithPath: binary).standardizedFileURL
        old.arguments = ["workspace-identity", "inspect"]
        old.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": f.root.path, "HOME": f.root.path,
            "CFFIXED_USER_HOME": f.root.path, "AIDES_DATA_DIR": String(cString: path),
            "AIDES_MODEL_CACHE_DIR": f.root.appending(path: "weights").path]
        old.standardOutput = FileHandle.nullDevice
        let output = Pipe()
        old.standardError = output
        try old.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        old.waitUntilExit()
        guard let reason else {
            #expect(old.terminationStatus == 0, "Legacy inspection of an untouched workspace failed")
            return
        }
        #expect(old.terminationStatus != 0)
        #expect(message.contains(reason), "Prior host inspection: \(message.prefix(200))")
    }

    @Test(arguments: [false, true], [false, true])
    func oldReaderAndPairedReopen(_ personal: Bool, _ home: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let id = try #require(await f.service.store.snapshot().workspaceID)
        if personal {
            let edit = AboutMeEdit(workspace: id, field: .preferredName, revision: 0, action: .set("OrchidPrivate"))
            try await f.service.store.update { try $0.seedLegacyDetail(edit, device: f.peer) }
        }
        if home {
            var pause = HomeAgentAction(workspaceID: id, action: .settings)
            pause.settings = try await f.service.homeSnapshot(f.owner).settings
            pause.settings?.enabled = false
            _ = try await f.service.homeAction(pause, device: f.owner)
        }
        let before = await f.service.store.snapshot()
        try legacyInspection(f, reason: home ? "Update Aides" : personal ? "Unsupported context schema" : nil)
        let fresh = try await AidesService(host: f.service.host)
        let reopened = await fresh.store.snapshot()
        #expect(reopened.workspaceID == id && reopened.schemaVersion == before.schemaVersion)
        #expect(reopened.homeAgent?.settings.enabled == (home ? false : nil))
        #expect(try reopened.aboutMe(workspace: id, device: f.owner).preferredName.value == (personal ? "OrchidPrivate" : nil))
        #expect((reopened.context.details != nil) == personal)
        let chat = try #require(reopened.app.chats.first { $0.id == f.chat.id })
        #expect(chat.messages.isEmpty)
        let input = NewMessage(text: "Summarize the agenda.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await fresh.message(in: chat.id, input: input, deviceID: f.peer)
        let reply = try #require(try await fresh.store.claimQueuedReply())
        let current = await fresh.store.snapshot()
        let base = try ChatContextPreparation.prepare(work: reply.run, model: f.model, snapshot: current)
        let pin = try #require(current.context.requests[reply.run.id])
        var session = try await TurnSession(pin, latest: fixedState(current), work: reply.run, model: f.model,
            registry: ComponentRegistry(workspace: fresh.host.directory), base: base)
        let context = try session.plan(.reply, model: f.model).input
        #expect(try !context.reviewableText().contains("OrchidPrivate"))
        #expect(context.currentMessage.text == input.text)
    }

    @Test(arguments: Clear.allCases)
    func pairedApprovalAndPausedHomeSurviveIndependentChanges(_ clear: Clear) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let id = try #require(await service.store.snapshot().workspaceID)
        let name = AboutMeEdit(workspace: id, field: .preferredName, revision: 0, action: .set("OrchidPrivate"))
        try await service.store.update { try $0.seedLegacyDetail(name, device: f.owner) }
        _ = try await disk(service, id: id, version: 8)
        if clear == .aboutMe { try legacyInspection(f, reason: "Unsupported context schema") }

        var ask = HomeAgentAction(workspaceID: id, action: .ask)
        ask.conversationID = UUID()
        ask.question = "Are there any pending decisions?"
        let asked = try await service.homeAction(ask, device: f.owner)
        var stop = HomeAgentAction(workspaceID: id, action: .settings)
        stop.settings = asked.settings
        stop.settings?.enabled = false
        _ = try await service.homeAction(stop, device: f.owner)
        _ = try await disk(service, id: id, version: 10)

        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["notes.md"]), mode: .ask)
        let run = tool.claim.run.id
        let file = f.folder.appending(path: "notes.md")
        let command = try tool.edit("notes.md", "Approved text", new: true)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let pending = try await service.store.routedEditResult(run, device: f.owner).summary
        let review = try #require(pending.reviews.first)
        let approve = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
            fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
        let receipt = try await service.store.routedEditResult(run, device: f.owner, command: .decide(approve)).summary
        try #require(receipt.files.map(\.status) == [.verified])
        let before = await service.store.snapshot()
        let history = try #require(before.homeAgent?.conversations)
        try #require(history.count == 1 && history.first?.value.id == ask.conversationID)
        let data = try await disk(service, id: id, version: 15)
        if clear == .aboutMe {
            try legacyInspection(f, reason: "Update Aides")
            #expect(try await disk(service, id: id, version: 15) == data)
            let rows = try before.workspaceRows()
            var damaged = try AppJSON.decoder().decode(ServerState.self, from: data)
            damaged.homeAgent = nil
            #expect(throws: StorageError.self) { try damaged.restoreRows(rows) }
            var missing = try AppJSON.decoder().decode(ServerState.self, from: data)
            #expect(throws: StorageError.self) { try missing.restoreRows(rows.filter { !$0.key.hasPrefix("aboutMe:") }) }
        }

        let reopened = try await AidesService(host: service.host)
        let restored = await reopened.store.snapshot()
        #expect(restored.schemaVersion == 9 && restored.editRevisions == before.editRevisions)
        #expect(restored.homeAgent?.settings.enabled == false && restored.homeAgent?.conversations == history)
        #expect(try await reopened.homeSnapshot(f.owner).conversations.isEmpty)
        #expect(try restored.aboutMe(workspace: id, device: f.peer).preferredName.value == "OrchidPrivate")
        let prior = try await reopened.store.routedEditResult(run, device: f.peer).summary
        #expect(prior.reviews.isEmpty && prior.revision == receipt.revision)
        #expect(prior.files.map(\.status) == [.verified] && prior.files.first?.operation == review.id)
        switch clear {
        case .aboutMe:
            let erase = AboutMeEdit(workspace: id, field: .preferredName, revision: 1, action: .clear)
            try await reopened.store.update { try $0.editAboutMe(erase, device: f.peer) }
        case .homeHistory:
            _ = try await reopened.homeAction(.init(workspaceID: id, action: .clear), device: f.owner)
        case .projectAccess:
            // End the queued reply before removing its grant. Keep the revision tombstone.
            _ = try await reopened.cancelTask(run, deviceID: f.peer)
            let previous = try #require(restored.editRevisions?[f.project.id])
            try await reopened.store.update { state in
                try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                    previous: previous, root: nil, access: nil, workspace: reopened.host.directory)
                state.revise()
            }
        }

        let final = try await AidesService(host: service.host)
        _ = try await disk(final, id: id, version: clear == .projectAccess ? 11 : 15, cleared: clear == .aboutMe)
        let state = await final.store.snapshot()
        let preference = try state.aboutMe(workspace: id, device: f.owner).preferredName
        #expect(preference.value == (clear == .aboutMe ? nil : "OrchidPrivate"))
        #expect(preference.revision == (clear == .aboutMe ? 2 : 1))
        #expect(state.homeAgent?.settings.enabled == false)
        #expect(state.homeAgent?.conversations == (clear == .homeHistory ? [] : history))
        #expect(try String(contentsOf: file, encoding: .utf8) == "Approved text")
        if clear == .projectAccess {
            #expect(state.editFolders?[f.project.id] == nil)
            #expect(state.editRevisions?[f.project.id] != nil && state.editRevisions != before.editRevisions)
            await #expect(throws: (any Error).self) { try await final.store.routedEditResult(run, device: f.owner) }
        } else {
            #expect(state.editRevisions == before.editRevisions)
            let result = try await final.store.routedEditResult(run, device: f.owner).summary
            #expect(result.revision == receipt.revision && result.reviews.isEmpty)
            #expect(result.files.map(\.status) == [.verified] && result.files.first?.operation == review.id)
        }
    }
}

extension IntegratedStorageTests {
    @Test(arguments: [false, true])
    func repeatedWordingDoesNotFenceOlderWriters(_ repeated: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("The workshop uses badge KH78.", answer: "Noted.")
        let last = try await chat.reply("What badge is in use?", peer: true,
                                        answer: repeated ? "The badge is KH78." : "No badge was specified.")
        let task = last.claim.run.id
        let current = await f.service.store.snapshot()
        #expect(!current.context.taskStorage.required)
        try legacyInspection(f, reason: nil)
        let fresh = try await AidesService(host: f.service.host)
        let state = await fresh.store.snapshot()
        #expect(!state.context.taskStorage.required)
        let shown = try state.currentChatDocument(chatID: f.chat.id, device: f.peer)
        #expect(shown.entries.count == 4 && shown.entries[0].text == first.plan.input.currentMessage.text)
        #expect(shown.entries.last?.text == state.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == task }?.text)
    }

    @Test func legacyCopyOnlyFenceIsRetiredWithoutDroppingTaskHistory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let origin = try await chat.reply("Badge 731.", answer: "Saved.")
        let copy = try await chat.reply("Repeat it.", answer: "Badge 731.")
        let saved = await f.service.store.snapshot()
        let id = copy.claim.run.id
        let key = "request:" + id.uuidString
        let parent = origin.claim.run.id
        let revision = try #require(saved.context.traces[parent]?.completedAtRevision)
        let digest = LocalImport.digest(Data("\(id)\(parent):\(origin.claim.origin):\(revision)".utf8))
        try await f.service.store.auxiliary { _, tx in
            typealias Object = [String: Any]
            let payload = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            var header = try #require(JSONSerialization.jsonObject(with: payload) as? Object)
            header["schemaVersion"] = ServerState.taskSchema
            let upgraded = try JSONSerialization.data(withJSONObject: header)
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(upgraded)])
            let raw = try #require(try tx.rows("SELECT payload FROM context_v1 WHERE key=?", [.text(key)]).first)
            var record = try #require(JSONSerialization.jsonObject(with: raw) as? Object)
            record["echoOrigins"] = [parent.uuidString]
            record["echoDigest"] = digest
            let change = try JSONSerialization.data(withJSONObject: record)
            try tx.write("UPDATE context_v1 SET payload=? WHERE key=?", [.blob(change), .text(key)])
        }
        let inspect = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        #expect(inspect.context.requests[id] != nil)
        let fresh = try await AidesService(host: f.service.host)
        try await fresh.store.inspect { live, tx in
            #expect(!live.context.taskStorage.required)
            let row = try #require(try tx.rows("SELECT payload FROM context_v1 WHERE key=?", [.text(key)]).first)
            #expect(!String(decoding: row, as: UTF8.self).contains("echoOrigins"))
        }
        let opened = try await AidesService(host: f.service.host)
        let state = await opened.store.snapshot()
        #expect(state.context.requests[id] != nil)
        #expect(try state.currentChatDocument(chatID: f.chat.id, device: f.peer).entries.count == 4)
        var protected = state
        protected.schemaVersion = ServerState.taskSchema
        let bytes = try AppJSON.encoder().encode(protected)
        var missing = try AppJSON.decoder().decode(ServerState.self, from: bytes)
        let records = try state.workspaceRows()
        #expect(throws: StorageError.self) { try missing.restoreRows(records) }
    }
}
