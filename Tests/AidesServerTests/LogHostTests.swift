#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private struct LogFixture {
    let f: OperationFixture
    let source: ComponentBinding
    let view: ComponentBinding
    let widget: ComponentBinding
    let registry: ComponentRegistry
    let chat: Chat
    let url: URL

    static func make(_ f: OperationFixture) async throws -> Self {
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let manifest = #"""
        {"id":"sample","name":"Sample","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"files","name":"Files","entry":"connector/files.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:files"]},
                  {"id":"line","name":"Line","entry":"views/line.json"}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:files"]}]}
        """#
        func op(_ name: String, caller: String = "view", action: String = "read") -> String {
            let output = name == "extract"
                ? #"{"type":"object","properties":{"line":{"type":"integer"},"message":{"type":"string"}}}"#
                : #"{"type":"object","additionalProperties":true}"#
            return #"""
            {"id":"\#(name)","name":"\#(name)","effects":["read"],"availability":["\#(caller)"],
             "resources":["logs"],"input":{"type":"object","additionalProperties":true},
             "output":\#(output),
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1,
             "profile":{"id":"logs.\#(name)"}}}
            """#
        }
        let ops = [op("list", action: "list"), op("page"), op("summary", caller: "widget", action: "list"),
                   op("extract", caller: "agent")]
        let connector = #"""
        {"resources":[{"id":"logs","type":"directory"}],"operations":[\#(ops.joined(separator: ","))]}
        """#
        let view = #"""
        {"title":"Reader","dataSources":[{"id":"files","operation":"list"},{"id":"auto","operation":"page"}],
         "actions":[{"id":"open","operation":"page"}],"layout":[{"type":"text","text":"Test"}]}
        """#
        let card = #"""
        {"title":"Errors","dataSources":[{"id":"counts","operation":"summary"}],
         "layout":[{"type":"list","source":"counts","fields":["errors"]}]}
        """#
        let summary = #"""
        {"presentationVersion":4,"title":"@l10n:title","layout":[{"type":"text","text":"@l10n:title"}],
         "chat":[{"mode":"temporary","connector":"files","operation":"extract","layout":"text","fields":["line","message"]}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "views/line.json":Data(summary.utf8), "locales/en.json":Data(#"{"title":"Log line"}"#.utf8),
            "connector/files.json":Data(connector.utf8),"views/panel.json":Data(view.utf8),"widgets/card.json":Data(card.utf8)])
        let area = try #require(f.chat.areaID)
        let chat = Chat(title: "Sample", role: .area, areaID: area)
        let url = f.root.appending(path: "sample.log")
        try Data("INFO unrelated\nERROR failed to compile\nERROR token=unpublished\n".utf8).write(to: url)
        try LocalImport.makeDirectory(registry.data)
        return try await f.service.store.update { state in
            state.app.chats.append(chat)
            var board = DeviceBoard()
            board.host = f.owner
            board.profiles = [DeviceProfile(f.owner, alias: "Test Host", enabled: true)]
            state.devices = board
            try registry.install(archive, state: &state)
            let id = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[id]]
            state.contextRevision = state.contextRevision ?? 0
            let token = UUID()
            let grant = ComponentFileGrant(pin: try .choose(url, directory: false), actions: ["read"],
                resource: "logs", installation: id, area: area, entry: "files", binding: nil)
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area), "kind": .string("connector"),
                "entry": .string("files"), "resources": .array([.string("logs")]),
                "operations": .array(["list","page","summary","extract"].map(CJ.string)),
                "fileTokens": .object(["source": .id(token)])]), registry: registry)
            let source = try #require(state.bindings?.last)
            func add(_ kind: String, _ entry: String) throws -> ComponentBinding {
                try state.saveBinding(.object(["installation": .string(id), "area": .id(area), "kind": .string(kind),
                    "entry": .string(entry), "connector": .id(source.id)]), registry: registry)
                return try #require(state.bindings?.last)
            }
            return try Self(f: f, source: source, view: add("view","panel"), widget: add("widget","card"),
                            registry: registry, chat: chat, url: url)
        }
    }

    func call(_ name: String, _ input: CJ = .object([:]), auto: Bool = true, peer: Bool = false) async throws -> CJ {
        let page = name == "summary" ? widget : view
        let result = try await f.service.invokePage(.object(["action": .string("invoke"),
            "hostCapabilities": HostCapability.advertisement, "binding": .id(page.id), "version": .int(page.version),
            "area": .id(page.area), "operation": .string(name), "requestID": .id(UUID()),
            "readOnly": .bool(auto), "input": input]), device: peer ? f.peer : f.owner)
        return try #require(result["data"])
    }
}

