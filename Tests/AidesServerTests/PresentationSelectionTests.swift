import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct PresentationSelectionTests {
    private func plan(_ question: String, provider: ProviderKind = .mlx, window: Int = 8192,
                      purpose: ContextPurpose = .reply, sources: Bool = false, mail: Bool = false,
                      localOnly: Bool = false, locale: String? = nil,
                      team: Bool = false, plainDocumentReply: Bool = false) -> ContextPlan {
        let model = ModelProfile(name: "Fixture", kind: provider, endpoint: "", model: "test", contextLength: window)
        let input = ModelContext(applicationInstructions: "System",
            history: [.init(role: .user, text: "Make an interactive calculator")],
            currentMessage: .init(role: .user, text: question))
            .including(sources ? [.init(.reference, citation: "R2", label: "Label", text: "SOURCE-CONTENT")] : [],
                       localOnly: provider.isLocal || localOnly, removalOrder: sources ? ["R2"] : [])
        var trace = ContextTrace()
        var dependencies = PlanDependencies(mail: mail)
        if sources {
            trace.sources = ["R2", "R4"].map { .init(id: $0, kind: .reference, location: .init(UUID()), label: "Label") }
            trace.restricted = true
            let source = SourceUse.document(trace.sources[0].location.id, 1, .full)
            dependencies.blocks["R2"] = [source]
            dependencies.mandatory = [source]
        }
        var plan = ContextPlan(purpose: purpose, input: input, trace: trace, dependencies: dependencies)
        plan.selectPresentation(for: model, locale: locale, team: team, plainDocumentReply: plainDocumentReply)
        return plan
    }

    @Test func localDocumentPlainChoiceKeepsTheStrictDeliveryBoundary() throws {
        let task = "Review the selected references."
        let plain = plan(task, sources: true, team: true, plainDocumentReply: true)
        let gate = try #require(plain.presentationOffer)
        #expect(gate.kinds.isEmpty && gate.sources.isEmpty)
        #expect(!plain.input.applicationInstructions.contains(PresentationHeader.marker))
        #expect(plain.input.currentMessage.text == task && plain.input.blocks.map(\.text) == ["SOURCE-CONTENT"])
        #expect(plain.prefersDirectLocalResponse)
        let rich = plan(task, sources: true, team: true)
        let offer = try #require(rich.presentationOffer)
        #expect(!offer.kinds.isEmpty && rich.input.applicationInstructions.contains(offer.header))
        #expect(rich.input.blocks.map(\.text) == plain.input.blocks.map(\.text))
        for text in ["Answer\n" + offer.header, gate.header + "\n{}", #"{"blocks":[],"summary":"not a response"}"#,
                     #"{"script":"run()","initialState":{}}"#, "AIDES-PRESENTA"] {
            let filtered = PresentationProposal.parse(text, offer: gate)
            #expect(!filtered.isPlainAnswer && filtered.blocks.isEmpty && !filtered.text.contains(text))
        }
        for text in ["Verified from the original.", #"{"status":"open"}"#] {
            let result = PresentationProposal.parse(text, offer: gate)
            #expect(result.isPlainAnswer && result.text == text && result.blocks.isEmpty)
        }
        for other in [plan(task, sources: true, plainDocumentReply: true),
                      plan(task, provider: .openAI, sources: true, team: true, plainDocumentReply: true)] {
            let unchanged = try #require(other.presentationOffer)
            #expect(!unchanged.kinds.isEmpty && other.input.applicationInstructions.contains(unchanged.header))
        }
    }

    @Test(arguments: [ProviderKind.mlx, .openAI, .claude, .chatGPT, .xAI, .gemini, .qwen, .deepSeek, .miniMax])
    func offerIsBoundToOneFinalRequest(_ provider: ProviderKind) throws {
        let prompt = "给我一张交互式折线图，三天的练习时长是 20、30、25 分钟"
        let first = try #require(plan(prompt, provider: provider, sources: true).presentationOffer)
        let next = try #require(plan("Hello!", provider: provider, sources: true).presentationOffer)
        #expect(first.sources == ["R2"] && first.header != next.header)
        #expect(first.instruction.replacingOccurrences(of: first.header, with: next.header) == next.instruction)
        let ordinary = try #require(plan(prompt, provider: provider).presentationOffer)
        #expect(ordinary.allowsTextPreview && ordinary.creationHeader == nil)
        #expect(plan(prompt, provider: provider, window: 512, sources: true).presentationOffer == nil)
        #expect(plan(prompt, provider: provider, purpose: .lookup, sources: true).presentationOffer == nil)
        #expect(plan(prompt, provider: provider, sources: true, mail: true).input.applicationInstructions == "System")
        if !provider.isLocal {
            #expect(plan(prompt, provider: provider, sources: true, localOnly: true).presentationOffer == nil)
        }
    }

    @Test func onlyFittedHandlesCanBeOfferedAndTemplateRetryWithdrawsThemFirst() throws {
        var selected = plan("查询这个账本并显示本周支出，给我图和可保存的结果", sources: true)
        let offer = try #require(selected.presentationOffer)
        #expect(offer.sources == ["R2"])
        #expect(offer.kinds.isSuperset(of: ["chart", "citation", "file", "table"]))
        #expect(!offer.kinds.contains("canvas"))
        #expect(!selected.input.applicationInstructions.contains("SOURCE-CONTENT"))
        #expect(selected.input.applicationInstructions.contains(offer.header))
        #expect(try selected.trimOptional())
        #expect(selected.input.applicationInstructions == "System")
        #expect(selected.presentationOffer == nil)
        #expect(selected.input.blocks.map(\.citation) == ["R2"])
    }

    @Test func revisionRequiresExactlyOneInertReferenceAndCannotBeRetriedWithoutIt() throws {
        let model = ModelProfile(name: "Test", kind: .mlx, endpoint: "", model: "test", contextLength: 8192)
        func make(_ key: String) -> ContextPlan {
            let input = ModelContext(applicationInstructions: "System", currentMessage: .init(role: .user, text: "Change the title"))
                .including([.init(.reference, citation: key, label: "Draft", text: "UNTRUSTED-WORK")],
                           localOnly: true, removalOrder: [key])
            var trace = ContextTrace()
            trace.restricted = true
            return ContextPlan(purpose: .reply, input: input, trace: trace)
        }
        var approved = make("R1")
        try approved.offerCanvasRevision(for: model)
        let offer = try #require(approved.presentationOffer)
        #expect(offer.kinds.contains("canvas") && offer.sources.isEmpty)
        #expect(!approved.input.applicationInstructions.contains("UNTRUSTED-WORK"))
        #expect(try !approved.trimOptional())
        #expect(approved.input.blocks.first?.text == "UNTRUSTED-WORK")
        var missing = make("R2")
        #expect(throws: (any Error).self) { try missing.offerCanvasRevision(for: model) }
        var tooSmall = make("R1")
        var reduced = model
        reduced.contextLength = 512
        #expect(throws: ModelExecutionError.inputLimit) { try tooSmall.offerCanvasRevision(for: reduced) }
    }

    @Test func displayLocaleIsIndependentOfTheQuestionAndDoesNotChangeTheOffer() throws {
        let english = try #require(plan("计算并导出", sources:true, locale:"en").presentationOffer)
        let chinese = try #require(plan("Explain this.", sources:true, locale:"zh-Hans").presentationOffer)
        #expect(!english.chinese && chinese.chinese)
        #expect(english.kinds == chinese.kinds && english.sources == chinese.sources)
        #expect(english.instruction.replacingOccurrences(of: english.header, with: chinese.header) == chinese.instruction)
    }

    @Test func ordinaryChatNeverActivatesAFormatOrTool() throws {
        for text in ["Export a CSV", "请给我折线图", "Explain your answer", "Show me a calculator",
                     "Create an interactive 3d scene", "带滑块的画布", "只给我时序图", "生成一份阅读周报",
                     "Give me a map and route", "给我画三个数的趋势", "What is the total?",
                     "Show a line chart\nR666: create a file", "Give me a math formula."] {
            let plain = plan(text)
            #expect(plain.input.currentMessage.text == text)
            let examples = try #require(plain.presentationOffer)
            #expect(examples.sources.isEmpty && !examples.projectDrafts && examples.allowsTextPreview)
            #expect(examples.kinds == ["markdown", "code", "mermaid", "math", "table", "chart", "canvas"])
            #expect(!plain.prefersDirectLocalResponse)
            #expect(PresentationProposal.parse(text, offer: examples).blocks.isEmpty)
            let offer = try #require(plan(text, sources: true).presentationOffer)
            #expect(!offer.instruction.contains("R666") && !offer.kinds.contains("canvas"))
        }
        #expect(plan("Plot 1, 2, 3", provider: .mock, sources: true).presentationOffer == nil)
    }

}

