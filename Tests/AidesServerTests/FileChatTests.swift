#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct FileChatTests {
    private func archive() throws -> LocalImport {
        if let zip = ProcessInfo.processInfo.environment["AIDES_CHAT_FILES_ZIP"] {
            return try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: zip)))
        }
        let manifest = #"""
        {"id":"files","name":"Files","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"files","name":"Files","entry":"connector/files.json"}],
         "views":[{"id":"organizer","name":"Organizer","entry":"views/organizer.json","requires":["connector:files"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"source","type":"directory"}],"operations":[
          {"id":"files","name":"List selected files","effects":["read"],"availability":["agent","view"],
           "resources":["source"],"input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"file","action":"list","version":1,"profile":{"id":"files"}}},
          {"id":"compare","name":"Compare files","effects":["read"],"availability":["agent","view"],
           "resources":["source"],"input":{"type":"object"},
           "output":{"type":"object","properties":{"source":{"type":"string"},"otherName":{"type":"string"},"equal":{"type":"boolean"}}},
           "execution":{"adapter":"host","capability":"file","action":"read","version":1,"profile":{"id":"compare"}}},
          {"id":"plan","name":"Preview conflicts","effects":["read"],"availability":["agent","view"],
           "resources":["source"],"input":{"type":"object"},
           "output":{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{
            "index":{"type":"integer"},"name":{"type":"string"},"status":{"type":"string"},"source":{"type":"string"}}}}}},
           "execution":{"adapter":"host","capability":"file","action":"read","version":1,"profile":{"id":"plan"}}}
        ]}
        """#
        let view = #"""
        {"presentationVersion":4,"title":"@l10n:title","layout":[{"type":"text","text":"@l10n:title"}],"chat":[
         {"mode":"summary","connector":"files","operation":"plan","layout":"table","fields":["items.index","items.source","items.name","items.status"]},
         {"mode":"summary","connector":"files","operation":"compare","layout":"table","fields":["source","otherName","equal"]}]}
        """#
        return LocalImport(source: "fixture", files: ["component.json":Data(manifest.utf8),
            "connector/files.json":Data(connector.utf8),"views/organizer.json":Data(view.utf8),
            "locales/en.json":Data(#"{"title":"Files"}"#.utf8)])
    }

    @Test func localComparisonAndPlanExpireWithOriginals() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let area = try #require(fixture.chat.areaID)
        let package = try archive()
        let folder = fixture.root.appending(path: "Input"), output = fixture.root.appending(path: "Output")
        for directory in [folder, output, registry.data] { try LocalImport.makeDirectory(directory) }
        let first = folder.appending(path: "a.txt"), second = folder.appending(path: "b.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        try Data("keep".utf8).write(to: output.appending(path: "busy.txt"))
        let binding = try await service.store.update { state -> UUID in
            var board = DeviceBoard()
            board.host = fixture.owner
            board.profiles = [DeviceProfile(fixture.owner, alias: "Fixture", enabled: true)]
            state.devices = board
            state.contextRevision = 0
            try registry.install(package, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[key]]
            func stage(_ directory: URL, _ actions: Set<String>) throws -> CJ {
                let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(directory, directory: true),
                    actions: actions, resource: "source", installation: key, area: area, entry: "files", binding: nil)
                let id = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path: id.uuidString + ".file-grant"))
                return .id(id)
            }
            try state.saveBinding(.object(["installation":.string(key), "area":.id(area), "kind":.string("connector"),
                "entry":.string("files"), "resources":.array([.string("source")]),
                "fileTokens":.object(["source":try stage(folder, ["list","read","move"]), "output":try stage(output, ["create"])]),
                "operations":.array(["files","compare","plan"].map(CJ.string))]), registry: registry)
            return try #require(state.bindings?.last?.id)
        }
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        let model = fixture.model
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        selection.approved = [binding]
        let message = NewMessage(text: "List selected files, compare files and preview conflicts in Files.",
            modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: fixture.chat.id, input: message, deviceID: fixture.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let request = try #require(initial.context.requests[task])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: initial)
        var turn = try await TurnSession(request, latest: latest, work: claim.run, model: model, registry: registry,
            base: base, componentStore: service.store, componentHost: service.host)
        let operations = turn.catalog.operations
        func read(_ id: String, in frame: ModelContext) throws -> ContextBlock.Offer {
            let operation = try #require(operations.first { $0.binding.id == binding && $0.id == id })
            let matches = frame.blocks.flatMap { $0.offers ?? [] }.filter {
                $0.name.hasPrefix(operation.title + " [") && $0.handle.hasPrefix(operation.handle + "-")
            }
            try #require(matches.count == 1)
            let offer = try #require(matches.first)
            try #require(offer.op == "read_operation")
            return offer
        }
        let prompt = try turn.plan(.lookup, model: model).input
        let list = try read("files", in: prompt)
        // A read handle must not be accepted as a change proposal, even for a list.
        let wrong = #"{"requests":[{"op":"invoke_operation","handle":"\#(list.handle)","input":{}}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: latest) }
        #expect(turn.reads == 0)
        let command = #"{"requests":[{"op":"\#(list.op)","handle":"\#(list.handle)","input":{}}]}"#
        let listed = try await turn.evaluate(command, latest: latest)
        try #require(listed.gained && turn.reads == 1)
        let next = try turn.plan(.lookup, model: model).input
        let prefix = list.handle + " result "
        let lines = next.blocks.flatMap { $0.text.components(separatedBy: "\n") }
        let line = try #require(lines.first { $0.hasPrefix(prefix) })
        let source = String(line.dropFirst(prefix.count))
        let listing = try JSONDecoder().decode(CJ.self, from: Data(source.utf8))
        let aliases = try #require(listing["items"]?.list.compactMap { $0["handle"]?.text })
        try #require(aliases.count == 2)
        let directory = try #require(listing["directory"]?.text)
        let compare = try read("compare", in: next), plan = try read("plan", in: next)
        let batch = #"""
        {"requests":[
          {"op":"\#(compare.op)","handle":"\#(compare.handle)","input":{"handle":"\#(aliases[0])","other":"\#(aliases[1])"}},
          {"op":"\#(plan.op)","handle":"\#(plan.handle)","input":{"action":"move","items":[
            {"handle":"\#(aliases[0])","directory":"\#(directory)","name":"new.txt"},
            {"handle":"\#(aliases[1])","directory":"\#(directory)","name":"busy.txt"}]}}
        ]}
        """#
        let checked = try await turn.evaluate(batch, latest: latest)
        try #require(checked.gained && turn.reads == 3)
        let reply = try turn.plan(.reply, model: model)
        let promptText = try reply.input.reviewableText()
        #expect(!promptText.contains(folder.path) && !promptText.contains(output.path))
        let policy = DispatchPolicy(claim: claim, model: model, plan: reply, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: model, result: answer, trace: reply.trace)
        }
        let state = await latest()
        let ids = try state.temporaryChatCardIDs(task: task, device: fixture.owner)
        let cards = try ids.map { try state.chatCard(task: task, id: $0, device: fixture.owner) }
        try #require(cards.count == 2)
        let compared = try #require(cards.first { $0.operation == "compare" })
        #expect(compared.rows == [["source":.string("a.txt"),"otherName":.string("b.txt"),"equal":.bool(false)]])
        let preview = try #require(cards.first { $0.operation == "plan" })
        #expect(preview.rows.map { $0["items.source"]?.text } == ["a.txt","b.txt"])
        #expect(preview.rows.map { $0["items.name"]?.text } == ["new.txt","busy.txt"])
        #expect(preview.rows.map { $0["items.status"]?.text } == ["ready","conflict"])
        #expect(cards.allSatisfy { $0.action == nil && $0.expires != nil })
        #expect(try state.workspaceRows()["cards:" + task.uuidString] == nil)
        #expect(try state.temporaryChatCardIDs(task: task, device: fixture.peer).isEmpty)
        var revoked = state
        revoked.components.settings[binding] = nil
        #expect(try revoked.temporaryChatCardIDs(task: task, device: fixture.owner).isEmpty)
        try Data("two".utf8).write(to: second, options: .atomic)
        #expect(try state.temporaryChatCardIDs(task: task, device: fixture.owner).isEmpty)
        for id in ids {
            #expect(throws: (any Error).self) { try state.chatCard(task: task, id: id, device: fixture.owner) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["busy.txt"])
    }
}
#endif