struct LogHostTests {
    @Test func widgetViewAndPairedDeviceStaySeparate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let log = try await LogFixture.make(f)
        let handle = try #require(try await log.call("list")["items"]?.list.first?["handle"])
        let args = CJ.object(["handle": handle])
        let page = try await log.call("page", args, auto: false)
        #expect(page["items"]?.list.count == 3)
        #expect(!String(decoding: try JSONEncoder().encode(page), as: UTF8.self).contains("unpublished"))
        let widget = try await log.call("summary")
        let row = try #require(widget["items"]?.list.first)
        #expect(row["errors"] == .int(2) && row.objectValue?.count == 2)
        await #expect(throws: ComponentAdapterError.denied) { try await log.call("page", args) }
        let peerHandle = try #require(try await log.call("list", peer: true)["items"]?.list.first?["handle"])
        let peerArgs = CJ.object(["handle": peerHandle])
        let peerPage = try await log.call("page", peerArgs, auto: false, peer: true)
        #expect(peerPage["items"]?.list.count == 3)
        #expect(!String(decoding: try JSONEncoder().encode(peerPage), as: UTF8.self).contains("unpublished"))
        await #expect(throws: ComponentAdapterError.denied) { try await log.call("page", peerArgs, auto: false) }
        await #expect(throws: ComponentAdapterError.denied) { try await log.call("page", args, auto: false, peer: true) }
        try await f.service.store.update { state in
            state.components.widgetLayout = [log.widget.id:.object(["hidden": .bool(true)])]
            state.revise()
        }
        await #expect(throws: ComponentAdapterError.denied) { try await log.call("summary") }
        try await f.service.store.update { state in
            state.components.settings[log.source.id] = nil
            state.revise()
        }
        await #expect(throws: (any Error).self) { try await log.call("page", args, auto: false) }
    }

    @Test(arguments: [true, false], [true, false])
    func selectedReferenceRequiresReviewAndDoesNotPersist(changed: Bool, peer: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let log = try await LogFixture.make(f)
        let handle = try #require(try await log.call("list", peer: peer)["items"]?.list.first?["handle"])
        let rows = try #require(try await log.call("page", .object(["handle": handle]), auto: false, peer: peer)["items"]?.list)
        let token = try #require(rows[1]["reference"]?.stringValue)
        let other = try #require(rows[0]["reference"])
        let latest: @Sendable () async -> ServerState = { await f.service.store.snapshot() }
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.lookup = true
        selection.approved = [log.source.id]
        selection.modelID = f.model.id
        let input = NewMessage(text: "Explain this log line \(token)", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection)
        let origin = peer ? f.peer : f.owner
        _ = try await f.service.message(in: log.chat.id, input: input, deviceID: origin)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await latest().context.requests[task])
        let gateway = OperationGateway(registry: log.registry)
        let operation = try #require(await latest().installed?[log.source.component]?.definition(log.source)?["operations"]?.list.last)
        #expect(!ContentUse.permits(operation, account: nil, basis: pin.basis, explicit: false))
        let cloud = ModelProfile(name:"Cloud", kind:.openAI, endpoint:"", model:"fixture", connectionID:UUID())
        let basis = TaskBasis(target:.init(cloud), method:.openAIKey, reviewer:nil, refiner:nil, refinementEpoch:nil,
            automaticEpochs:[], approvedCloud:true, cloudPreferenceRevision:nil, selectionDigest:"", originDigest:"",
            attachmentDigest:nil, reference:nil, notes:[:], bindings:[:], packages:[:], documents:[:],
            operationGrants:nil, agentVersion:1)
        #expect(!ContentUse.permits(operation, account: nil, basis: basis, explicit: true))
        func invoke(_ value: CJ) async throws -> CJ {
            try await gateway.invokeAgent(store: f.service.store, request: pin, binding: log.source,
                operation: "extract", input: .object(["reference": value]), host: f.service.host, requestKey: "extract")
        }
        await #expect(throws: ComponentAdapterError.denied) { try await invoke(other) }
        await #expect(throws: ApprovalWait.self) { try await invoke(.string(token)) }
        let details = try await f.service.operationDetails(task, device: origin)
        let review = try #require(details.componentReview)
        #expect(review["summary"]?.text.contains("Line 2 · failed to compile") == true)
        let decision = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                         sequence: try #require(details.sequence), approve: true)
        let waiting = await latest()
        _ = try await f.service.decide(task, input: decision, device: origin)
        let resumed = try #require(try await f.service.store.claimQueuedReply())
        let snapshot = await latest()
        let request = try #require(snapshot.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: resumed.run, model: f.model, snapshot: snapshot)
        var turn = try await TurnSession(request, latest: latest, work: resumed.run, model: f.model,
            registry: log.registry, base: context, recovering: true, componentStore: f.service.store, componentHost: f.service.host)
        if changed {
            try Data("ERROR replaced".utf8).write(to: log.url, options: .atomic)
            await #expect(throws: (any Error).self) { try await turn.continueActions(latest: latest) }
            #expect(await latest().context.mail[task]?.evidence.isEmpty != false)
            return
        }
        try await turn.continueActions(latest: latest)
        #expect(!turn.needsLookup)
        let plan = try turn.plan(.reply, model: f.model)
        let text = try plan.input.reviewableText()
        #expect(text.contains("failed to compile") && !text.contains("unpublished") && !text.contains("unrelated"))
        let approved = await latest()
        for state in [waiting, approved] {
            let snapshots = try [state.workspaceSnapshot()] + Array(state.workspaceRows().values)
            for bytes in snapshots { #expect(!String(decoding: bytes, as: UTF8.self).contains("failed to compile")) }
        }
        let policy = DispatchPolicy(claim: resumed, model: f.model, plan: plan, registry: log.registry)
        try policy.validate(approved)
        // Use the actual approved, in-memory evidence. Test the completion
        // projection on a value copy so the original pending revocation
        // regression continues to exercise a live, not-yet-committed run.
        let model = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
            localModels: f.service.localModels, client: ModelClient())
        let response = try await model.invoke(policy)
        var completed = await latest()
        try completed.completeReply(resumed, model: f.model, result: response, trace: plan.trace)
        let ids = try completed.temporaryChatCardIDs(task: task, device: origin)
        let id = try #require(ids.first)
        #expect(ids.count == 1)
        let card = try completed.chatCard(task: task, id: id, device: origin)
        #expect(card.rows == [["line":.int(2), "message":.string("failed to compile")]])
        #expect(card.expires != nil && card.page == nil && card.action == nil)
        let otherDevice = peer ? f.owner : f.peer
        #expect(try completed.temporaryChatCardIDs(task: task, device: otherDevice).isEmpty)
        #expect(throws: (any Error).self) { try completed.chatCard(task: task, id: id, device: otherDevice) }
        #expect(completed.app.chats.last?.messages.last?.presentation == nil)
        for bytes in try [completed.workspaceSnapshot()] + Array(completed.workspaceRows().values) {
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains("failed to compile") && !text.contains(id.uuidString))
        }
        completed.discardMail(task)
        completed.revise()
        #expect(completed.context.chatCards[task] == nil)
        #expect(throws: (any Error).self) { try completed.chatCard(task: task, id: id, device: origin) }
        try await f.service.store.update { state in
            state.components.settings[log.source.id] = nil
            state.revise()
        }
        let revoked = await latest()
        #expect(revoked.context.mail.isEmpty)
        #expect(throws: (any Error).self) { try policy.validate(revoked) }
    }
}
#endif