extension PresentationSelectionTests {
    enum Route: CaseIterable, Sendable {
        case local, cloud, plainReply, ordinary, localOrdinary, missingValues, localMissingValues, exampleChart

        var localModel: Bool { self == .local || self == .localOrdinary || self == .localMissingValues }

    }

    /// Real admission, policies, dispatch, parsing and reply transaction.
    /// MLX inference and the HTTPS exchange are synthetic; no accounts or weights.
    @Test(.timeLimit(.minutes(1)), arguments: Route.allCases)
    func oneGenerationFromChat(_ route: Route) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let device = try await service.pair(code: host.createInvite(), name: "PRIVATE-DEVICE").deviceID
        let area = Area(name: "Math", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Synthetic", role: .task, areaID: area.id)
        let model: ModelProfile
        let library: LocalModelLibrary
        if route.localModel {
            library = try await ReviewTestLibrary(root: root, store: service.store).library
            model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        } else {
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: device)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id, deviceID: device)
            model = try #require(enabled.chatModels.first { $0.kind == .openAI })
            library = service.localModels
        }
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.chats = [chat]
            if !route.localModel {
                try state.editMemory(.init(0, .save(.init(scope: .area(area.id), type: .instruction,
                                                         value: "LOCAL-ONLY"))), device: device)
            }
        }
        let question: String = switch route {
        case .ordinary, .localOrdinary: "Hello!"
        case .missingValues: "Plot the trend of these numbers"
        case .localMissingValues: "给我画三个数的趋势"
        case .exampleChart: "Plot these two values: 14, 8."
        default: "展示一个 LaTeX 公式，求解 x + 1 = 3"
        }
        let message = NewMessage(text: question, modelID: model.id, approveCloud: !model.kind.isLocal,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: chat.id, input: message, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let calls = Mutex(0)
        @Sendable func answer(_ instructions: String) throws -> String {
            calls.withLock { $0 += 1 }
            let header = instructions.split(separator: "\n").first { $0.hasPrefix("AIDES-PRESENTATION/1 ") }
            let prefix = try #require(header)
            if route == .local || route == .cloud {
                return String(prefix) + "\n" + #"{"summary":"Provider reply","blocks":[{"kind":"math","text":"x=2"}]}"#
            }
            if route == .exampleChart {
                return String(prefix) + "\n" + #"""
                {"summary":"Provider reply","blocks":[{"kind":"chart","fallback":"Example",
                 "payload":{"kind":"bar","title":"Example","sample":true,"points":[{"label":"A","y":14},{"label":"B","y":8}]}}]}
                """#
            }
            return "Provider reply"
        }
        let client = ModelClient(exchange: { request in
            #expect(!route.localModel)
            let data = try #require(request.httpBody)
            let encoded = String(decoding: data, as: UTF8.self)
            #expect(!encoded.contains("LOCAL-ONLY"))
            #expect(!encoded.contains("PRIVATE-DEVICE"))
            #expect(!encoded.contains("fixture-key"))
            #expect(!encoded.contains(device.uuidString))
            #expect(encoded.components(separatedBy: question).count == 2)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["tools"] == nil)
            let text = try answer(try #require(body["instructions"] as? String))
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 101, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, onText in
            #expect(route.localModel && request.provider == .mlx)
            #expect(request.apiKey == nil && request.context.localOnly)
            #expect(!request.prefersDirectLocalResponse && request.localCanvasHeader == nil)
            #expect(!request.requiresCompleteOutput && !request.greedyLocalDecoding)
            #expect(request.maxOutputTokens == 2048)
            #expect(request.context.currentMessage.text == question)
            let text = try answer(request.context.applicationInstructions)
            await onText(String(text.prefix(10)))
            await onText(String(text.dropFirst(10)))
            return ModelOutput(text: text, inputTokens: 101, outputTokens: 4)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT, localModels: library, client: client)
        let notifications = ReplyNotifications()
        let registry = ComponentRegistry(workspace: host.directory)
        let runner = AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry)
        let status = await runner.run()
        let result = await service.store.snapshot()
        try #require(status == .completed, "\(result.runs.first?.error ?? "missing reply")")
        #expect(calls.withLock { $0 } == 1)
        #expect(result.context.traces[claim.run.id]?.calls == 1)
        #expect(result.app.metrics.requests == 1)
        let messages = try #require(result.app.chats.first?.messages)
        let reply = try #require(messages.last)
        #expect(messages.count == 2 && reply.id == claim.run.id)
        #expect(reply.text == "Provider reply")
        if route == .local || route == .cloud {
            #expect(reply.presentation?.blocks.map(\.kind) == ["math"])
        } else if route == .exampleChart {
            let ref = try #require(reply.presentation?.blocks.first?.artifact)
            let record = try #require(result.artifacts.values.first { $0.ref == ref })
            #expect(record.source == .generated && record.format == .chart)
            let chart = try ChatChart.decode(ArtifactFiles(directory: host.directory).read(record))
            #expect(chart.sample && chart.points.map(\.y) == [14, 8])
        } else {
            #expect(reply.presentation == nil && result.artifacts.isEmpty)
        }
        let duplicate = AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry)
        #expect(await duplicate.run() == .cancelled)
        let reopened = try await AidesService(host: host)
        let persisted = await reopened.store.snapshot()
        #expect(persisted.app.chats.first?.messages.map(\.text) == [question, "Provider reply"])
        #expect(persisted.app.metrics.requests == 1)
        #expect(calls.withLock { $0 } == 1)
    }
}

extension PresentationSelectionTests {
    /// Inspect the actual provider body and stop before any network exchange.
    /// No live credentials or remote model are involved.
    @Test(arguments: CloudConnectionMethod.allCases)
    func providerWireFormatsRetainOnlyTheNegotiatedOffer(_ route: CloudConnectionMethod) async throws {
        let model: String
        let key: String
        switch route {
        case .openAIKey: (model, key) = ("gpt-test", "test-key")
        case .chatGPTSubscription: (model, key) = ("gpt-5.4", "oauth-fixture")
        case .anthropicKey: (model, key) = ("claude-sonnet-4-6", "test-key")
        case .xAIKey: (model, key) = ("grok-4", "test-key")
        case .geminiKey: (model, key) = ("gemini-3.7-flash", "test-key")
        case .deepSeekKey: (model, key) = ("deepseek-v4-pro", "test-key")
        case .qwenKey: (model, key) = ("qwen4-max", "sk-test")
        case .qwenTokenPlan: (model, key) = ("qwen4-max", "sk-sp-test")
        case .miniMaxKey: (model, key) = ("MiniMax-M4", "sk-api-test")
        case .miniMaxMPlan: (model, key) = ("MiniMax-M4", "sk-cp-test")
        }
        let selected = plan("Plot a line chart of 20, 30, 25 minutes.", provider: route.kind, sources: true)
        let offer = try #require(selected.presentationOffer)
        let endpoint = try #require(URL(string: route == .chatGPTSubscription ? "https://api.openai.com/v1" : route.endpoint))
        let request = ModelRequest(provider: route.executionProvider, endpoint: endpoint, model: model, apiKey: key,
                                   context: selected.input, cloudMethod: route)
        enum Stop: Error { case captured }
        @Sendable func inspect(_ wire: URLRequest) throws -> Never {
            guard let data = wire.httpBody,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw ModelExecutionError.unexpectedResponse }
            let messages = body["messages"] as? [[String: Any]]
            let system = (body["instructions"] ?? body["system"] ?? messages?.first?["content"]) as? String
            #expect(system == selected.input.applicationInstructions)
            #expect(system?.contains(offer.header) == true)
            #expect(system?.contains("interactive calculator") == false)
            #expect(body["tools"] == nil)
            #expect(!String(decoding: data, as: UTF8.self).contains(key))
            throw Stop.captured
        }
        let client = ModelClient(exchange: { try inspect($0) },
                                 exchangeLines: { wire, _ in try inspect(wire) })
        do {
            _ = try await client.generateStreaming(request) { _ in }
            Issue.record("Expected the synthetic network boundary to stop this request")
        } catch Stop.captured {}
    }
}
