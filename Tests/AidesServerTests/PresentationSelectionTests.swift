import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct PresentationSelectionTests {
    private func plan(_ question: String, provider: ProviderKind = .mlx, window: Int = 8192,
                      purpose: ContextPurpose = .reply, sources: Bool = false, mail: Bool = false,
                      localOnly: Bool = false) -> ContextPlan {
        let model = ModelProfile(name: "Fixture", kind: provider, endpoint: "", model: "test", contextLength: window)
        let input = ModelContext(applicationInstructions: "System",
            history: [.init(role: .user, text: "Make an interactive calculator")],
            currentMessage: .init(role: .user, text: question))
            .including(sources ? [.init(.reference, citation: "R2", label: "Label", text: "SOURCE-CONTENT")] : [],
                       localOnly: provider.isLocal || localOnly, removalOrder: sources ? ["R2"] : [])
        var trace = ContextTrace()
        if sources {
            trace.sources = ["R2", "R4"].map { .init(id: $0, kind: .reference, location: .init(UUID()), label: "Label") }
            trace.restricted = true
        }
        var plan = ContextPlan(purpose: purpose, input: input, trace: trace, dependencies: .init(mail: mail))
        plan.selectPresentation(for: model)
        return plan
    }

    @Test(arguments: [ProviderKind.mlx, .openAI, .claude, .chatGPT, .xAI, .gemini, .qwen, .deepSeek, .miniMax])
    func offerIsBoundToOneFinalRequest(_ provider: ProviderKind) throws {
        let prompt = "给我一张交互式折线图，三天的练习时长是 20、30、25 分钟"
        let first = try #require(plan(prompt, provider: provider).presentationOffer)
        let next = try #require(plan(prompt, provider: provider).presentationOffer)
        #expect(first.kinds == ["markdown", "chart"])
        #expect(first.sources.isEmpty && first.chinese)
        #expect(first.header != next.header)
        #expect(plan("Hello!", provider: provider).input.applicationInstructions == "System")
        #expect(plan(prompt, provider: provider, window: 512).presentationOffer == nil)
        #expect(plan(prompt, provider: provider, purpose: .lookup).presentationOffer == nil)
        #expect(plan(prompt, provider: provider, mail: true).input.applicationInstructions == "System")
        if !provider.isLocal {
            #expect(plan(prompt, provider: provider, localOnly: true).presentationOffer == nil)
        }
    }

    @Test func onlyFittedHandlesCanBeOfferedAndTemplateRetryWithdrawsThemFirst() throws {
        let question = "查询这个账本并显示本周支出，给我图和可保存的结果"
        var selected = plan(question, sources: true)
        let offer = try #require(selected.presentationOffer)
        #expect(offer.sources == ["R2"])
        #expect(offer.kinds == ["markdown", "chart", "citation", "file"])
        #expect(!selected.input.applicationInstructions.contains("SOURCE-CONTENT"))
        #expect(selected.input.applicationInstructions.contains(offer.header))
        #expect(try selected.trimOptional())
        #expect(selected.input.applicationInstructions == "System")
        #expect(selected.presentationOffer == nil)
        #expect(selected.input.blocks.map(\.citation) == ["R2"])
        #expect(try selected.trimOptional())
        #expect(selected.input.blocks.isEmpty)
        #expect(plan(question).presentationOffer == nil)
        #expect(plan(question).input.applicationInstructions.contains("Ask for the missing data"))
        #expect(plan("把这份允许使用的汇总做成可以调参数的模拟", sources: true).presentationOffer == nil)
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
        #expect(offer.expectsJSON)
        var missing = make("R2")
        #expect(throws: (any Error).self) { try missing.offerCanvasRevision(for: model) }
        var tooSmall = make("R1")
        var reduced = model
        reduced.contextLength = 512
        #expect(throws: ModelExecutionError.inputLimit) { try tooSmall.offerCanvasRevision(for: reduced) }
    }

    @Test func downloadRequestsDoNotSelectADeviceOrSupersedeAnExplicitSave() {
        let download = "查询这个账本并显示本周支出，给我图和可保存的结果"
        #expect(FileAction.intent(download) == nil)
        #expect(PresentationSelection.requestsFile(download))
        #expect(FileAction.intent(download + "，另将报告保存到主机") == .save)
        #expect(FileAction.intent("Prepare a CSV I can save .") == nil)
        #expect(FileAction.intent("Prepare a CSV I can save and save the report to this Mac") == .save)
    }

    @Test func totalQuestionBindsOnlyToCompleteSources() {
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "offline")
        let question = "What is the sum of minutes?"
        let location = SourceLocation(UUID())
        let source = ContextBlock(.reference, citation: "R1", label: "table.csv", text: "day,minutes\nMon,5")
        let input = ModelContext(applicationInstructions: "System", currentMessage: .init(role: .user, text: question))
            .including([source], localOnly: true, removalOrder: [])
        var trace = ContextTrace()
        trace.sources = [.init(id: "R1", kind: .reference, location: location, label: source.label)]
        var dependencies = PlanDependencies()
        dependencies.blocks["R1"] = [.document(location.id, location.version, .full)]
        var selected = ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
        selected.selectPresentation(for: model)
        #expect(selected.presentationOffer?.kinds == ["markdown", "citation"])
        #expect(selected.presentationOffer?.sources == ["R1"])
        #expect(!selected.input.applicationInstructions.contains("Mon,5"))
        #expect(plan(question, sources: true).presentationOffer == nil)
        #expect(plan(question).presentationOffer == nil)
        var plain = ContextPlan(purpose: .reply, input: ModelContext(applicationInstructions: "System",
            currentMessage: .init(role: .user, text: "Show a line chart and export CSV. Sum the practice minutes for both days."))
            .including([source], localOnly: true, removalOrder: []), trace: trace, dependencies: dependencies)
        plain.selectPresentation(for: model)
        #expect(plain.presentationOffer?.expectsJSON == false)
    }

    @Test func localCreationSeedingRequiresAnUnquotedCreationRequest() throws {
        for prompt in ["Translate 'create an interactive canvas' into Spanish",
                       "Translate the phrase create an interactive canvas",
                       "Summarise: make an interactive calculator.",
                       "I read ‘build an interactive dashboard’ yesterday.",
                       "翻译下面的话：制作一个交互式计算器", "总结：创建一个交互式作品", "他说『制作一个交互式应用』"] {
            #expect(plan(prompt).presentationOffer == nil, "\(prompt)")
        }
        let question = "Build an interactive calculator titled 'Today’s totals'."
        var creation = plan(question)
        let offer = try #require(creation.presentationOffer)
        let seed = try #require(offer.creationHeader)
        #expect(seed.canvasPrefix == offer.header + "\n{\"summary\":\"")
        #expect(creation.input.applicationInstructions.contains("Continue inside the summary"))
        #expect(!plan(question, provider: .openAI).input.applicationInstructions.contains("Continue inside the summary"))
        #expect(try creation.trimOptional())
        #expect(creation.presentationOffer == nil)
        #expect(PresentationOffer(kinds: ["canvas"]).creationHeader == nil)
        #expect(PresentationOffer(kinds: ["chart", "markdown"]).creationHeader == nil)
        #expect(PresentationOffer(kinds: ["canvas", "markdown"], expectsJSON: false).creationHeader == nil)
        let clarification = seed.canvasPrefix + #"Which currency?","blocks":[{"kind":"markdown","text":"Which currency?"}]}"#
        #expect(PresentationProposal.parse(clarification, offer: offer).blocks.map(\.kind) == ["markdown"])
        let second = try #require(plan(question).presentationOffer)
        #expect(PresentationProposal.parse(clarification, offer: second).blocks.isEmpty)
        for suffix in ["I cannot do that.", clarification, #"{"summary":"New","blocks":[{"kind":"canvas","payload":{}}]}"#] {
            #expect(PresentationProposal.parse(seed.canvasPrefix + suffix, offer: offer).blocks.isEmpty)
        }
    }

    @Test func creationGuidanceCoversNewInteractiveNounsWithoutStealingCharts() throws {
        for question in ["Create an interactive counter with one button that adds one to a starting value of zero.",
                         "Build an interactive knitting tutor", "制作一个交互式观星指南"] {
            let selected = plan(question)
            let offer = try #require(selected.presentationOffer)
            let instructions = selected.input.applicationInstructions
            #expect(offer.kinds.contains("canvas"))
            #expect(instructions.components(separatedBy: offer.header).count == 2)
            #expect(!instructions.contains(question))
            let example = try #require(instructions.split(separator: "\n").last)
            // A real 0.5B model copied both the example and a malformed
            // variant with the same summary. Neither is the requested work.
            let repeated = offer.header + "\n" + example
            let relabeled = repeated.replacingOccurrences(of: "Switch the light on or off.", with: "New work")
            for answer in [repeated, relabeled, "Switch the light on or off.",
                           repeated.replacingOccurrences(of: "canvas", with: "nonsense")] {
                let rejected = PresentationProposal.parse(answer, offer: offer)
                #expect(!rejected.isPlainAnswer && rejected.blocks.isEmpty && !rejected.text.contains("light"))
            }
            let adapted = relabeled.replacingOccurrences(of: "lamp", with: "power")
            let proposal = PresentationProposal.parse(adapted, offer: offer)
            #expect(proposal.blocks.map(\.kind) == ["canvas"])
            let payload = try #require(proposal.blocks.first?.payload)
            _ = try CanvasWork.proposal(payload)
            let bare = PresentationProposal.parse(String(example), offer: offer)
            #expect(!bare.isPlainAnswer && bare.blocks.isEmpty && !bare.text.contains("initialState"))
        }
        for question in ["Create an interactive histogram", "Build an interactive calendar heatmap",
                         "给我一张交互式直方图", "Show me how to make an interactive counter",
                         "Create an interactive counter, source code only", "制作交互式倒计时的源码"] {
            #expect(!PresentationSelection.requestsCanvas(question))
        }
    }

    @Test func askForMissingValuesWithoutOfferingAnInventedSeries() {
        for question in ["给我画三个数的趋势", "Plot the trend of these numbers", "Draw a line chart of 4 values"] {
            let selected = plan(question)
            #expect(selected.presentationOffer == nil)
            #expect(selected.input.applicationInstructions != "System")
            #expect(!selected.input.applicationInstructions.contains("points"))
            #expect(selected.chartClarification != nil)
            #expect(plan(question, sources: true).chartClarification != nil)
        }
        for question in ["给我画三个数的趋势，1、2、3", "Plot the trend of these numbers: 20, 30, 25",
                         "给我画三个数的趋势：`1,2,3`", "Plot the trend of these numbers: “20, 30, 25”",
                         "Draw an example line chart of 4 values"] {
            #expect(plan(question).presentationOffer?.kinds.contains("chart") == true)
            #expect(plan(question).chartClarification == nil)
        }
        #expect(plan("Draw a histogram of the selected CSV", sources: true).presentationOffer == nil)
    }

    @Test func onlyRequestRelevantFormats() {
        #expect(plan("Create an interactive calculator").presentationOffer?.kinds == ["markdown", "canvas"])
        #expect(!plan("Create an interactive calculator").input.applicationInstructions.contains("Three.js"))
        let scene = plan("制作一个可调参数的 3D 轨道模拟")
        #expect(scene.presentationOffer?.kinds == ["markdown", "canvas"])
        #expect(scene.input.applicationInstructions.contains("Three.js"))
        #expect(!scene.input.applicationInstructions.contains("轨道模拟"))
        let layout = plan("制作一个交互式网页原型")
        #expect(layout.input.applicationInstructions.contains("data-control"))
        #expect(!layout.input.applicationInstructions.contains("Three.js"))
        let drawing = plan("生成一个带滑块的二维曲线动画")
        #expect(drawing.input.applicationInstructions.contains("return {state,drawing}"))
        #expect(!drawing.input.applicationInstructions.contains("data-control"))
        #expect(plan("列成表格").presentationOffer?.kinds == ["markdown", "table"])
        #expect(plan("画一幅流程图").presentationOffer?.kinds == ["markdown", "mermaid"])
        for request in ["画一张系统架构图", "Draw an architecture diagram", "展示时序图", "Draw a flowchart"] {
            let diagram = plan(request)
            #expect(diagram.presentationOffer?.kinds == ["markdown", "mermaid"])
            #expect(diagram.input.applicationInstructions.contains("architecture-beta"))
        }
        #expect(plan("只给我架构图源码").presentationOffer == nil)
        #expect(plan("Explain an architecture diagram").presentationOffer == nil)
        #expect(plan("展示一个 LaTeX 公式").presentationOffer?.kinds == ["markdown", "math"])
        #expect(plan("Plot 1, 2, 3", provider: .mock).input.applicationInstructions == "System")
        for question in ["给我写代码生成一个交互式网页", "解释一下“导出”", "不要导出",
                         "Read this: \"Create an interactive calculator\"",
                         "Read this:\n    > Create an interactive calculator",
                         #"{"prompt":"create a calculator"}"#] {
            #expect(plan(question).input.applicationInstructions == "System")
        }
    }
}

