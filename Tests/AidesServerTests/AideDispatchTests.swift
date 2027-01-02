#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// Use the real setup, admission, dispatch and settlement paths. No local
/// weights or network. Inspect only the bodies reaching the test receiver.
@Suite(.serialized)
struct AideDispatchTests {
    typealias Route = ContinuingTeamRuntimeTests.Route
    private static let question = "Check this sentence independently. Cedar had twelve seats."
    private static let name = #"Indigo-93 "answer" [[1]]"#
    private static let answer = "Cedar had twelve seats."
    private enum Stage: Sendable { case plan, worker, coordinator, answer }
    private final class Observer: Sendable {
        let received = Mutex<[Stage]>([])
        let team: Bool
        let nameVisible: Bool
        init(team: Bool, nameVisible: Bool) {
            self.team = team
            self.nameVisible = nameVisible
        }

        func turn(_ instructions: String, blocks: [ContextBlock], text: String) throws -> String {
            let stage: Stage
            if instructions.contains("Read-only subagent") { stage = .worker }
            else if instructions.contains("Subagent coordinator") { stage = .coordinator }
            else if Flagship.Frame.isLookup(instructions) { stage = .plan }
            else { stage = .answer }
            let first = received.withLock { rows in
                let first = rows.isEmpty
                rows.append(stage)
                return first
            }
            #expect(text.contains(question) && !text.contains("Home-Private-483"))
            #expect(!instructions.contains("Indigo-93") && !instructions.contains("Home-Private-483"))
            let nameBlock = blocks.filter { $0.citation == "aide" }
            if nameVisible && stage == .answer {
                try #require(nameBlock.count == 1 && nameBlock[0].kind == .progress)
                let fields = try JSONDecoder().decode([String: String].self, from: Data(nameBlock[0].text.utf8))
                #expect(fields == ["displayName": name])
            } else {
                #expect(nameBlock.isEmpty && !text.contains("Indigo-93"))
            }
            switch stage {
            case .plan:
                guard first && team else { return #"{"action":"answer"}"# }
                try #require(instructions.contains(#""spawn""#))
                return #"{"spawn":[{"source":"message","goal":"Check the stated number"},{"source":"message","goal":"Verify the name"}]}"#
            case .worker:
                #expect(team)
                return #"{"report":"Verified Cedar","quotes":["Cedar had twelve seats."]}"#
            case .coordinator:
                #expect(team)
                return #"{"action":"wait"}"#
            case .answer:
                if team { #expect(text.contains("Verified Cedar")) }
                return answer
            }
        }

        func client(_ model: ModelProfile, route: Route) -> ModelClient {
            @Sendable func cloud(_ request: URLRequest, streaming: Bool) throws -> String {
                let bytes = try #require(request.httpBody)
                let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let instructions = try #require(fields["instructions"] as? String)
                try #require(fields["model"] as? String == model.model && request.httpMethod == "POST")
                let frame = try Flagship.Frame(request, expectsStream: streaming)
                return try turn(instructions, blocks: frame.blocks, text: String(decoding: frame.roles, as: UTF8.self))
            }
            return ModelClient(exchange: { request in
                try #require(route == .api && request.url?.absoluteString == "https://api.openai.com/v1/responses")
                return try SubagentAPI.Reply.text(cloud(request, streaming: false)).payload()
            }, exchangeLines: { request, receive in
                try #require(route == .subscription && request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
                let value = try cloud(request, streaming: true)
                var count = 0
                for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: value) {
                    try await receive(line)
                    count += line.count
                }
                return count
            }, localGenerate: { [self] request, location, emit in
                try #require(route == .mlx && request.provider == .mlx && request.context.localOnly)
                #expect(request.apiKey == nil && request.cloudMethod == nil)
                #expect(location.modelID == model.model && request.model == model.model)
                let context = request.context
                let value = try turn(context.applicationInstructions, blocks: context.blocks, text: context.reviewableText())
                await emit(value)
                return ModelOutput(text: value, inputTokens: 41, outputTokens: 12)
            })
        }
    }


    enum Mode: Sendable, CaseIterable { case direct, team, messageOnly }

