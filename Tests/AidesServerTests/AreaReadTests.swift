import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AreaReadTests {
    private struct Fixture {
        let workspace = UUID()
        let owner = PairedDevice(name: "Fixture A")
        let peer = PairedDevice(name: "Fixture B")
        let work = Area(name: "工作", icon: .book, sortOrder: 0)
        let travel = Area(name: "旅行", icon: .book, sortOrder: 1)
        let project: Project
        let chat: Chat
        var state = ServerState()
        let audit = ReadAudit(.init(workspace: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        var gateway: OperationGateway { OperationGateway(registry: audit.registry) }

        init() {
            project = Project(name: "同名项目", areaID: travel.id)
            chat = Chat(title: "旅行", role: .task, projectID: project.id)
            let twin = Project(name: "同名项目", areaID: work.id)
            state.workspaceID = workspace
            state.contextRevision = 0
            state.app.devices = [owner, peer]
            state.app.areas = [travel, work]
            state.app.projects = [project, twin]
            state.app.chats = [chat]
            let notes = [
                ContextNote(scope: .project(project.id), topic: "Z", value: "例会 · 当前项目"),
                ContextNote(scope: .project(twin.id), topic: "A", value: "例会 · 外部项目"),
                ContextNote(scope: .area(work.id), topic: "B", value: "例会 · 工作领域"),
                ContextNote(scope: .global, topic: "例会", value: "password: test-only"),
                ContextNote(scope: .global, topic: "例会", value: "已过期")
            ]
            for note in notes { state.context.notes[note.id] = note }
            state.context.notes[notes[4].id]?.expires = .distantPast
        }

        var caller: WorkspaceCaller { .page(device: owner.id, draft: OptionsRequest(chat)) }

        func input(_ cursor: String? = nil, query: String = "例会", area: UUID? = nil) -> WorkspaceSearchRequest {
            WorkspaceSearchRequest(workspace: workspace, draft: OptionsRequest(chat), query: query,
                                   area: area, kind: .memory, cursor: cursor, limit: 1)
        }

        mutating func run(question: String = "查看例会", cloudLookup: Bool? = nil,
                          localLookup: Bool? = nil, messageOnly: Bool = false) throws -> ContextRequest {
            let connection = cloudLookup.map { _ in CloudConnection(method: .openAIKey, isEnabled: true) }
            let model = ModelProfile(name: "Synthetic", kind: connection == nil ? .mock : .openAI,
                endpoint: "", model: "fixture", hasCredential: connection != nil, connectionID: connection?.id)
            state.app.models = [model]
            state.app.cloudConnections = connection.map { [$0] }
            let message = Message(question, role: .user)
            state.app.chats[0].messages.append(message)
            var task = Run(chatID: chat.id, input: message, modelID: model.id, authority: .frozen(cutoff: 0),
                           approvedCloud: connection != nil)
            task.status = .running
            state.runs = [task]
            var request = ContextRequest(scope: try state.resolve(chat), deviceID: owner.id, taskID: task.id,
                origin: message.id, modelID: model.id, connectionID: connection?.id, credentialRevision: nil,
                preferenceRevision: 0, cutoff: 0)
            if let lookup = cloudLookup ?? localLookup {
                var selection = TurnSelection(revision: 0)
                selection.modelID = model.id
                selection.connectionID = connection?.id
                selection.lookup = lookup
                if messageOnly {
                    selection.messageOnly = true
                    selection.preferenceRevision = request.preferenceRevision
                }
                request.selection = selection
            }
            request.attemptID = UUID()
            try request.freeze(work: task, model: model, in: state)
            state.context.requests[task.id] = request
            return request
        }
    }

    @Test(arguments: ["area", "project", "chat", "global", "noLookup", "messageOnly", "private", "linked", "medical",
                      "medicalTopic", "bareWord", "passwordTopic", "assignedValue", "splitCredential",
                      "identity", "candidate", "expired", "later"])
    func cloudDiscoveryOfASingleInScopeFactDoesNotGrantAmbientMemory(_ mode: String) async throws {
        var f = Fixture()
        let scope: ContextScope = switch mode {
        case "project": .project(f.project.id)
        case "chat": .chat(f.chat.id)
        case "global": .global
        default: .area(f.travel.id)
        }
        var note = ContextNote(scope: scope, topic: "例会", value: "例会 · 周五上午")
        note.eligible = mode != "private"
        switch mode {
        case "linked": note.source = UUID()
        case "medical": note.value += " medical record 888"
        case "medicalTopic": note.topic = "medical record"
        case "bareWord": note.value += " password"
        case "passwordTopic": note.topic = "password"
        case "assignedValue": note.value += " password: fixture-value"
        case "splitCredential": note.topic = "password:"
        case "identity": note.value += " SSN 000-12-3456"
        case "candidate": note.status = .candidate
        case "expired": note.expires = .distantPast
        case "later": note.revision = 1
        default: break
        }
        f.state.context.notes = [note.id: note]
        let isolated = mode == "messageOnly"
        let pin = try f.run(cloudLookup: mode != "noLookup" && !isolated, messageOnly: isolated)
        // Topics are user text. A credential assignment can still straddle topic and value.
        let allowed = ["area", "project", "chat", "global", "noLookup", "medical", "medicalTopic",
                       "bareWord", "passwordTopic"].contains(mode)
        if mode == "identity" { #expect(note.modelContentLevel == .sensitive) }
        if mode == "assignedValue" || mode == "splitCredential" { #expect(note.modelContentLevel == .credential) }
        let (_, catalog) = try f.gateway.runCatalog(for: pin, in: f.state, local: false, checking: nil)
        #expect(catalog.notes.isEmpty)
        #expect(pin.basis?.notes.isEmpty == true)
        #expect((pin.basis?.workspaceRead?.hasSearchTargets == true) == allowed)
        #expect(!f.audit.recorded.contains { $0.action == "search_workspace" || $0.action == "read_workspace" })
        if isolated {
            #expect(pin.basis?.workspaceRead == nil)
            await #expect(throws: OperationGateway.Denied.self) {
                try await f.gateway.searchWorkspace(f.input(), caller: .run(pin), in: f.state)
            }
            return
        }
        let page = try await f.gateway.searchWorkspace(f.input(), caller: .run(pin), in: f.state)
        #expect(page.total == (allowed ? 1 : 0))
        if allowed {
            let source = try #require(page.hits.first?.source)
            #expect(source.id == note.id && !source.localOnly && page.hits.first?.title == note.topic)
            #expect(try await f.gateway.readWorkspace(source, caller: .run(pin), in: f.state) == note.value)
        } else {
            #expect(page.hits.isEmpty)
        }
    }

    @Test func everySourceHasExactlyOneHostAdapter() {
        let registered = WorkspaceAdapters.all.flatMap { $0.kinds }
        #expect(Set(registered) == Set(WorkspaceSourceKind.allCases))
        #expect(registered.count == WorkspaceSourceKind.allCases.count)
    }

    @Test func rankAfterAuthorizationAndBindPagesToCallerAndResultSet() async throws {
        var f = Fixture()
        let page = try await f.gateway.searchWorkspace(f.input(), caller: f.caller, in: f.state)
        #expect(page.total == 3 && page.hits.count == 1)
        let first = try #require(page.hits.first)
        #expect(first.source.area == f.travel.id && first.source.project == f.project.id)
        let cursor = try #require(page.nextCursor)
        let second = try await f.gateway.searchWorkspace(f.input(cursor), caller: f.caller, in: f.state)
        #expect(second.hits.first?.source.area == f.work.id)
        let scoped = try await f.gateway.searchWorkspace(f.input(area: f.work.id), caller: f.caller, in: f.state)
        #expect(scoped.total == 2)
        let other = WorkspaceCaller.page(device: f.peer.id, draft: OptionsRequest(f.chat))
        await #expect(throws: (any Error).self) {
            try await f.gateway.searchWorkspace(f.input(cursor), caller: other, in: f.state)
        }
        for input in [f.input(cursor + "x"), f.input(cursor, area: f.work.id), f.input(cursor, query: "例会 "),
                      f.input(query: " "), f.input(query: "password: synthetic")] {
            await #expect(throws: (any Error).self) {
                try await f.gateway.searchWorkspace(input, caller: f.caller, in: f.state)
            }
        }
        f.state.context.notes.removeValue(forKey: first.source.id)
        await #expect(throws: (any Error).self) {
            try await f.gateway.searchWorkspace(f.input(cursor), caller: f.caller, in: f.state)
        }
    }

    @Test func authenticatedLocatorPinsWorkspaceOwnerObjectAndRestrictions() async throws {
        var f = Fixture()
        let page = try await f.gateway.searchWorkspace(f.input(), caller: f.caller, in: f.state)
        let source = try #require(page.hits.first?.source)
        let json = try AppJSON.encoder().encode(source.location)
        #expect(!String(decoding: json, as: UTF8.self).contains("例会"))
        #expect(try AppJSON.decoder().decode(SourceLocation.self, from: json).workspaceSource == source)
        try f.state.validateWorkspaceSource(source)
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(source.unsigned) }
        let encoded = try AppJSON.encoder().encode(source)
        let fields = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for (field, replacement) in [("area", f.work.id.uuidString as Any), ("position", "other" as Any),
                                      ("localOnly", false as Any), ("version", 777 as Any)] {
            var altered = fields
            altered[field] = replacement
            let forged = try AppJSON.decoder().decode(WorkspaceSource.self, from: JSONSerialization.data(withJSONObject: altered))
            #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(forged) }
        }
        let wrong = WorkspaceSearchRequest(workspace: UUID(), draft: OptionsRequest(f.chat), query: "例会")
        await #expect(throws: (any Error).self) {
            try await f.gateway.searchWorkspace(wrong, caller: f.caller, in: f.state)
        }
        let fake = OptionsRequest(Chat(title: "", role: .task, areaID: f.work.id, id: f.chat.id))
        await #expect(throws: (any Error).self) {
            try await f.gateway.readWorkspace(source, caller: .page(device: f.owner.id, draft: fake), in: f.state)
        }
        var other = f.state
        other.workspaceSourceKey = WorkspaceSourceAuth.newKey()
        #expect(throws: (any Error).self) { try other.validateWorkspaceSource(source) }
        var ambiguous = f.state
        ambiguous.app.projects.append(Project(name: "Duplicate ID", areaID: f.work.id, id: f.project.id))
        #expect(throws: (any Error).self) { try ambiguous.validateWorkspaceSource(source) }
        f.state.app.projects[0].areaID = f.work.id
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(source) }
    }

    @Test func runningAttemptCannotInheritLaterGrantsOrImpersonateAnOlderRun() async throws {
        var f = Fixture()
        let pin = try f.run(localLookup: true)
        try #require(pin.basis?.workspaceRead?.hasSearchTargets == true)
        let later = ContextNote(scope: .area(f.work.id), value: "例会 · 后来新增")
        f.state.context.notes[later.id] = later
        let page = try await f.gateway.searchWorkspace(f.input(), caller: .run(pin), in: f.state)
        #expect(page.total == 3)
        let hit = try #require(page.hits.first)
        #expect(try await f.gateway.readWorkspace(hit.source, caller: .run(pin), in: f.state) == "例会 · 当前项目")
        var fake = ContextRequest(scope: pin.scope, deviceID: f.peer.id, taskID: pin.taskID, origin: pin.origin,
            modelID: pin.modelID, connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: pin.cutoff,
            selection: pin.selection, attemptID: pin.attemptID, basisVersion: pin.basisVersion, basis: pin.basis)
        await #expect(throws: (any Error).self) {
            try await f.gateway.searchWorkspace(f.input(), caller: .run(fake), in: f.state)
        }
        fake = pin
        fake.basis?.workspaceRead = nil
        f.state.context.requests[pin.taskID] = fake
        await #expect(throws: (any Error).self) {
            try await f.gateway.searchWorkspace(f.input(), caller: .run(fake), in: f.state)
        }
    }

    @Test(arguments: ["你好", "查看例会"])
    func localDirectoryIsAvailableWithoutImplicitSearchUnlessIsolated(_ question: String) async throws {
        for lookup in [nil, false, true] as [Bool?] {
            var f = Fixture()
            let pin = try f.run(question: question, localLookup: lookup)
            #expect(pin.basis?.defaultTools == true && pin.basis?.workspaceRead?.hasSearchTargets == true)
            _ = try f.gateway.runCatalog(for: pin, in: f.state, local: true, checking: nil)
            #expect(!f.audit.recorded.contains { $0.action == "search_workspace" || $0.action == "read_workspace" })
            let page = try await f.gateway.searchWorkspace(f.input(), caller: .run(pin), in: f.state)
            #expect(page.total == 3)
            #expect(!f.audit.recorded.contains { $0.action == "read_workspace" })
            let source = try #require(page.hits.first?.source)
            for policy in [nil, 1, 2] as [Int?] {
                var stale = pin
                stale.basis?.selectionPolicy = policy
                var legacy = f.state
                legacy.context.requests[pin.taskID] = stale
                await #expect(throws: StorageError.self) {
                    try await f.gateway.readWorkspace(source, caller: .run(stale), in: legacy)
                }
            }
        }
        var f = Fixture()
        let isolated = try f.run(question: question, localLookup: false, messageOnly: true)
        #expect(isolated.basis?.workspaceRead == nil)
        await #expect(throws: OperationGateway.Denied.self) {
            try await f.gateway.searchWorkspace(f.input(), caller: .run(isolated), in: f.state)
        }
    }
}

