#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MailHandoffTests {
    private func install(_ fixture: AccountFixture, chat: Chat, model: ModelProfile,
                         writable: Bool) async throws -> ComponentBinding {
        let registry = ComponentRegistry(workspace: fixture.service.host.directory)
        let manifest = #"""
        {"id":"mailfixture","name":"Mail","schemaVersion":1,"minAidesVersion":"0.8.1","version":"1.0.0",
         "connectors":[{"id":"imap","name":"IMAP","entry":"connector/imap.json"}],
         "views":[{"id":"inbox","name":"Inbox","entry":"views/list.json","requires":["connector:imap"]}]}
        """#
        let definition = #"""
        {"connections":[{"id":"imap","origin":"https://imap.invalid"}],"operations":[
          {"id":"inbox","name":"Inbox","connection":"imap","effects":["read","outbound"],"availability":["view"],
           "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"imap"}},
           "input":{"type":"object"},"output":{"type":"object"}},
          {"id":"find","name":"Find","connection":"imap","effects":["read","outbound"],"availability":["agent"],
           "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"imap"}},
           "input":{"type":"object","properties":{"unread":{"type":"boolean"}}},"output":{"type":"object"}},
          {"id":"change","name":"Change","connection":"imap","effects":["update","outbound"],"availability":["agent","view"],
           "execution":{"adapter":"host","version":1,"capability":"service","action":"update","profile":{"id":"imap"}},
           "input":{"type":"object","properties":{"id":{"type":"string"},"version":{"type":"string"},"change":{"type":"string"}}},
           "output":{"type":"object"}}]}
        """#
        let view = #"""
        {"title":"Inbox","dataSources":[{"id":"rows","operation":"inbox"}],"layout":[{"type":"text","text":"Test"}]}
        """#
        let files = ["component.json":Data(manifest.utf8), "connector/imap.json":Data(definition.utf8),
                     "views/list.json":Data(view.utf8)]
        let store = fixture.service.store
        let id = try await store.update { state in
            try registry.install(LocalImport(source: "fixture", files: files), state: &state)
            let id = try #require(state.installed?.values.first { $0.manifest.id == "mailfixture" }?.installation)
            state.components.areaMembers?[fixture.area.id]?.append(id.uuidString)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
            return id
        }
        let rights = ["mail.list", "mail.local", "mail.agent"] + (writable ? ["mail.organize"] : [])
        let account = try await fixture.connect([
            "installation":.id(id), "entry":.string("imap"), "declaration":.string("imap"), "subject":.string("user"),
            "name":.string("Private inbox"), "secret":.string("fixture"), "origin":.string("https://imap.invalid"),
            "method":.string("appPassword"), "endpoint":.string("imaps://origin.test:993"),
            "scopes":.array(rights.map(CJ.string))
        ])
        return try await store.update { state in
            try state.bind(ComponentBinding(area: fixture.area.id, component: id.uuidString, kind: .connector, entry: "imap"))
            let binding = try #require(state.bindings?.last)
            state.components.settings[binding.id] = .object(["connection":.id(account.id),
                "operations":.array(["inbox","find","change"].map(CJ.string)), "resources":.array([])])
            try state.saveBinding(.object(["installation":.id(id), "area":.id(fixture.area.id),
                "kind":.string("view"), "entry":.string("inbox"), "connector":.id(binding.id)]), registry:registry)
            state.revise()
            return binding
        }
    }

    @Test(arguments: ["approve", "declineFind", "declineChange", "noRight", "changedBeforeFind",
                      "changedBeforeWrite", "lostResult", "expired", "tampered", "unsupported"])
    func markRead(_ mode: String) async throws {
        try await IMAPTests().loopback { peer in
            try peer.mode("agent")
            let f = try await AccountFixture(peer.root.appending(path: "isolated"))
            let service = f.service, store = service.store, transport = peer.transport
            let registry = ComponentRegistry(workspace: service.host.directory)
            let operations = OperationGateway(registry: registry)
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Travel", role: .task, areaID: f.second.id)
            let binding = try await install(f, chat: chat, model: model, writable: mode != "noRight")
            let state = await store.snapshot()
            let search = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: OptionsRequest(chat),
                                                query: "Agenda", area: f.area.id, kind: .external)
            // Fixture UIDs 42 and 40 share a subject. Select 42 explicitly
            // via the list, then require a fresh match in an unfiltered find.
            let page = try await ExternalWorkspaceAdapter.$testService.withValue({ request in
                #expect(request.caller == "view" && request.operation["id"] == .string("inbox"))
                let list = try await ServiceHost.execute(request, transport: transport)
                let first = try #require(list["items"]?.list.first { $0["unread"] == .bool(true) })
                return .object(["status":.string("ok"), "items":.array([first])])
            }) {
                try await operations.searchWorkspace(search, caller: .page(device: f.remote.id, draft: search.draft),
                                                     in: state, host: service.host, store: store)
            }
            let item = try #require(page.hits.first?.source)
            var selection = TurnSelection(revision: state.contextRevision ?? 0)
            selection.modelID = model.id
            selection.workspaceSources = [item]
            selection.lookup = true
            selection.areaChange = .markRead
            let route = try #require(ChatModelRoute(model, in: state.app))
            let message = NewMessage(text: "把这封邮件标记为已读", modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: chat.id, input: message, deviceID: f.remote.id, areaChangeRoute: true)
            let source = try #require(try await store.claimQueuedReply())
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: .init())
            try await operations.deliverAreaChange(source, model: model, store: store)
            let delivered = await store.snapshot()
            let record = try #require(delivered.handoffs?.records.values.first)
            let task = record.targetTaskID
            #expect(record.targetAreaID == f.area.id && record.sourceAreaID == f.second.id)
            #expect(delivered.agentReceipts(source.run.id).isEmpty && !peer.calls.contains("STORE"))
            if mode == "noRight" {
                #expect(record.status == .needsAuthorization)
                #expect(try await store.claimQueuedReply() == nil)
                return
            }
            try #require(record.status == .delivered)
            let delivery = ComponentDelivery(testHostHandler: { request in
                #expect(request.caller == "agent" && request.binding.id == binding.id && request.device == f.remote.id)
                if request.operation["id"] == .string("find") {
                    #expect(request.input == .object(["unread":.bool(true)]))
                } else {
                    #expect(request.operation["id"] == .string("change") && request.input["change"] == .string("read"))
                    if mode == "unsupported" { return .object(["status":.string("unsupported")]) }
                }
                let answer = try await ServiceHost.execute(request, transport: transport)
                if mode == "lostResult", request.action == "update" { throw ComponentAdapterError.unknown }
                return answer
            })
            func run() async throws -> WorkStatus {
                let target = try #require(try await store.claimQueuedReply())
                #expect(target.run.id == task && target.chatID == record.targetChatID)
                return try await AreaHandoffExecution.run(target, gateway: gateway, registry: registry, delivery: delivery)
            }
            func decide(_ name: String, approve: Bool, device: UUID) async throws -> UUID {
                let details = try await service.operationDetails(task, device: device)
                let row = try #require(details.componentReview)
                #expect(row["review"]?["operation"] == .string(name))
                let vote = OperationDecision(id: try row.identifier("operationID"), fingerprint: try row.field("digest"),
                                             sequence: try #require(details.sequence), approve: approve)
                _ = try await service.decide(task, input: vote, device: device)
                await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: f.remote.id) }
                return vote.id
            }
            try #require(try await run() == .waiting)
            let first = try await decide("find", approve: mode != "declineFind", device: f.owner.id)
            if mode == "declineFind" {
                #expect(try await store.claimQueuedReply() == nil)
                #expect(!peer.calls.contains("STORE"))
                return
            }
            if mode == "changedBeforeFind" { try peer.mode("reset") }
            let found = try await run()
            if mode == "changedBeforeFind" {
                #expect(found == .failed && !peer.calls.contains("STORE"))
                return
            }
            try #require(found == .waiting)
            let preview = await store.snapshot()
            #expect(preview.agentReceipts(task).count == 2 && preview.agentReceipts(source.run.id).isEmpty)
            #expect(!peer.calls.contains("STORE"))
            let journal = String(decoding: try JSONEncoder().encode(preview.components.receipts), as: UTF8.self)
            #expect(!journal.contains("Agenda m0") && !journal.contains("Private inbox") && !journal.contains("mail@test"))
            let second = try await decide("change", approve: mode != "declineChange", device: f.remote.id)
            #expect(first != second)
            if mode == "declineChange" {
                #expect(try await store.claimQueuedReply() == nil)
                #expect(!peer.calls.contains("STORE"))
                return
            }
            if mode == "expired" {
                try await store.update { state in
                    state.context.mail[task] = nil
                    state.pruneMail(restarting: true)
                    state.revise()
                }
                #expect(try await store.claimQueuedReply() == nil)
                #expect(!peer.calls.contains("STORE"))
                return
            }
            if mode == "tampered" {
                try await store.update { state in
                    var payload = try #require(state.context.mail[task]?.pending[second]?["payload"]?.objectValue)
                    var args = try #require(payload["input"]?.objectValue)
                    args["change"] = .string("archive")
                    payload["input"] = .object(args)
                    state.context.mail[task]?.pending[second]?["payload"] = .object(payload)
                }
            }
            if mode == "changedBeforeWrite" { try peer.mode("reset") }
            let outcome = try await run()
            let final = await store.snapshot()
            let handoff = try #require(final.handoffs?.records[record.id])
            #expect(final.agentReceipts(source.run.id).isEmpty && final.context.calls.isEmpty)
            #expect(try await store.claimQueuedReply() == nil)
            #expect(peer.calls.filter { $0 == "STORE" }.count == (["approve", "lostResult"].contains(mode) ? 1 : 0))
            #expect(Set(peer.calls).isDisjoint(with: ["APPEND","MOVE","EXPUNGE","COPY"]))
            if mode == "approve" {
                #expect(outcome == .completed && handoff.status == .completed && handoff.receipt == second)
                #expect(final.components.receipts[second]?["status"] == .string("ok"))
                let request = try #require(final.chatState(for: f.owner.id).chats.flatMap(\.messages)
                    .first { $0.id == record.targetMessageID })
                #expect(request.handoff?.status == .completed && request.handoff?.action == .markRead)
                let projected = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                #expect(!projected.contains("Agenda m0") && !projected.contains("Private inbox"))
                var mismatched = final
                mismatched.handoffs?.records[record.id]?.receipt = first
                #expect(mismatched.handoffDisplays(for: f.remote.id)[record.sourceTaskID]?.notice.status == .unknown)
                #expect(final.context.mail[task]?.evidence.isEmpty == true)
                let flag = try String(contentsOf: peer.root.appending(path: "flag"), encoding: .utf8)
                #expect(flag == "\\Seen")
            } else {
                #expect(outcome == .failed && handoff.status != .completed)
                if mode == "lostResult" { #expect(handoff.status == .unknown) }
            }
        }
    }
}
#endif
