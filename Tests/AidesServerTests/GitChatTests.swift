#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct GitChatTests {
    @Test(arguments: ["unborn", "loose", "packed", "detached", "branch", "directory", "symlink"])
    func staleReferenceIsNotReused(_ kind: String) async throws {
        let repo = try Repository()
        defer { repo.remove() }
        if kind != "unborn" { try repo.git("commit", "--allow-empty", "-m", "base") }
        if kind == "packed" { try repo.git("pack-refs", "--all") }
        if kind == "detached" { try repo.git("checkout", "--detach") }
        let snapshot = try await repo.snapshot()
        defer { snapshot.remove() }
        let read = try await GitRead(snapshot: snapshot, alias: "Synthetic", check: {})
        let query = try GitQuery(action: "status", input: .object([:]))
        let result = try await read.read(query)
        let pin = try GitChatPin(read, action: .status, result: result)
        try pin.verify(folder: repo.folder)
        try pin.checkPath(.string("docs/说明.md"), field: "items.path")
        for path in ["/outside", "../other", "a/.GIT/b", "id_rsa", "a/.env", "a\nb", "a\\b", "a\u{202e}b"] {
            #expect(throws: ComponentAdapterError.denied) { try pin.checkPath(.string(path), field: "items.path") }
        }
        let generic = CJ.object(["path":.string("docs/说明.md")])
        let schema = CJ.object(["type":.string("object"),
            "properties":.object(["path":.object(["type":.string("string")])])])
        #expect(try AgentProjection.publicResult(generic) == .object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try ChatCardProjection(generic, fields: ["path"], schema: schema)
        }
        switch kind {
        case "directory":
            let prior = repo.root.appending(path: "previous")
            try FileManager.default.moveItem(at: repo.folder, to: prior)
            try LocalImport.makeDirectory(repo.folder)
            try FileManager.default.moveItem(at: prior.appending(path: ".git"), to: repo.folder.appending(path: ".git"))
        case "symlink":
            let prior = repo.root.appending(path: "previous")
            let refs = repo.folder.appending(path: ".git/refs")
            try FileManager.default.moveItem(at: refs, to: prior)
            try FileManager.default.createSymbolicLink(at: refs, withDestinationURL: prior)
        case "branch":
            try repo.git("checkout", "-b", "other")
        default:
            try repo.git("commit", "--allow-empty", "-m", "advance")
        }
        #expect(throws: (any Error).self) { try pin.verify(folder: repo.folder) }
    }

    private func archive() -> LocalImport {
        let manifest = #"""
        {"id":"synthetic","name":"Synthetic","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"repository","type":"directory"}],"operations":[
         {"id":"status","name":"Status","effects":["read"],"availability":["view","agent"],"resources":["repository"],
          "input":{"type":"object"},"output":{"type":"object","properties":{
          "repository":{"type":"string"},"branch":{"type":"string"},"count":{"type":"integer"},
          "head":{"type":"string"},"clean":{"type":"boolean"},"reason":{"type":"string"},
          "items":{"type":"array",
          "items":{"type":"object","properties":{"path":{"type":"string"},"index":{"type":"string"},
          "worktree":{"type":"string"},"label":{"type":"string"},"previous":{"type":"string"}}}}}},
          "execution":{"adapter":"host","capability":"command","profile":{"id":"git"},"action":"status","version":1}},
         {"id":"diff","name":"Diff","effects":["read"],"availability":["view","agent"],"resources":["repository"],
          "input":{"type":"object","properties":{"path":{"type":"string"}}},"output":{"type":"object",
          "properties":{"path":{"type":"string"},"kind":{"type":"string"},"text":{"type":"string"}}},
          "execution":{"adapter":"host","capability":"command","profile":{"id":"git"},"action":"diff","version":1}}]}
        """#
        let page = #"""
        {"presentationVersion":4,"title":"@l10n:title","layout":[{"type":"text","text":"@l10n:title"}],
         "chat":[{"mode":"summary","connector":"source","operation":"status","layout":"table",
                  "fields":["items.path","items.index","items.worktree","items.previous"]},
                 {"mode":"summary","connector":"source","operation":"diff","layout":"text","fields":["path","kind","text"]}]}
        """#
        return LocalImport(source: "test", files: ["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8), "views/panel.json":Data(page.utf8),
            "locales/en.json":Data(#"{"title":"Repository"}"#.utf8)])
    }

    private func install(_ repo: Repository, _ f: OperationFixture, _ registry: ComponentRegistry,
                         operations: [String] = ["status", "diff"]) async throws -> (UUID, UUID) {
        try LocalImport.makeDirectory(registry.data)
        let area = try #require(f.chat.areaID)
        let package = archive()
        return try await f.service.store.update { state -> (UUID, UUID) in
            var board = DeviceBoard()
            board.host = f.owner
            board.profiles = [DeviceProfile(f.owner, alias: "Host")]
            state.devices = board
            try registry.install(package, state: &state)
            let id = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[id]]
            state.contextRevision = state.contextRevision ?? 0
            let token = UUID()
            try JSONEncoder().encode(["path":repo.folder.path]).write(to: registry.data.appending(path:token.uuidString + ".directory"))
            try state.saveBinding(.object(["installation":.string(id), "area":.id(area), "kind":.string("connector"),
                "entry":.string("source"), "resources":.array([.string("repository")]), "directoryToken":.id(token),
                "operations":.array(operations.map(CJ.string))]), registry:registry)
            let binding = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation":.string(id), "area":.id(area), "kind":.string("view"),
                "entry":.string("panel"), "connector":.id(binding)]), registry:registry)
            return (binding, try #require(state.bindings?.last?.id))
        }
    }

    @Test func ordinaryReadBeyondThirtyTwoPreviewsIsTemporaryAndBoundToAttempt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let repo = try Repository()
        defer { repo.remove() }
        for n in 1...33 {
            try repo.write("file\(n).txt", "local-diff-marker-\(n)\n")
        }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let (binding, _) = try await install(repo, f, registry, operations: ["diff"])
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.approved = [binding]
        let input = NewMessage(text: "Review each of the 33 diffs.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let pin = try #require(initial.context.requests[task])
        try #require(pin.permitsContinuedPlanning && pin.basis?.namedFile == nil)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: registry, base: base, componentStore: service.store, componentHost: service.host)
        let prompt = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let operation = try #require(turn.catalog.operations.first { $0.binding.id == binding && $0.id == "diff" })
        let range = try #require(prompt.range(of: operation.handle + "-[0-9A-Fa-f]{8}", options: .regularExpression))
        let reads = (1...33).map { n in
            #"{"op":"read_operation","handle":"\#(prompt[range])","input":{"path":"file\#(n).txt"}}"#
        }
        let start = Date()
        let batch = #"{"requests":[\#(reads.joined(separator: ",")),\#(reads[32])]}"#
        _ = try await turn.evaluate(batch, latest: latest)
        #expect(turn.reads == 33)
        let state = await latest()
        let previews = try #require(state.context.gitPreviews[task])
        try #require(previews.count == 33)
        let item = try #require(previews.first { $0.value.excerpt.contains("local-diff-marker-33") })
        try item.value.validate(request: pin, operation: operation, state: state)
        #expect(!state.agentReceipts(task).contains { $0.1["status"] == .string("excerpt") })
        let marker = Data("local-diff-marker".utf8)
        let rows = try state.workspaceRows()
        #expect(!rows.values.contains { $0.range(of: marker) != nil })
        #expect(try state.workspaceSnapshot().range(of: marker) == nil)
        let first = try #require(previews.values.map(\.expires).min())
        let last = try #require(previews.values.map(\.expires).max())
        #expect(first >= start.addingTimeInterval(300) && last <= Date().addingTimeInterval(300))
        var swept = state
        #expect(GitChatPreview.expire(task: task, in: &swept, now: first) != nil)
        #expect(swept.context.gitPreviews[task]?.count == 32)
        #expect(GitChatPreview.expire(task: task, in: &swept, now: last) == nil)
        #expect(swept.context.gitPreviews[task] == nil)
        #expect(swept.context.pendingChatCards[task]?.isEmpty != false)
        _ = try await service.cancelTask(task, deviceID: f.owner)
        #expect(await latest().context.gitPreviews[task] == nil)
        await #expect(throws: (any Error).self) {
            try await item.value.pin.savePreview(item.value.excerpt, request: pin, binding: operation.binding,
                key: item.key, location: item.value.location, store: service.store)
        }
    }

    @Test func gitSelectionPreservesPathBytesAcrossRestart() throws {
        let nfc = "Caf\u{E9}.txt", nfd = "Cafe\u{301}.txt"
        #expect(nfc == nfd && !nfc.utf8.elementsEqual(nfd.utf8))
        for (name, other) in [(nfc, nfd), (nfd, nfc)] {
            // Reopen an existing persisted file grant. The chat no longer
            // constructs a grant by guessing a file path from the question.
            let encoded = try JSONEncoder().encode(CJ.object([
                "digest": .string(LocalImport.digest(Data(name.precomposedStringWithCanonicalMapping.utf8))),
                "gitPathDigest": .string(LocalImport.digest(Data(name.utf8))),
                "repositoryStatus": .bool(false)
            ]))
            let reopened = try JSONDecoder().decode(TaskBasis.NamedFile.self, from: encoded)
            let query = try GitQuery(action: "diff", input: .object(["path": .string(other)]))
            #expect(reopened.matchesGitPath(name))
            #expect(!reopened.matchesGitPath(query.paths[0]))
            #expect(reopened.matches(other)) // Ordinary directory spelling remains normalization-insensitive.
            let payload = try JSONDecoder().decode(CJ.self, from: encoded)
            var legacy = try #require(payload.objectValue)
            legacy["gitPathDigest"] = nil
            let restored = try JSONDecoder().decode(TaskBasis.NamedFile.self, from: JSONEncoder().encode(legacy))
            #expect(!restored.matchesGitPath(name))
        }
    }

    @Test func literalRepositoryReadCannotCreatePermission() async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let (binding, _) = try await install(repo, f, registry)
        let snapshot = await f.service.store.snapshot()
        let cloud = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "test", connectionID: UUID())
        let question = "Check the diff for one.txt."
        for (text, selected, model) in [(question, false, f.model), (question, true, cloud),
                ("Check the diff for folder/one.txt.", true, f.model),
                ("Check the diff for one.txt and two.txt.", true, f.model),
                (question + " Do not use any tools.", true, f.model),
                (question + " Don't read it yet.", true, f.model)] {
            var state = snapshot
            let user = Message(text, role: .user)
            var chat = f.chat
            chat.messages.append(user)
            state.app.chats = [chat]
            let work = Run(chatID: chat.id, input: user, modelID: model.id,
                           authority: .frozen(cutoff: state.app.revision), approvedCloud: !model.kind.isLocal)
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = model.id
            choice.lookup = true
            choice.approved = selected ? [binding] : []
            var request = ContextRequest(scope: try state.resolve(chat), deviceID: f.owner, taskID: work.id,
                origin: user.id, modelID: model.id, connectionID: model.connectionID,
                credentialRevision: nil, preferenceRevision: 0, cutoff: state.app.revision, selection: choice)
            try request.freeze(work: work, model: model, in: state)
            let basis = try #require(request.basis)
            let explicit = selected && model.kind.isLocal
            #expect(basis.namedFile == nil)
            #expect(basis.selectedConnectors == (explicit ? [binding] : nil))
            #expect(basis.notes.isEmpty && basis.documents.isEmpty && basis.workspaceRead != nil)
            let source = try #require(state.bindings?.first { $0.id == binding })
            let pack = try #require(state.installed?[source.component])
            let actions = try ComponentContextRead.available(source, package:pack, state:state, basis:basis, offset:0)
            #expect(actions.map(\.id) == (model.kind.isLocal ? ["status","diff"] : []))
            #expect(actions.allSatisfy { $0.explicit == explicit })
            #expect(basis.permitsAreaTool(binding) == model.kind.isLocal)
            #expect(state.agentReceipts(work.id).isEmpty)
            var changed = state
            changed.components.settings[binding] = .object(["operations": .array([])])
            #expect(try ComponentContextRead.available(source, package:pack, state:changed,
                                                        basis:basis, offset:0).isEmpty)
        }
    }

    enum RepositoryScope: CaseIterable { case ordinary, lookup, messageOnly }

    @Test(arguments: [false, true], RepositoryScope.allCases)
    func discoveryPreservesEachRepositoryGrant(_ selectSibling: Bool, _ scope: RepositoryScope) async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        let (id, page) = try await install(repo, f, registry)
        var selected = [UUID]()
        let sibling = selectSibling ? try Repository() : nil
        defer { sibling?.remove() }
        if let sibling {
            let path = sibling.folder.path
            let other = try await f.service.store.update { state -> UUID in
                let original = try #require(state.bindings?.first { $0.id == id })
                let token = UUID()
                try JSONEncoder().encode(["path":path]).write(to:registry.data.appending(path:token.uuidString + ".directory"))
                return try state.saveBinding(.object(["installation":.string(original.component), "area":.id(original.area),
                    "kind":.string("connector"), "entry":.string("source"), "resources":.array([.string("repository")]),
                    "directoryToken":.id(token), "operations":.array([.string("status")])]),registry:registry,device:f.owner)
            }
            selected = [other]
        }
        let before = await f.service.store.snapshot()
        let route = try #require(ChatModelRoute(f.model, in: before.app))
        var choice = TurnSelection(revision:before.contextRevision ?? 0)
        choice.preferenceRevision = before.app.settings.preferenceRevision
        let isolated = scope == .messageOnly
        choice.lookup = scope == .lookup
        choice.modelID = f.model.id
        if isolated { choice.messageOnly = true }
        else { choice.approved = selected }
        let input = NewMessage(text:"Read status and the diff for one.txt.",modelID:f.model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:choice,expectedRoute:route,requestID:UUID())
        _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let gateway = OperationGateway(registry:registry)
        let (_, catalog) = try gateway.runCatalog(for:pin,in:state,local:true,checking:nil)
        let basis = try #require(pin.basis)
        let ids = Set([id] + selected)
        #expect(basis.defaultTools == !isolated)
        #expect((basis.bindings[page.uuidString] != nil) == !isolated)
        #expect(Set(catalog.operations.map(\.binding.id)) == (isolated ? [] : ids))
        #expect(Set(basis.selectedConnectors ?? []) == (isolated ? [] : Set(selected)))
        #expect(catalog.operations.allSatisfy { $0.explicit == selected.contains($0.binding.id) })
        #expect(state.agentReceipts(claim.run.id).isEmpty)

        // Stop at the host boundary. Neither a sibling's selection nor
        // discovery can add an operation to either repository's grant.
        for target in ids {
            let binding = try #require(state.bindings?.first { $0.id == target })
            for name in ["status","diff"] {
                let args = name == "status" ? CJ.object([:]) : .object(["path":.string("one.txt")])
                let reached = Mutex<[UUID]>([])
                let delivery = ComponentDelivery(testHostHandler: { request in
                    #expect(request.action == name && request.input == args)
                    reached.withLock { $0.append(request.binding.id) }
                    throw ComponentAdapterError.denied
                })
                await #expect(throws:(any Error).self) {
                    try await gateway.invokeAgent(store:f.service.store,request:pin,binding:binding,
                        operation:name,input:args,host:f.service.host,delivery:delivery)
                }
                // Both repositories offer status; only the original grants diff.
                let allowed = name == "diff" ? target == id : target == (selected.first ?? id)
                #expect(reached.withLock { $0 } == (!isolated && allowed ? [target] : []))
            }
        }
    }

    @Test(arguments: [false, true])
    func diffOnlyDoesNotGrantRepositoryStatus(_ archived: Bool) async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let (id, page) = try await install(repo, f, registry, operations: archived ? ["status","diff"] : ["diff"])
        if archived {
            // A legacy file ticket has only connector stamps in its bindings map.
            try await f.service.store.update { state in
                var view = try #require(state.bindings?.first { $0.id == page })
                view.enabled = false
                try state.bind(view)
            }
        }
        try repo.write("one.txt", "allowed")
        try repo.write("other.txt", "not selected by the legacy grant")
        var choice = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.approved = [id]
        let input = NewMessage(text: "Check the diff for one.txt.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: choice)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        if archived {
            // Recreate the narrower persisted ceiling independently of the
            // message. The current connector itself grants both operations.
            try await f.service.store.update { state in
                var saved = try #require(state.context.requests[claim.run.id])
                let digest = LocalImport.digest(Data("one.txt".utf8))
                let bytes = try JSONEncoder().encode(CJ.object(["digest":.string(digest),
                    "gitPathDigest":.string(digest),"repositoryStatus":.bool(false)]))
                saved.basis?.namedFile = try JSONDecoder().decode(TaskBasis.NamedFile.self,from:bytes)
                saved.basis?.lookupScope = .namedDocument
                saved.basis?.recall = .excluded
                // A named ticket may not also retain an ordinary v3 catalog.
                #expect(throws: StorageError.self) { try saved.validateFormat() }
                saved.basis?.workspaceRead = nil
                saved.basis?.ordinaryToolsVersion = nil
                saved.basis?.hostToolOffer = nil
                try saved.validateFormat()
                state.context.requests[claim.run.id] = saved
            }
        }
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let gateway = OperationGateway(registry: registry)
        let (_, catalog) = try gateway.runCatalog(for: pin, in: state, local: true, checking: nil)
        #expect(catalog.operations.map(\.id) == ["diff"])
        let binding = try #require(state.bindings?.first { $0.id == id })
        await #expect(throws: (any Error).self) {
            try await gateway.invokeAgent(store: f.service.store, request: pin, binding: binding,
                                          operation: "status", input: .object([:]), host: f.service.host)
        }
        if archived {
            await #expect(throws:(any Error).self) {
                try await gateway.invokeAgent(store:f.service.store,request:pin,binding:binding,operation:"diff",
                    input:.object(["path":.string("other.txt")]),host:f.service.host)
            }
        }
        let diff = try await gateway.invokeAgent(store:f.service.store,request:pin,binding:binding,operation:"diff",
            input:.object(["path":.string("one.txt")]),host:f.service.host)
        #expect(diff["path"] == .string("one.txt"))
    }

    @Test(arguments: ["status", "diff"], [false, true])
    func localTurnReadAndNavigation(_ name: String, _ discovery: Bool) async throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("one.txt", "before\n")
        try repo.git("add", "--", "one.txt")
        try repo.git("commit", "-m", "base")
        try repo.write("one.txt", "middle\n")
        try repo.git("add", "--", "one.txt")
        try repo.write("one.txt", "synthetic new line\n")
        try repo.write("other.txt", "unrelated\n")
        try repo.git("add", "--", "other.txt")
        try repo.write("other.txt", "unrelated change\n")
        try repo.write(".env", "do not disclose")
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let (binding, page) = try await install(repo, f, registry)
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.lookup = discovery
        choice.modelID = f.model.id
        choice.approved = [binding]
        let input = NewMessage(text: "Check repository status and diff for one.txt", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let pin = try #require(initial.context.requests[task])
        if !discovery {
            let basis = try #require(pin.basis)
            let grants = try #require(basis.operationGrants)
            #expect(Set(basis.bindings.keys) == [binding.uuidString, page.uuidString])
            #expect(Array(grants.keys) == [binding.uuidString])
            #expect(basis.defaultTools && basis.selectedConnectors == [binding] && basis.workspaceRead != nil)
        }
        let context = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model, registry: registry,
            base: context, componentStore: service.store, componentHost: service.host)
        let prompt = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let operation = try #require(turn.catalog.operations.first { $0.binding.id == binding && $0.id == name })
        if name == "diff" {
            let gateway = OperationGateway(registry: registry)
            await #expect(throws: (any Error).self) {
                try await gateway.invokeAgent(store: service.store, request: pin, binding: operation.binding,
                    operation: name, input: .object(["path": .string("../other.txt")]), host: service.host)
            }
        }
        let range = try #require(prompt.range(of: operation.handle + "-[0-9A-Fa-f]{8}", options: .regularExpression))
        let args = name == "status" ? "{}" : #"{"path":"one.txt"}"#
        let command = #"{"requests":[{"op":"read_operation","handle":"\#(prompt[range])","input":\#(args)}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        #expect(observation.verified == 1)
        let staged = await latest()
        #expect(staged.context.gitPreviews[task]?.count == 1)
        #expect(!staged.agentReceipts(task).contains { $0.1["status"] == .string("excerpt") })
        let checkpoint = try turn.evidence()
        var restored = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: registry, base: context, componentStore: service.store, componentHost: service.host,
            delivery: .init(testHostHandler: { _ in
                Issue.record("Restoring a read must never execute Git again")
                throw ComponentAdapterError.denied
            }))
        try await restored.restore(checkpoint, latest: latest)
        let plan = try turn.plan(.reply, model: f.model)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        #expect(state.context.gitPreviews[task] == nil)
        #expect(try state.workspaceRows()["cards:" + task.uuidString] == nil)
        let id = try #require(try state.temporaryChatCardIDs(task: task, device: f.owner).first)
        let card = try state.chatCard(task: task, id: id, device: f.owner)
        #expect(card.expires != nil && card.action == nil && card.page == page)
        #expect(try state.temporaryChatCardIDs(task: task, device: f.peer).isEmpty)
        #expect(throws: (any Error).self) { try state.chatCard(task: task, id: id, device: f.peer) }
        if name == "diff" {
            #expect(card.rows.first?["path"] == .string("one.txt"))
            #expect(card.rows.first?["text"]?.text.contains("+synthetic new line") == true)
        } else {
            let row = try #require(card.rows.first { $0["items.path"] == .string("one.txt") })
            #expect(row["items.index"] == .string("M") && row["items.worktree"] == .string("M"))
            #expect(card.rows.contains { $0["items.path"] == .string("[sensitive]") && $0["items.previous"] == .string("") })
        }
        #expect(try state.chatCardDestination(task: task, id: id, device: f.owner, index: 0) == .object(["view":.id(page)]))
        var rebound = state
        let original = try #require(rebound.bindings?.first { $0.id == page })
        try rebound.bind(original)
        #expect(throws: (any Error).self) { try rebound.chatCardDestination(task: task, id: id, device: f.owner, index: 0) }
        try repo.git("commit", "-m", "advance")
        #expect(throws: (any Error).self) { try state.chatCard(task: task, id: id, device: f.owner) }
        #expect(throws: (any Error).self) { try state.chatCardDestination(task: task, id: id, device: f.owner, index: 0) }
        #expect(try state.temporaryChatCardIDs(task: task, device: f.owner).isEmpty)
    }
}
#endif
