#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct PlainCitationDeliveryTests {
    static let question = "In Tasks, does an entry titled Kite exist? And can you confirm the same in Notes? " +
        "Use the approved sources only. Mark anything you cannot check as unverified."
    static let answer = """
    - **Tasks:** Yes, an entry titled “Kite” exists. [R1]
    - **Notes:** **Unverified.** No approved Notes source was available to check.
    """

    // Intercept only the synthetic transport. Reply to the live, single
    // approved handle and require the minimal projection in the last frame.
    static func respond(_ request: URLRequest, answer: String) throws -> HTTPPayload {
        let body = try SubagentAPI.body(request)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let rules = try #require(json["instructions"] as? String)
        let input = try #require(json["input"] as? [[String: Any]])
        let parts = try #require(input.first?["content"] as? [[String: String]])
        let prefix = "Context data (use only for its stated purpose):\n"
        let blocks = try parts.compactMap { part -> ContextBlock? in
            guard let text = part["text"], text.hasPrefix(prefix) else { return nil }
            return try JSONDecoder().decode(ContextBlock.self, from: Data(text.dropFirst(prefix.count).utf8))
        }
        let refs = blocks.filter { $0.kind == .reference }
        if rules.contains("Next step only.") {
            if !refs.isEmpty { return try SubagentAPI.Reply.text(#"{"action":"answer"}"#).payload() }
            let reads = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
            let op = try #require(reads.count == 1 ? reads.first : nil)
            #expect(op.name.contains("Tasks"))
            return try SubagentAPI.Reply.text(#"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"filter":{"title":"Kite"},"limit":1}}]}"#).payload()
        }
        let ref = try #require(refs.count == 1 ? refs.first : nil)
        #expect(ref.citation == "R1" && ref.label.hasPrefix("Tasks"))
        #expect(ref.text == #"{"matched":true}"#)
        #expect(rules.contains("Allowed source tokens: R1."))
        #expect(!rules.contains("Allowed source tokens: R2"))
        return try SubagentAPI.Reply.text(answer).payload()
    }

    @Test(arguments: [false,true])
    func plainMarkdownAndHostSourceSurvivePairingAndReopen(_ hasCode: Bool) async throws {
        let rawText = hasCode ? "The code is R1.\n单据编号 R1 已存档。 [R1]\n" + Self.answer : Self.answer
        try await verifyDelivery(rawText, searchText: "Unverified")
    }

    @Test(arguments: [#"{"status":"open"}"#, #"{"summary":"open","state":"active"}"#,
                      #"{"payload":"open"}"#, "```json\n{\"status\":\"open\"}\n```"])
    func strictDataAfterTasksReadKeepsOnlyTheHostCitation(_ rawText: String) async throws {
        try await verifyDelivery(rawText, searchText: "open")
    }

    @Test func ordinaryFieldNamesAfterTasksReadRemainPlain() async throws {
        try await verifyDelivery(#"{"blocks":3,"seconds":60}"#, searchText: "seconds")
        try await verifyDelivery(#"{"script":"Latin","country":"France"}"#, searchText: "Latin")
    }

    private func verifyDelivery(_ rawText: String, searchText: String) async throws {
        try await RealComponentFixture.isolated(syntheticResponses: true) { f in
            let (claim, sources, _) = try await SubagentFixture.submit(Self.question, fixture: f, grants: "tasks", billing: .openai)
            let service = f.service
            let task = claim.run.id
            let cursor = try await service.bootstrap(deviceID: f.owner).cursor
            let client = ModelClient(exchange: { try Self.respond($0, answer:rawText) },
                                     exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: f.registry, clock: .init(), useLoop: true).run()
            try #require(status == .completed)
            let reopened = try await SubagentAPI.service(service.host)
            let state = await reopened.store.snapshot()
            let stored = try #require(state.app.chats.first { $0.id == claim.chatID }?.messages.last)
            #expect(stored.id == task)
            #expect(state.context.chatCards[task]?.isEmpty != false)
            #expect(state.context.pendingChatCards[task] == nil)
            let chat = try #require(state.app.chats.first { $0.id == claim.chatID })
            let draft = OptionsRequest(chat)
            let search = WorkspaceSearchRequest(workspace:try #require(state.workspaceID),
                draft:draft, query:searchText, kind:.message)
            #expect(stored.text.utf8.elementsEqual(rawText.utf8))
            #expect(stored.presentation?.blocks.map(\.kind) == ["markdown", "citation"])
            #expect(stored.presentation?.blocks.first?.text == stored.text)
            let reader = OperationGateway(registry: f.registry)
            let tasks = try #require(sources.first { $0.package == .tasks })
            try await ChatProjection.$enabled.withValue(true) {
                let delta = try await reopened.changes(after: cursor, deviceID: f.owner, timeout: .zero)
                let patch = try #require(delta.commits.flatMap(\.patches).compactMap(\.message).first { $0.id == task })
                #expect(patch.text == stored.text)
                #expect(patch.presentation?.blocks.compactMap(\.componentChatID).isEmpty != false)
                #expect(patch.presentation?.blocks.first?.text == stored.text)
                for device in [f.peer, f.owner] {
                    let page = try await reopened.bootstrap(deviceID: device)
                    let current = try #require(page.state.chats.first { $0.id == claim.chatID }?.messages.last)
                    #expect(current.id == task && current.text == stored.text)
                    #expect(current.presentation?.blocks.compactMap(\.componentChatID).isEmpty != false)
                    let caller = WorkspaceCaller.page(device:device,draft:draft)
                    let hits = try await reader.searchWorkspace(search,caller:caller,in:state)
                    // An operation-backed exchange is restricted even though
                    // both endpoints may inspect the original source locator.
                    #expect(state.context.traces[task]?.restricted == true)
                    #expect(hits.issues.isEmpty)
                    #expect(!hits.hits.contains { $0.source.id == task })
                    let trace = try reader.trace(task, device: device, in: state)
                    let index = state.citationTrace(trace, task: task, device: device)
                    let citations = current.presentation?.blocks.filter { $0.kind == "citation" } ?? []
                    let citation = try #require(citations.count == 1 ? citations.first : nil)
                    #expect(index.displayPins == [citation.id: "R1"])
                    #expect(current.presentation?.blocks.first?.text == stored.text)
                    #expect(index.anchors.isEmpty)
                    let refs = trace.sources.filter { $0.kind == .reference }
                    #expect(refs.map(\.id) == ["R1"])
                    #expect(refs.first?.location.id == tasks.connector)
                    let value = try reader.citation(task, key: "R1", device: device, in: state)
                    let panel = try state.sourcePanel(task: task, key: "R1", device: device, text: value)
                    #expect(panel.source?.location.id == tasks.connector && panel.text.isEmpty)
                    #expect(value.hasPrefix("Tasks"))
                    #expect(throws: StorageError.self) { try reader.citation(task, key: "R2", device: device, in: state) }
                }
            }
            let prior = try #require(state.context.requests[task])
            let later = ContextRequest(scope:prior.scope, deviceID:prior.deviceID, taskID:UUID(), origin:UUID(),
                modelID:prior.modelID, connectionID:prior.connectionID, credentialRevision:prior.credentialRevision,
                preferenceRevision:prior.preferenceRevision, cutoff:state.app.revision, basis:prior.basis)
            let run = try #require(state.runs.first { $0.id == task })
            #expect(!state.canReplay(run,for:later,local:false))
            let legacy = try await reopened.bootstrap(deviceID: f.owner)
            let plain = try #require(legacy.state.chats.first { $0.id == claim.chatID }?.messages.last)
            #expect(plain.text == stored.text && plain.presentation == nil)
            _ = try await f.manage("remove", ["binding": .id(tasks.connector)])
            let revoked = try await SubagentAPI.service(service.host)
            let gone = await revoked.store.snapshot()
            try await ChatProjection.$enabled.withValue(true) {
                let trace = try reader.trace(task, device: f.owner, in: gone)
                let index = gone.citationTrace(trace, task: task, device: f.owner)
                #expect(index.displayPins?.isEmpty == true && index.anchors.isEmpty)
                #expect(!trace.sources.contains { $0.id == "R1" })
                #expect(throws: StorageError.self) { try reader.citation(task, key: "R1", device: f.owner, in: gone) }
                let page = try await revoked.bootstrap(deviceID: f.owner)
                let after = try #require(page.state.chats.first { $0.id == claim.chatID }?.messages.last)
                #expect(after.text == plain.text)
                #expect(after.presentation?.blocks.contains { $0.kind == "citation" } != true)
            }
        }
    }
}
#endif
