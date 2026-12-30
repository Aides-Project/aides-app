import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MemoryWorkspaceAreaReadTests {
    private struct Fixture {
        var state = ServerState()
        let workspace = UUID()
        let owner = PairedDevice(name: "A")
        let second = PairedDevice(name: "B")
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        let travel = Area(name: "Travel", icon: .book, sortOrder: 1)
        let project: Project
        let home = Chat(title: "Home", role: .task)
        let user = Message("例会安排周二", role: .user)
        let task: Run
        let gateway = OperationGateway(registry: .init(workspace: FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString)))

        init() {
            let project = Project(name: "Quarterly", areaID: area.id)
            self.project = project
            var chat = Chat(title: "Work items", role: .task, projectID: project.id)
            var run = Run(chatID: chat.id, input: user, modelID: UUID())
            run.status = .completed
            task = run
            chat.messages = [user, Message("例会定在下午两点", role: .assistant, id: run.id),
                             Message("例会系统", role: .system), Message("例会草稿", role: .user)]
            state.workspaceID = workspace
            state.contextRevision = 0
            state.app.revision = 5
            state.app.devices = [owner, second]
            state.app.areas = [area, travel]
            state.app.projects = [project, Project(name: "Quarterly", areaID: travel.id)]
            state.app.chats = [chat, home]
            state.runs = [run]
            var trace = ContextTrace()
            trace.completedAtRevision = 5
            state.context.traces[run.id] = trace
        }

        var caller: WorkspaceCaller { .page(device: second.id, draft: OptionsRequest(home)) }

        func search(_ kind: WorkspaceSourceKind, area: UUID? = nil) async throws -> [WorkspaceSearchHit] {
            let input = WorkspaceSearchRequest(workspace: workspace, draft: OptionsRequest(home),
                                               query: "例会", area: area, kind: kind)
            let page = try await gateway.searchWorkspace(input, caller: caller, in: state)
            #expect(page.issues.isEmpty)
            return page.hits
        }

        func read(_ source: WorkspaceSource) async throws -> String {
            try await gateway.readWorkspace(source, caller: caller, in: state)
        }

        func access(request: ContextRequest, frozen: [String: String]?, local: Bool) -> WorkspaceReadAccess {
            .init(state: state, gateway: gateway, host: nil, store: nil, scope: request.scope, device: request.deviceID,
                  request: request, local: local, area: nil, kind: nil, frozen: frozen)
        }

        func request() throws -> ContextRequest {
            let chat = Chat(title: "Expense", role: .task, areaID: travel.id)
            return ContextRequest(scope: try state.resolve(chat), deviceID: owner.id, taskID: UUID(), origin: UUID(),
                                  modelID: UUID(), connectionID: nil, credentialRevision: nil, preferenceRevision: 0,
                                  cutoff: state.app.revision)
        }
    }

    @Test func disabledConversationDoesNotOfferAnEmptyPlanningRound() async throws {
        var f = Fixture()
        let request = try f.request()
        func eligible(_ state:ServerState) throws -> Bool {
            try WorkspaceReadBasis(in:state,scope:request.scope).hasSearchTargets
        }
        #expect(try eligible(f.state))
        let change = ContextScope.chat(f.task.chatID)
        try f.state.editMemory(.init(0,.automatic(change,false)),device:f.owner.id)
        #expect(try !eligible(f.state))
        // The user can still select the original in a manual search.
        #expect(try await f.search(.message).count == 2)
        try f.state.editMemory(.init(1,.automatic(change,true)),device:f.owner.id)
        #expect(try eligible(f.state))
        try f.state.editMemory(.init(2,.exclude(f.user.id,true)),device:f.owner.id)
        #expect(try !eligible(f.state))
    }

    @Test func excludingAndRestoringAnExchangeInvalidatesOldSearchResults() async throws {
        var f = Fixture()
        let hits = try await f.search(.message)
        let old = try #require(hits.first?.source)
        try f.state.editMemory(.init(0,.exclude(f.user.id,true)), device: f.owner.id)
        #expect(try await f.search(.message).isEmpty)
        await #expect(throws: (any Error).self) { try await f.read(old) }
        #expect(MemoryWorkspaceAdapter.canReference(f.user.id, in: f.state))
        try f.state.editMemory(.init(f.state.contextRevision ?? 0,.exclude(f.user.id,false)), device: f.second.id)
        await #expect(throws: (any Error).self) { try await f.read(old) }
        let restored = try await f.search(.message)
        #expect(restored.count == hits.count)
        #expect(try await f.read(#require(restored.first?.source)).contains("例会"))
    }

    @Test func homeReadsOnlyConfirmedLiveNotesAndTracksRealProject() async throws {
        var f = Fixture()
        var fact = ContextNote(scope: .project(f.project.id), value: "例会投影")
        fact.eligible = true
        let rule = ContextNote(scope: .area(f.area.id), type: .instruction, value: "例会要求")
        let other = ContextNote(scope: .project(f.state.app.projects[1].id), value: "例会出差")
        var candidate = ContextNote(scope: .global, value: "例会建议")
        candidate.status = .candidate
        var old = candidate
        old.id = UUID()
        old.status = .superseded
        var expired = ContextNote(scope: .global, value: "例会过期")
        expired.expires = .distantPast
        let missing = ContextNote(scope: .chat(UUID()), value: "例会失效")
        for note in [fact, rule, other, candidate, old, expired, missing] { f.state.context.notes[note.id] = note }

        let all = try await f.search(.memory)
        #expect(Set(all.map { $0.source.id }) == Set([fact.id, rule.id, other.id]))
        let hits = try await f.search(.memory, area: f.area.id)
        #expect(Set(hits.map { $0.source.id }) == Set([fact.id, rule.id]))
        let source = try #require(hits.first { $0.source.id == fact.id }?.source)
        #expect(source.project == f.project.id && source.area == f.area.id && !source.localOnly)
        #expect(try await f.read(source) == fact.value)
        f.state.app.projects[0].areaID = f.travel.id
        await #expect(throws: (any Error).self) { try await f.read(source) }
        let moved = try await f.search(.memory, area: f.travel.id)
        #expect(Set(moved.map { $0.source.id }) == Set([fact.id, other.id]))
    }

    @Test func pageUsesCompletedPairAndRejectsReassignmentReplacementAndRevocation() async throws {
        let f = Fixture()
        let hits = try await f.search(.message)
        #expect(Set(hits.map { $0.source.id }) == Set([f.task.id, f.user.id]))
        let source = try #require(hits.first { $0.source.id == f.user.id }?.source)
        #expect(source.chat == f.task.chatID && source.area == f.area.id && source.project == f.project.id)
        #expect(try await f.read(source) == f.user.text)
        for change in ["restricted", "archived", "revoked", "moved", "replaced", "private", "failed", "wrong workspace"] {
            var changed = f
            switch change {
            case "restricted": changed.state.context.traces[f.task.id]?.restricted = true
            case "archived": changed.state.app.chats[0].archivedAt = .now
            case "revoked": changed.state.app.devices = [f.owner]
            case "moved": changed.state.app.projects[0].areaID = f.travel.id
            case "replaced":
                changed.state.app.chats[0].messages[1] = Message("Replacement", role: .assistant, id: f.task.id)
            case "private":
                changed.state.app.chats[0].messages[1] = f.state.app.chats[0].messages[1]
                    .displaying("Hidden", until: .distantFuture)
            case "failed": changed.state.runs[0].status = .failed
            default: changed.state.workspaceID = UUID()
            }
            await #expect(throws: (any Error).self) { try await changed.read(source) }
            if ["restricted", "archived", "private", "failed"].contains(change) {
                #expect(try await changed.search(.message).isEmpty)
                #expect(!MemoryWorkspaceAdapter.canReference(f.user.id, in: changed.state))
                #expect(!MemoryWorkspaceAdapter.canReference(f.task.id, in: changed.state))
            }
        }
    }

    @Test func forgetInvalidatesDerivedNotesAndSummaryWithoutDeletingOriginalPair() async throws {
        var f = Fixture()
        var note = ContextNote(scope: .chat(f.task.chatID), value: "例会摘要", source: f.user.id)
        note.automatic = true
        f.state.context.notes[note.id] = note
        f.state.context.summaries[f.task.id] = .init(chatID: f.task.chatID, user: f.user.id, reply: f.task.id,
                                                   excerpt: note.value, revision: 5)
        let hits = try await f.search(.memory)
        let source = try #require(hits.first?.source)
        #expect(source.chat == f.task.chatID && source.localOnly)
        try f.state.editMemory(.init(0, .forget(note.id)), device: f.owner.id)
        #expect(f.state.context.summaries.isEmpty && f.state.context.notes.isEmpty)
        #expect(try await f.search(.memory).isEmpty)
        await #expect(throws: (any Error).self) { try await f.read(source) }
        #expect(try await f.search(.message).count == 2)
    }

    @Test func freezeLimitsAgentWithoutGrantingHistoryReplay() async throws {
        var f = Fixture()
        let adapter = MemoryWorkspaceAdapter()
        let pin = try f.request()
        let frozen = try adapter.freeze(in: f.state)
        #expect(!f.state.canReplay(f.task, for: pin, local: true))
        let access = f.access(request: pin, frozen: frozen, local: true)
        let result = try await adapter.search("例会", access: access)
        #expect(result.hits.count == 2)
        let source = try #require(result.hits.first { $0.source.id == f.task.id }?.source)
        #expect(try await adapter.read(source, access: access) == "例会定在下午两点")
        let denied = f.access(request: pin, frozen: nil, local: true)
        #expect(try await adapter.search("例会", access: denied).hits.isEmpty)
        await #expect(throws: StorageError.self) { try await adapter.read(source, access: denied) }
        let late = ContextNote(scope: .area(f.area.id), value: "例会新增")
        f.state.context.notes[late.id] = late
        f.state.app.revision += 1
        let revision = f.state.app.revision
        f.state.context.traces[f.task.id]?.completedAtRevision = revision
        let current = f.access(request: pin, frozen: frozen, local: true)
        #expect(try await adapter.search("例会", access: current).hits.isEmpty)
        await #expect(throws: StorageError.self) { try await adapter.read(source, access: current) }
    }

    @Test func forgettingReplyLinkedFactAlsoRetiresOriginalAutomaticSummary() throws {
        var f = Fixture()
        let saved = ContextNote(scope: .chat(f.task.chatID), value: "约定", source: f.task.id)
        var derived = ContextNote(scope: .chat(f.task.chatID), value: "摘要", source: f.user.id)
        derived.automatic = true
        f.state.context.notes = [saved.id: saved, derived.id: derived]
        f.state.context.summaries[f.task.id] = .init(chatID: f.task.chatID, user: f.user.id, reply: f.task.id,
                                                   excerpt: derived.value, revision: 5)
        try f.state.editMemory(.init(0, .forget(saved.id)), device: f.owner.id)
        #expect(f.state.context.notes.isEmpty && f.state.context.summaries.isEmpty)
        #expect(f.state.context.forgotten[f.user.id] == true)
        #expect(f.state.app.chats[0].messages[0] == f.user)
    }

    @Test func cloudOnlySeesEligibleOrdinaryFactsAndNoCredentialsEvenBeyondExcerpt() async throws {
        var f = Fixture()
        var ordinary = ContextNote(scope: .area(f.area.id), value: "例会安排")
        ordinary.eligible = true
        var medical = ContextNote(scope: .global, topic: "诊断", value: "例会病历明细")
        medical.eligible = true
        var sensitive = ContextNote(scope: .global, value: "例会病历明细 护照号：A1234567")
        sensitive.eligible = true
        let privateNote = ContextNote(scope: .global, value: "例会仅本地")
        let secret = ContextNote(scope: .global, value: "例会" + String(repeating: "x", count: 300) + " password: synthetic")
        let badTitle = ContextNote(scope: .global, topic: "token: synthetic", value: "例会")
        for note in [ordinary, medical, sensitive, privateNote, secret, badTitle] { f.state.context.notes[note.id] = note }
        f.state.app.chats[0].messages[1] = Message(secret.value, role: .assistant, id: f.task.id)
        let local = try await f.search(.memory)
        #expect(Set(local.map { $0.source.id }) == Set([ordinary.id, medical.id, sensitive.id, privateNote.id]))
        #expect(try await f.search(.message).isEmpty)
        #expect(ServerState.safeNote(sensitive.value) && !ServerState.safeNote(badTitle.topic))
        let adapter = MemoryWorkspaceAdapter()
        let pin = try f.request()
        let frozen = try adapter.freeze(in: f.state)
        let cloud = f.access(request: pin, frozen: frozen, local: false)
        let results = try await adapter.search("例会", access: cloud)
        #expect(Set(results.hits.map { $0.source.id }) == [ordinary.id, medical.id])
        let allowed = try #require(results.hits.first { $0.source.id == medical.id }?.source)
        #expect(try await adapter.read(allowed, access: cloud) == medical.value)
        f.state.context.notes[medical.id]?.eligible = false
        f.state.context.notes[ordinary.id]?.value = "例会修改"
        let stale = f.access(request: pin, frozen: frozen, local: false)
        #expect(try await adapter.search("例会", access: stale).hits.isEmpty)
        await #expect(throws: StorageError.self) { try await adapter.read(allowed, access: stale) }
    }

    @Test func legacyReferenceOnlyAcceptsUnblockedCompletePair() {
        var f = Fixture()
        f.state.runs = []
        f.state.context.traces = [:]
        #expect(MemoryWorkspaceAdapter.canReference(f.user.id, in: f.state))
        #expect(MemoryWorkspaceAdapter.canReference(f.task.id, in: f.state))
        #expect(!MemoryWorkspaceAdapter.canReference(f.state.app.chats[0].messages[3].id, in: f.state))
        f.state.legacy.blockedIDs.insert(f.task.id)
        #expect(!MemoryWorkspaceAdapter.canReference(f.user.id, in: f.state))
    }
}
