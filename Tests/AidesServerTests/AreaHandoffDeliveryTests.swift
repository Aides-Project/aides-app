import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffDeliveryTests {
    @Test func duplicateSubmissionsSurviveRestartAndRefuseChangedContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let first = PairedDevice(name: "First")
        let second = PairedDevice(name: "Second")
        let model = ModelProfile(name: "Test", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Source", role: .task)
        let other = Chat(title: "Other", role: .task)
        try await service.store.update { state in
            state.app.devices = [first, second]
            state.app.models = [model]
            state.app.chats = [chat, other]
            state.revise()
        }
        let key = UUID()
        let original = NewMessage(text: "A synthetic message", modelID: model.id, approveCloud: false,
                                  cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                  toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: key)
        let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let result = try await service.message(in: chat.id, input: original, deviceID: first.id)
                    return try #require(result.tasks.first?.inputMessageID)
                }
            }
            var ids = Set<UUID>()
            for try await id in group { ids.insert(id) }
            return ids
        }
        #expect(ids == [ChatSubmission.messageID(device: first.id, chat: chat.id, request: key)])
        let saved = try #require(StateStore<ServerState>.readExisting(directory: root))
        #expect(saved.runs.count == 1)
        #expect(saved.app.chats.first?.messages.count == 1)
        #expect(try saved.acceptedSubmission(key, digest: TaskBasis.fingerprint(original), chatID: chat.id, deviceID: first.id))
        let changed = NewMessage(text: "Different instruction", modelID: model.id, approveCloud: false,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: key)
        await #expect(throws: (any Error).self) {
            _ = try await service.message(in: chat.id, input: changed, deviceID: first.id)
        }
        #expect(await service.store.snapshot().app.revision == saved.app.revision)
        _ = try await service.message(in: chat.id, input: original, deviceID: second.id)
        _ = try await service.message(in: other.id, input: original, deviceID: first.id)
        #expect(await service.store.snapshot().runs.count == 3)
        try await service.store.update { $0.app.devices = [second] }
        await #expect(throws: (any Error).self) {
            _ = try await service.message(in: chat.id, input: original, deviceID: first.id)
        }
    }

    @Test func inboxIsLazyPersistentProjectScopedAndIndependentOfTitles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = Area(name: "Work", icon: .folder, sortOrder: 0)
        let other = Area(name: "Travel", icon: .airplane, sortOrder: 1)
        let project = Project(name: "Alpha", areaID: work.id)
        let existing = Chat(title: "来自其他领域", role: .task, areaID: work.id)
        var seed = ServerState()
        seed.workspaceID = UUID()
        seed.app.areas = [work, other]
        seed.app.projects = [project]
        seed.app.chats = [existing]
        let store = try StateStore(directory: root, defaultState: seed)
        try await store.update { state in
            let explicit = try state.handoffDestination(area: work.id, project: nil, preferred: existing.id, chinese: true)
            #expect(state.app.chats[explicit].id == existing.id)
            #expect(state.handoffs == nil)
            #expect(throws: (any Error).self) {
                _ = try state.handoffDestination(area: other.id, project: project.id, preferred: nil, chinese: true)
            }
            #expect(throws: (any Error).self) {
                _ = try state.handoffDestination(area: work.id, project: project.id, preferred: existing.id, chinese: true)
            }
        }
        let chats = try await withThrowingTaskGroup(of: UUID.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await store.update { state in
                        let index = try state.handoffDestination(area: work.id, project: nil, preferred: nil, chinese: true)
                        state.revise()
                        return state.app.chats[index].id
                    }
                }
            }
            var result = Set<UUID>()
            for try await id in group { result.insert(id) }
            return result
        }
        #expect(chats.count == 1 && !chats.contains(existing.id))
        var restored = try #require(StateStore<ServerState>.readExisting(directory: root))
        let current = try restored.handoffDestination(area: work.id, project: nil, preferred: nil, chinese: false)
        let inbox = restored.app.chats[current]
        #expect(inbox.title == "来自其他领域" && inbox.awaitsAutomaticTitle != true && chats.contains(inbox.id))
        let scoped = try restored.handoffDestination(area: work.id, project: project.id, preferred: nil, chinese: false)
        #expect(restored.app.chats[scoped].id != inbox.id && restored.app.chats[scoped].projectID == project.id)
        restored.app.chats[current].archivedAt = .now
        #expect(throws: (any Error).self) {
            _ = try restored.handoffDestination(area: work.id, project: nil, preferred: inbox.id, chinese: true)
        }
        #expect(restored.app.chats.count == 3)
        let fresh = try restored.handoffDestination(area: work.id, project: nil, preferred: nil, chinese: false)
        #expect(restored.app.chats[fresh].id != inbox.id && restored.app.chats[fresh].title == "From other Areas")
        #expect(restored.handoffs?.destinations.count == 2)
    }
}
