import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffDeliveryTests {
    @Test func duplicateSubmissionsSurviveRestartAndRefuseChangedContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "workspace")
        let service = try await AidesService(host: Host(environment: [
            "AIDES_DATA_DIR": directory.path, "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ]))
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
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: directory))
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
        var restored = try #require(try StateStore<ServerState>.readExisting(directory: root))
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

    @Test(arguments: [true, false])
    func twoClientsCannotDuplicateDeliveryOrReauthorizeTheSource(_ selectLater: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let local = ModelProfile(name: "Target", kind: .mock, endpoint: "", model: "target")
        let provider = CloudConnection(method: .qwenKey, isEnabled: true, modelCount: 1, credentialRevision: 7)
        let cloud = ModelProfile(name: "Source", kind: .qwen, endpoint: "", model: "synthetic",
                                 hasCredential: true, connectionID: provider.id)
        let chat = Chat(title: "Home", role: .task)
        let device = f.manager.id
        try await store.update { state in
            try state.editAutomation(.object(f.request), device: f.creator.id)
            state.app.chats.append(chat)
            state.app.models = [local, cloud]
            state.app.cloudConnections = [provider]
            state.app.settings.defaultModelID = selectLater ? nil : local.id
            state.revise()
        }
        let input = NewMessage(text: "Pause rule Test", modelID: cloud.id, approveCloud: true,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: .legacyLookup(cloud, in: await store.snapshot()), requestID: UUID())
        _ = try await f.service.message(in: chat.id, input: input, deviceID: device)
        let claim = try #require(try await store.claimQueuedReply())
        let before = await store.snapshot()
        let cursor = try await f.service.bootstrap(deviceID: f.creator.id).cursor
        let proposal = try await gateway.ruleHandoff(claim: claim, in: before)
        async let first = gateway.deliverHandoff(proposal, claim: claim, store: store)
        async let retry = gateway.deliverHandoff(proposal, claim: claim, store: store)
        let (id, another) = try await (first, retry)
        #expect(id == another)
        let delivered = await store.snapshot()
        #expect(delivered.app.revision == before.app.revision + 1)
        #expect(delivered.handoffs?.records.count == 1)
        #expect(delivered.components.rules == before.components.rules)
        #expect(delivered.context.calls.isEmpty)
        // A new conversation invalidates the projection, not the still valid
        // journal cursor. The paired client must bootstrap the whole new chat.
        let delta = try await f.service.changes(after: cursor, deviceID: f.creator.id, timeout: .zero)
        #expect(!delta.reset && delta.commits.count == 1)
        let commit = try #require(delta.commits.first)
        #expect(commit.invalidate && commit.revision == delivered.app.revision)
        let record = try #require(delivered.handoffs?.records[id])
        let peer = try await f.service.bootstrap(deviceID: f.creator.id)
        #expect(peer.cursor == delta.cursor && peer.state.revision == delivered.app.revision)
        let received = try #require(peer.state.chats.first(where: { $0.id == record.targetChatID }))
        #expect(received.messages.map(\.id) == [record.targetMessageID])
        let original = try #require(delivered.app.chats.first(where: { $0.id == chat.id }))
        let target = try #require(delivered.app.chats.first(where: { $0.id == record.targetChatID }))
        #expect(original.messages.map(\.role) == [.user, .assistant])
        #expect(original.messages.last?.id == claim.run.id && record.sourceTaskID == claim.run.id)
        #expect(target.messages.map(\.role) == [.user])
        #expect(target.messages.first?.text.contains("Test") == false)
        #expect(delivered.runs.first?.status == .completed && delivered.runs.first?.approvedCloud == true)
        #expect(record.status == (selectLater ? .needsModel : .delivered))
        var altered = proposal
        altered.searchRevision = Int.max
        let different = altered
        await #expect(throws: (any Error).self) {
            _ = try await gateway.deliverHandoff(different, claim: claim, store: store)
        }
        if selectLater {
            #expect(delivered.runs.count == 1 && delivered.context.requests[record.targetTaskID] == nil)
            var lost = delivered
            lost.handoffs?.records[id] = nil
            let targetIndex = try #require(lost.app.chats.firstIndex { $0.id == record.targetChatID })
            #expect(throws: (any Error).self) {
                try lost.admitHandoff(record, target: targetIndex, confirmed: nil)
            }
            #expect(lost.runs.count == 1 && lost.context.requests[record.targetTaskID] == nil)
            await #expect(throws: (any Error).self) {
                _ = try await gateway.startHandoff(id, deviceID: UUID(), modelID: local.id,
                                                  approveCloud: false, store: store)
            }
            _ = try await f.service.selectChatModel(local.id, in: target.id, deviceID: f.creator.id)
            async let one = gateway.startHandoff(id, deviceID: f.creator.id, modelID: local.id,
                                                 approveCloud: false, store: store)
            async let two = gateway.startHandoff(id, deviceID: device, modelID: local.id,
                                                 approveCloud: false, store: store)
            let (a, b) = try await (one, two)
            #expect(a == record.targetTaskID && b == a)
        }
        let queued = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        #expect(queued.runs.count == 2 && queued.runs.last?.status == .queued)
        let pin = try #require(queued.context.requests[record.targetTaskID])
        #expect(pin.deviceID == device && pin.scope.areaID == f.binding.area)
        #expect(pin.modelID == local.id && pin.basis?.approvedCloud == false && pin.connectionID == nil)
        #expect(pin.basis?.workspaceRead == nil && pin.selection?.handoffChatID == nil)
        let next = try #require(try await store.claimQueuedReply())
        var verified = await store.snapshot()
        #expect(try verified.checkedHandoff(for: next).id == id)
        await #expect(throws: (any Error).self) {
            _ = try await gateway.ruleHandoff(claim: next, in: queued)
        }
        #expect(throws: (any Error).self) { try verified.updateHandoff(for: next.run.id, status: .completed) }
        var changed = verified
        changed.bindings?[0].generation = UUID()
        #expect(throws: (any Error).self) { _ = try changed.checkedHandoff(for: next) }
        verified.app.devices.removeAll { $0.id == device }
        #expect(throws: (any Error).self) { _ = try verified.checkedHandoff(for: next) }
    }
}