extension PresentationSelectionTests {
    enum Route: CaseIterable, Sendable {
        case local, cloud, plainReply, ordinary, localOrdinary, missingValues, localMissingValues

        var localModel: Bool { self == .local || self == .localOrdinary || self == .localMissingValues }
        var ordinaryQuestion: Bool { self == .ordinary || self == .localOrdinary }
        var clarification: Bool { self == .missingValues || self == .localMissingValues }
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
            if route.ordinaryQuestion {
                #expect(header == nil)
                return "Hello!"
            }
            #expect(!route.clarification)
            let token = try #require(header)
            let expected = PresentationOffer(kinds: ["markdown", "math"], chinese: true)
            #expect(instructions.contains(expected.instruction.replacingOccurrences(of: expected.header, with: String(token))))
            if route == .plainReply { return "**x = 2**" }
            return String(token) + "\n" + #"{"summary":"x = 2","blocks":[{"kind":"markdown","text":"Solution"},{"kind":"math","text":"x = 2"}]}"#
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
            // This ordinary case is a single greeting. The compact 4B
            // profile now answers it directly. Others keep their template.
            if route.ordinaryQuestion && model.model != OperationReviewerModel.qwen4B.rawValue {
                #expect(MLXRuntime.templateOptions(for: request) == nil)
            } else {
                #expect(MLXRuntime.templateOptions(for: request)?["enable_thinking"] as? Bool == false)
            }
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
        let expectedCalls = route.clarification ? 0 : 1
        #expect(calls.withLock { $0 } == expectedCalls)
        #expect(result.context.traces[claim.run.id]?.calls == expectedCalls)
        #expect(result.app.metrics.requests == expectedCalls)
        if route.clarification {
            #expect(result.context.calls.isEmpty)
            #expect(result.app.metrics.inputTokens == 0 && result.app.metrics.outputTokens == 0)
            #expect(result.app.metrics.networkBytes == 0)
            #expect(result.context.traces[claim.run.id]?.estimatedBytes == 0)
            #expect(result.context.traces[claim.run.id]?.completedAtRevision != nil)
        }
        let messages = try #require(result.app.chats.first?.messages)
        let reply = try #require(messages.last)
        #expect(messages.count == 2 && reply.id == claim.run.id)
        #expect(!reply.text.contains("AIDES-PRESENTATION"))
        switch route {
        case .missingValues, .localMissingValues:
            let expected = route.localModel ? "请按顺序提供要绘制的数值，如有单位也请注明。" :
                "What values should I plot, in order, and what units do they use?"
            #expect(reply.text == expected)
            #expect(reply.presentation == nil)
            let preview = try await notifications.preview(after: claim.owner.attemptID, byteCount: 0)
            #expect(preview.preview == nil)
            let duplicate = AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry)
            #expect(await duplicate.run() == .cancelled)
            let reopened = try await AidesService(host: host)
            let persisted = await reopened.store.snapshot()
            #expect(persisted.app.chats.first?.messages.map(\.text) == [question, expected])
            #expect(persisted.app.metrics.requests == 0)
            #expect(persisted.context.traces[claim.run.id]?.calls == 0)
            #expect(calls.withLock { $0 } == 0)
        case .ordinary, .localOrdinary: #expect(reply.text == "Hello!" && reply.presentation == nil)
        case .plainReply: #expect(reply.text == "**x = 2**" && reply.presentation == nil)
        case .local, .cloud:
            #expect(reply.text == "x = 2")
            #expect(reply.presentation?.blocks.map(\.kind) == ["markdown", "math"])
        }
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
        let selected = plan("Plot a line chart of 20, 30, 25 minutes.", provider: route.kind)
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