extension AreaReadTests {
    @Test func citationsUseTheFrozenSourceAndCannotSilentlyFollowAnEdit() async throws {
        var f = Fixture()
        let pin = try f.run(localLookup: true)
        let page = try await f.gateway.searchWorkspace(f.input(area: f.work.id), caller: .run(pin), in: f.state)
        let source = try #require(page.hits.first?.source)
        var trace = ContextTrace()
        trace.sources = [ContextCitation(id: "R1", kind: .reference, location: source.location, label: "工作")]
        f.state.context.traces[pin.taskID] = trace
        f.state.runs[0].status = .completed
        let current = try f.gateway.trace(pin.taskID, device: f.peer.id, in: f.state)
        #expect(current.sources.first?.location.workspaceSource == source)
        guard case let .workspace(verified, draft) = try f.gateway.resolveCitation(pin.taskID, key: "R1",
            device: f.peer.id, in: f.state) else { Issue.record("Expected workspace citation"); return }
        let caller = WorkspaceCaller.page(device: f.peer.id, draft: draft)
        let text = try await f.gateway.readWorkspace(verified, caller: caller, in: f.state)
        #expect(text.contains("例会"))
        f.state.context.notes[source.id]?.value = "Changed without advancing version"
        #expect(try f.gateway.trace(pin.taskID, device: f.peer.id, in: f.state).sources.isEmpty)
        await #expect(throws: (any Error).self) {
            try await f.gateway.readWorkspace(verified, caller: caller, in: f.state)
        }
    }

    @Test func pairedHTTPRejectsForgedCallersPreservesReferencesOnRestartAndChecksRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                         "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await AidesService(host: host)
        let a = try await service.pair(code: host.createInvite(), name: "Synthetic A")
        let b = try await service.pair(code: host.createInvite(), name: "Synthetic B")
        let work = Area(name: "Work", icon: .book, sortOrder: 0)
        let note = ContextNote(scope: .area(work.id), topic: "Appointment", value: "Friday briefing")
        let draft = OptionsRequest(Chat(title: "Home", role: .task))
        let id = try await service.store.update { state in
            state.app.areas = [work]
            state.context.notes[note.id] = note
            state.revise()
            return state.workspaceID
        }
        let workspace = try #require(id)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func post(_ path: String, _ input: Data, token: String) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                let request = Request(application: app, method: .POST, url: URI(string: "/api/v1/context/" + path),
                    headers: headers, collectedBody: ByteBuffer(bytes: input), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            let draftBody = try AppJSON.encoder().encode(draft)
            let options = try await post("options", draftBody, token: a.token)
            let decoded = try AppJSON.decoder().decode(ContextOptions.self, from: #require(options.body.data))
            #expect(decoded.supportsWorkspaceSearch == true)
            #expect(!decoded.items.contains { $0.id == note.id })
            let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Friday", kind: .memory)
            let body = try AppJSON.encoder().encode(input)
            #expect(try await post("search", body, token: Host.token()).status == .unauthorized)
            var forged = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            forged["caller"] = "agent"
            let fake = try JSONSerialization.data(withJSONObject: forged)
            #expect(try await post("search", fake, token: a.token).status == .badRequest)
            let reply = try await post("search", body, token: a.token)
            #expect(reply.headers.first(name: .cacheControl) == "no-store")
            let page = try AppJSON.decoder().decode(WorkspaceSearchPage.self, from: #require(reply.body.data))
            let source = try #require(page.hits.first?.source)
            #expect(source.id == note.id && source.area == work.id)
            let preview = try AppJSON.encoder().encode(WorkspacePreviewRequest(draft: draft, source: source))
            let path = "preview/\(source.id)/\(source.version)"
            let read = try await post(path, preview, token: b.token)
            #expect(try AppJSON.decoder().decode(ContextEvidence.self, from: #require(read.body.data)).text == note.value)
            #expect(try await post(path + "1", preview, token: b.token).status == .conflict)
            let reopened = try StateStore(directory: host.directory, defaultState: ServerState())
            let restored = await reopened.snapshot()
            try restored.validateWorkspaceSource(source)
            let key = try #require(restored.workspaceSourceKey)
            let snapshot = try AppJSON.encoder().encode(restored.chatState(for: b.deviceID))
            #expect(!String(decoding: snapshot, as: UTF8.self).contains(key.base64EncodedString()))
            _ = try await service.revoke(b.deviceID, deviceID: a.deviceID)
            #expect(try await post(path, preview, token: b.token).status == .unauthorized)
            #expect(try await post("search", body, token: b.token).status == .unauthorized)
            #expect(try await post(path, preview, token: a.token).status == .ok)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