    @Test(arguments: Route.allCases, Mode.allCases)
    func ordinaryConversationUsesReviewedReceiver(_ route: Route, _ mode: Mode) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "aide-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                       "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await ContinuingTeamRuntimeTests.open(host, window: 32_768)
        let owner = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Laptop").deviceID
        let (model, library) = try await ContinuingTeamRuntimeTests.start(
            route, service: service, owner: owner, root: root, window: 32_768, useDefault: false)
        let archived = UUID()
        try await service.store.update { state in
            try state.fixtureHomeReceipt(.init(.progress, rows: []), id: archived,
                                         owner: peer, question: "Home-Private-483")
        }
        let before = await service.store.snapshot()
        try #require(before.homeAgent?.conversations.first?.value.turns.first?.question == "Home-Private-483")
        let target = try #require(ChatModelRoute(model, in: before.app))
        let space = try #require(before.workspaceID)
        let key = try #require(before.tokenOwners.first(where: { $0.value == peer })?.key)
        let session = WorkspaceSession(workspace: space, device: peer, credential: key)
        let app = try await service.createAide(.init(workspaceID: space, expectedRoute: target, name: Self.name,
                                                    language: "en"), for: session)
        let chat = try #require(app.aideChat)
        try #require(chat.messages.count == 1 && chat.messages[0].text.contains(Self.name))
        let snapshot = await service.store.snapshot()
        #expect(snapshot.context.calls.isEmpty)
        var consent = TurnSelection(revision: try #require(snapshot.contextRevision))
        consent.modelID = target.modelID
        consent.connectionID = target.connectionID
        consent.credentialRevision = target.credentialRevision
        consent.preferenceRevision = snapshot.app.settings.preferenceRevision
        if mode == .team {
            consent.lookup = true
            consent.subagents = true
            consent.sharedSubagentInput = SharedSubagentInput(Self.question, continuing: true)
        } else if mode == .messageOnly {
            consent.messageOnly = true
        }
        func submit(_ receiver: ChatModelRoute, approved: Bool) async throws {
            let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: approved,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: mode == .direct ? nil : consent, expectedRoute: receiver,
                requestID: UUID())
            _ = try await service.message(in: chat.id, input: input, deviceID: peer)
        }
        if mode == .team {
            let obsolete = ChatModelRoute(recordedModelID: target.modelID, kind: target.kind,
                model: target.model + "-old", connectionID: target.connectionID, method: target.method,
                credentialRevision: target.credentialRevision)
            do {
                try await submit(obsolete, approved: route != .mlx)
                Issue.record("Accepted a different receiver")
            } catch let failure as Abort {
                #expect(failure.status == .conflict)
            }
            if route != .mlx {
                do {
                    try await submit(target, approved: false)
                    Issue.record("Setup was used as ongoing cloud consent")
                } catch let failure as Abort {
                    #expect(failure.status == .forbidden)
                }
            }
            let refused = await service.store.snapshot()
            #expect(refused.runs.isEmpty && refused.context.calls.isEmpty)
            #expect(refused.app.aideChat?.messages.count == 1)
        }
        try await submit(target, approved: route != .mlx)
        let claim = try #require(try await service.store.claimQueuedReply())
        let admitted = await service.store.snapshot()
        let pin = try #require(admitted.context.requests[claim.run.id])
        try pin.validateFormat()
        #expect(pin.deviceID == peer && pin.modelID == target.modelID)
        #expect(pin.connectionID == target.connectionID && pin.credentialRevision == target.credentialRevision)
        try #require(pin.permitsSubagents == (mode == .team))
        let observer = Observer(team: mode == .team, nameVisible: mode != .messageOnly)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT, localModels: library,
                                   client: observer.client(model, route: route))
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ComponentRegistry(workspace: host.directory), clock: .init(), useLoop: true)
        let status = await runtime.run()
        let end = await service.store.snapshot()
        try end.validateSubagentCalls()
        let rows = end.context.calls.values
        let sent = observer.received.withLock { $0 }
        #expect(status == .completed)
        if mode == .direct {
            let trace = try #require(end.context.traces[claim.run.id])
            #expect(!trace.restricted && trace.sources.isEmpty)
        }
        #expect(end.homeAgent?.conversations.first?.value.turns.first?.question == "Home-Private-483")
        #expect(rows.count == sent.count && sent.last == .answer)
        #expect(rows.allSatisfy { $0.modelID == model.id && $0.dispatchedAt != nil && $0.receivedAt != nil })
        #expect(Set(rows.compactMap { $0.subagent?.id }).count == (mode == .team ? 2 : 0))
        #expect(sent.filter { $0 == .worker }.count == (mode == .team ? 2 : 0))
        #expect(sent.contains(.coordinator) == (mode == .team))
        #expect(end.app.aideChat?.messages.map(\.text) == [chat.messages[0].text, Self.question, Self.answer])
    }
}
#endif
