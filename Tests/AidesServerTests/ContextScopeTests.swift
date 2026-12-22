import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ContextScopeTests {
    @Test func auxiliaryRequestsHaveNoAmbientMemoryOrSkills() throws {
        #expect(ContextPurpose.reply.allowed.count == 7)
        #expect(!ContextPurpose.lookup.allowed.contains(.memory))
        for purpose in [ContextPurpose.title, .summary, .extraction, .review] {
            #expect(purpose.allowed.isDisjoint(with: [.skill, .reference, .memory]))
        }
        let id = UUID()
        let block = ContextBlock(.reference, citation: "R1", label: "Page 1", text: "Only evidence")
        let data = try AppJSON.encoder().encode(block)
        #expect(!String(decoding: data, as: UTF8.self).contains(id.uuidString))
        #expect(try AppJSON.decoder().decode(ContextBlock.self, from: data) == block)
    }
}

extension ContextScopeTests {
    @Test func fourPathsFollowActualProjectAndRejectForgery() throws {
        var state = ServerState()
        state.workspaceID = UUID()
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        state.app.areas = [area]
        let project = Project(name: "A")
        state.app.projects = [project]
        let home = Chat(title: "Home", role: .task)
        #expect(try state.resolve(home).path == [.global, .chat(home.id)])
        let direct = Chat(title: "In Area", role: .task, areaID: area.id)
        #expect(try state.resolve(direct).path == [.global, .area(area.id), .chat(direct.id)])
        var chat = Chat(title: "Legacy", role: .task, projectID: project.id)
        let before = try state.resolve(chat)
        #expect(before.path == [.global, .project(project.id), .chat(chat.id)])
        state.app.projects[0].areaID = area.id
        #expect(try state.resolve(chat).path == [.global, .area(area.id), .project(project.id), .chat(chat.id)])
        #expect(try state.resolve(chat) != before)
        chat.areaID = UUID()
        #expect(throws: (any Error).self) { try state.resolve(chat) }
    }

    @Test func legacyMigrationIsIdempotentAndPrivateRowsSurviveRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try Host(environment: ["AIDES_DATA_DIR": directory.path])
        let empty = try AppJSON.decoder().decode(LegacyWorkspaceValue.self, from: AppJSON.encoder().encode(AppState()))
        let legacy = LegacyWorkspaceValue.object([
            "app": empty, "replyMessages": .array([]), "tokenOwners": .object([:]),
            "memory": .array([.object([
                "id": .string(UUID().uuidString), "key": .string("old"), "value": .string("PRIVATE"),
                "scope": .string("?"), "source": .string("fixture"), "sensitivity": .string("cloudAllowed"),
                "updatedAt": .string("2026-01-01T00:00:00Z")
            ])])
        ])
        _ = try StateStore(directory: directory, defaultState: legacy)
        let service = try await AidesService(host: host)
        let id = UUID()
        let workspace = try await service.store.update { state in
            var trace = ContextTrace()
            trace.omissions = ["PRIVATE-TRACE"]
            state.context.traces[id] = trace
            return state.workspaceID
        }
        let reopened = try await AidesService(host: host)
        let restored = await reopened.store.snapshot()
        #expect(workspace != nil && workspace == restored.workspaceID)
        let archived = try #require(restored.legacy.fields["memory"])
        let memory = try #require(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(archived)) as? [[String: String]])
        #expect(memory.first?["scope"] == "?" && memory.first?["value"] == "PRIVATE")
        #expect(restored.context.traces[id]?.omissions == ["PRIVATE-TRACE"])
        #expect(!String(decoding: try AppJSON.encoder().encode(restored.chatState), as: UTF8.self).contains("PRIVATE"))
        #expect(!String(decoding: try AppJSON.encoder().encode(restored), as: UTF8.self).contains("PRIVATE-TRACE"))
    }
}

extension ContextScopeTests {
    @Test func confirmCorrectForgetAndRejectStaleEdits() throws {
        var state = ServerState()
        let device = PairedDevice(name: "Owner")
        state.app.devices = [device]
        state.contextRevision = 0
        var note = ContextNote(scope: .global, topic: "offline", value: "offline launch")
        note.status = .candidate
        try state.editMemory(.init(0, .save(note)), device: device.id)
        note = try #require(state.memorySettings.notes.first)
        note.status = .confirmed
        try state.editMemory(.init(1, .save(note)), device: device.id)
        var stale = state
        #expect(throws: (any Error).self) { try stale.editMemory(.init(1, .forget(note.id)), device: device.id) }
        note = try #require(state.memorySettings.notes.first)
        note.value = "offline restart"
        try state.editMemory(.init(2, .save(note)), device: device.id)
        #expect(state.memorySettings.notes.first?.value == "offline restart")
        try state.editMemory(.init(3, .forget(note.id)), device: device.id)
        #expect(state.memorySettings.notes.isEmpty)
        let secret = ContextNote(scope: .global, value: "password: do not store")
        #expect(throws: (any Error).self) { try state.editMemory(.init(4, .save(secret)), device: device.id) }
    }
}

extension ContextScopeTests {
    @Test func localRefinementOnlyProposesVerbatimDecisionsWhileAuthorized() throws {
        var state = ServerState()
        state.workspaceID = UUID()
        state.contextRevision = 0
        let model = ModelProfile(name: "fixture", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let device = PairedDevice(name: "Fixture")
        state.app.models = [model]
        state.app.devices = [device]
        var chat = Chat(title: "Fixture", role: .task)
        let message = Message("Check this. Keep offline support.", role: .user)
        chat.messages.append(message)
        var item = Run(chatID: chat.id, input: message, modelID: model.id, authority: .revision(cutoff: 0))
        item.status = .completed
        chat.messages.append(Message("Confirmed.", role: .assistant, id: item.id))
        state.app.chats = [chat]
        state.runs = [item]
        state.context.requests[item.id] = ContextRequest(scope: try state.resolve(chat), deviceID: device.id, taskID: item.id,
            origin: message.id, modelID: model.id, connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: 0)
        state.context.requests[item.id]?.attemptID = UUID()
        let request = try #require(state.context.requests[item.id])
        let turn = try Policy().resolveTurn(request, text: message.text, selected: nil, cloud: false,
                                            sender: .init(family: .book), in: state)
        state.context.requests[item.id]?.deviceTurn = turn
        state.devices = DeviceBoard()
        state.devices?.turns = [turn]
        state.indexCompletedTurn(item)
        #expect(LocalRefinement(item.id, state: state) == nil)
        state.refinementModelID = model.id
        let pass = try #require(LocalRefinement(item.id, state: state))
        for input in [pass.input, ChatTitleGeneration.context(for: message)] {
            #expect(input.blocks.isEmpty && input.currentMessage.text == message.text)
            let text = try input.reviewableText()
            #expect(!text.contains("Device scope") && !text.contains("MacBook") && !text.contains("Initiator D1"))
        }
        pass.apply(#"{"decision":"Invented"}"#, to: &state)
        #expect(state.memorySettings.notes.isEmpty)
        pass.apply(#"{"decision":"Keep offline support."}"#, to: &state)
        let saved = try #require(state.memorySettings.notes.first)
        #expect(saved.status == .candidate && saved.scope == .chat(chat.id))
        try state.editMemory(.init(0, .forget(saved.id)), device: device.id)
        pass.apply(#"{"decision":"Keep offline support."}"#, to: &state)
        #expect(state.memorySettings.notes.isEmpty)
    }
}
