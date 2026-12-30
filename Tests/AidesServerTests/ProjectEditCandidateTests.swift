import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditCandidateTests {
    private static let question = "按顺序给我两份欢迎词草稿。"
    private static let body = #"{"summary":"Two drafts.","blocks":[{"kind":"code","text":"Hello!\r\n"},{"kind":"code","text":"欢迎！\n"}]}"#

    private static let fileBody = #"{"fileDrafts":true,"summary":"Two drafts.","blocks":[{"kind":"code","text":"Hello!\r\n"},{"kind":"code","text":"欢迎！\n"}]}"#

    @Test func optionalDraftFormatDependsOnScopeNotWording() throws {
        let model = ModelProfile(name: "Test", kind: .openAI, endpoint: "", model: "fixture")
        func offer(_ text: String, project: Bool = true, restricted: Bool = false) -> PresentationOffer? {
            let context = ModelContext(applicationInstructions: "Answer.",
                history: [.init(role: .user, text: Self.question)],
                currentMessage: .init(role: .user, text: text))
            var plan = ContextPlan(purpose: .reply, input: context, trace: .init())
            plan.trace.restricted = restricted
            plan.projectDraftsAllowed = project
            plan.selectPresentation(for: model)
            return plan.presentationOffer
        }
        for prompt in ["Hello", "> " + Self.question, "Suggest file changes: Two greetings.",
                       "建议文件修改：" + Self.question, Self.question] {
            #expect(offer(prompt, project: false)?.projectDrafts != true)
            #expect(offer(prompt, restricted: true)?.projectDrafts != true)
            let negotiated = try #require(offer(prompt))
            #expect(negotiated.projectDrafts && negotiated.sources.isEmpty)
            #expect(negotiated.instruction.contains("fileDrafts"))
            let plain = PresentationProposal.parse("Normal reply", offer: negotiated)
            #expect(plain.isPlainAnswer && plain.materialize() == nil)
            let ordinary = PresentationProposal.parse(negotiated.header + "\n" + Self.body, offer: negotiated)
            let ordinaryMessage = Message(ordinary.text, role: .assistant, presentation: ordinary.materialize())
            #expect(ProjectEditDrafts.texts(reply: ordinaryMessage).isEmpty)
            let proposal = PresentationProposal.parse(negotiated.header + "\n" + Self.fileBody, offer: negotiated)
            let draft = Message(proposal.text, role: .assistant, presentation: proposal.materialize())
            #expect(ProjectEditDrafts.texts(reply: draft) == ["Hello!\r\n", "欢迎！\n"])
            for body in [Self.fileBody.replacingOccurrences(of: "true", with: "false"),
                         Self.fileBody.replacingOccurrences(of: "true", with: "true,\"path\":\"a.txt\""),
                         Self.fileBody.replacingOccurrences(of: "\"kind\":\"code\"", with: "\"kind\":\"markdown\"")] {
                let invalid = PresentationProposal.parse(negotiated.header + "\n" + body, offer: negotiated)
                let message = Message(invalid.text, role: .assistant, presentation: invalid.materialize())
                #expect(ProjectEditDrafts.texts(reply: message).isEmpty)
            }
        }
    }

    @Test func noMarkdownHistoryOrPartiallyRejectedProposals() throws {
        let offer = PresentationOffer(kinds: ["code"], projectDrafts: true)
        func drafts(_ output: String, for negotiated: PresentationOffer) -> [String] {
            let parsed = PresentationProposal.parse(output, offer: negotiated)
            let reply = Message(parsed.text, role: .assistant, presentation: parsed.materialize())
            return ProjectEditDrafts.texts(reply: reply)
        }
        let answer = offer.header + "\n" + Self.body
        #expect(drafts(answer, for: offer) == ["Hello!\r\n", "欢迎！\n"])
        #expect(drafts("done\n```swift\nprint(1)\n```", for: offer).isEmpty)
        #expect(drafts(Self.body, for: offer).isEmpty)
        #expect(drafts(answer, for: .init(kinds: ["code"], projectDrafts: true)).isEmpty)
        let ordinary = PresentationOffer(kinds: ["code"])
        #expect(drafts(ordinary.header + "\n" + Self.body, for: ordinary).isEmpty)
        for extra in [#""path":"../other","#, #""id":"draft.1","#, #""command":"print","#, #""approved":true,"#] {
            let tampered = answer.replacingOccurrences(of: #""text":"Hello!"#, with: extra + #""text":"Hello!"#)
            #expect(drafts(tampered, for: offer).isEmpty)
        }
        for bad in ["\\u0000", "\\u001b", "\\u202e", String(repeating: "a", count: 65537)] {
            #expect(drafts(answer.replacingOccurrences(of: "Hello!", with: bad), for: offer).isEmpty)
        }
    }

    /// Real host, admission, model policy, presentation commit, project binding
    /// and one-use ticket. Synthetic MLX and HTTPS responses, no weights or account.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func draftingDoesNotReadOrWriteTheChosenFiles(pairedCloud: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let sender = pairedCloud ? f.peer : f.owner
        let service: AidesService
        let library: LocalModelLibrary
        let model: ModelProfile
        if pairedCloud {
            service = try await AidesService(host: f.service.host, cloudCatalog: { _, _ in
                [.init(id: "gpt-test", name: "Fixture")]
            })
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: f.owner)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id, deviceID: f.owner)
            model = try #require(enabled.chatModels.first { $0.kind == .openAI })
            library = service.localModels
        } else {
            service = f.service
            library = try await ReviewTestLibrary(root: f.root, store: service.store).library
            model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        }
        let original = f.folder.appending(path: "private-existing.txt")
        try Data("PRIVATE-ORIGINAL".utf8).write(to: original)
        let message = NewMessage(text: Self.question, modelID: model.id, approveCloud: pairedCloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: message, deviceID: sender)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { request in
            #expect(pairedCloud)
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            for secret in ["PRIVATE-ORIGINAL", original.lastPathComponent, sender.uuidString, "fixture-key"] {
                #expect(!wire.contains(secret))
            }
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["tools"] == nil)
            let instructions = try #require(body["instructions"] as? String)
            let header = try #require(instructions.split(separator: "\n").first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
            let output = String(header) + "\n" + Self.fileBody
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": output]]]
            ], "usage": ["input_tokens": 100, "output_tokens": 12]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, onText in
                let context = request.context
                #expect(request.provider == .mlx && context.currentMessage.text == Self.question)
                #expect(context.attachments.isEmpty && context.excerpts.isEmpty && context.history.isEmpty)
                let prompt = context.applicationInstructions + context.blocks.map(\.text).joined()
                #expect(!prompt.contains("PRIVATE-ORIGINAL") && !prompt.contains("private-existing.txt"))
                #expect(!prompt.contains(original.path))
                let header = try #require(context.applicationInstructions.split(separator: "\n")
                    .first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
                let output = String(header) + "\n" + Self.fileBody
                await onText(output)
                return ModelOutput(text: output, inputTokens: 100, outputTokens: 12)
            })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let runner = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
        let status = await runner.run()
        let state = await service.store.snapshot()
        try #require(status == .completed)
        #expect(state.app.metrics.requests == 1)
        #expect(claim.run.editSeal == nil && claim.run.operationSeal == nil)
        #expect(state.context.requests[claim.run.id]?.editIntent == nil)
        let run = claim.run.id
        let items: [ProjectEditInput] = [
            .init(kind: .create, name: "welcome.txt", model: true),
            .init(kind: .create, name: "custom.txt", text: "Manual"),
            .init(kind: .modify, name: original.lastPathComponent, model: true)
        ]
        let binding = try #require(state.chatState.projects.first?.checkBinding)
        let ticket = try ProjectEditChoice(run: run, binding: binding.id, device: f.owner, folder: f.folder,
                                           items: items).stage(in: service.host.directory)
        let record = try OperationGateway(registry: registry).prepareEdits(run: run, request: .init(ticket: ticket),
                                                                         device: f.owner, state: state)
        #expect(record.plan.items.map(\.after) == ["Hello!\r\n", "Manual", "欢迎！\n"])
        #expect(record.plan.items.allSatisfy { $0.status == .pending })
        #expect(record.plan.items.last?.before == "PRIVATE-ORIGINAL")
        #expect(try Data(contentsOf: original) == Data("PRIVATE-ORIGINAL".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "welcome.txt").path))
        #expect(!String(decoding: try AppJSON.encoder().encode(state.chatState), as: UTF8.self).contains("PRIVATE-ORIGINAL"))

        func rejected(_ snapshot: ServerState, _ inputs: [ProjectEditInput]) -> Bool {
            (try? ProjectEditCandidates.resolve(run: run, items: inputs, state: snapshot)) == nil
        }
        #expect(rejected(state, [items[0]]))
        #expect(rejected(state, [items[0], items[0]]))
        #expect(rejected(state, [items[0], .init(kind: .delete, name: "other.txt", model: true)]))
        #expect(rejected(state, [items[0], .init(kind: .create, name: "other.txt", text: "injected", model: true)]))
        var changed = state
        changed.app.devices.removeAll { $0.id == sender }
        #expect(rejected(changed, items))
        changed = state
        changed.context.calls.removeAll()
        #expect(rejected(changed, items))
        changed = state
        changed.context.forgotten[claim.origin] = true
        #expect(rejected(changed, items))
        changed = state
        changed.context.forgotten[run] = true
        #expect(rejected(changed, items))
        changed = state
        changed.app.chats[0].archivedAt = .now
        #expect(rejected(changed, items))
        changed = state
        changed.context.traces[run]?.restricted = true
        #expect(rejected(changed, items))
        changed = state
        changed.context.requests[run]?.attemptID = UUID()
        #expect(rejected(changed, items))
        changed = state
        changed.app.chats[0].messages[0] = Message(Self.question + "!", role: .user, id: claim.origin)
        #expect(rejected(changed, items))
        changed = state
        let blocks = try #require(changed.app.chats[0].messages[1].presentation?.blocks)
        changed.app.chats[0].messages[1].presentation = .init(blocks: Array(blocks.reversed()))
        #expect(rejected(changed, items))
        changed = state
        changed.app.chats[0].messages[1] = Message(Self.body, role: .assistant, id: run)
        #expect(rejected(changed, items))
        #expect(try ProjectEditCandidates.resolve(run: run, items: [items[1]], state: changed).isEmpty)
    }
}
