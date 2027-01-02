import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Exercise the same selected CSV and question through chat admission, final
/// generation and durable artifact access. Only the two inference boundaries
/// are synthetic. The connector reads and artifact bytes are real.
struct MixedChatDeliveryTests {
    enum Route: CaseIterable, Sendable {
        case local, cloud, text, forged, truncatedHeader, truncatedBody, bareChart, conflict, plainConflict
        case noSum, noSumForged, noSumHeader, noSumBody
        case localChinese, localRephrased, localTruncated
        case localSelectedOnly, cloudSelectedOnly, oversizedSelection

        var selectedOnly: Bool { [.localSelectedOnly, .cloudSelectedOnly, .oversizedSelection].contains(self) }

        var usesMLX: Bool { [.local, .localChinese, .localRephrased, .localTruncated, .localSelectedOnly].contains(self) }

        var requestsSum: Bool {
            switch self {
            case .noSum, .noSumForged, .noSumHeader, .noSumBody: false
            default: true
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: Route.allCases)
    func oneDeliveryPerTurn(_ route: Route) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Test")] })
        let device = try await service.pair(code: host.createInvite(), name: "PRIVATE-DEVICE").deviceID
        let viewer = try await service.pair(code: host.createInvite(), name: "Viewer").deviceID
        let model: ModelProfile
        let library: LocalModelLibrary
        if route.usesMLX {
            library = try await ReviewTestLibrary(root: root, store: service.store).library
            model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        } else {
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: device)
            let key = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(key, deviceID: device)
            model = try #require(enabled.chatModels.first { $0.kind == .openAI })
            library = service.localModels
        }
        let area = Area(name: "Practice", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Practice", role: .task, areaID: area.id)
        let csv = "day,minutes\nMonday,20\nTuesday,30" +
            (route == .oversizedSelection ? String(repeating: "\nWednesday,40", count: 5500) : "")
        let question: String = switch route {
        case .localChinese: "给我折线图，并导出 CSV。用一句话回答两天共练习几分钟。"
        case .localRephrased: "Show a line chart and export CSV. Reply in a single sentence with the total number of minutes."
        default: "Show a line chart and export CSV." + (route.requestsSum ? " Sum the practice minutes for both days." : "")
        }
        let reads = Mutex<[UUID]>([])
        let registry = ComponentRegistry(workspace: host.directory, onDocumentRead: { id in
            reads.withLock { $0.append(id) }
        })
        let document = try await service.store.update { state in
            state.app.areas = [area]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var connector = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                             kind: .connector, entry: "documents")
            connector.eligible = true
            try state.bind(connector)
            let doc = LibraryDocument(binding: connector.id, name: "Practice.csv",
                                      digest: LocalImport.digest(Data(csv.utf8)), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try Data(csv.utf8).write(to: registry.file(doc.id))
            state.documents = [doc]
            return doc
        }
        let initial = await service.store.snapshot()
        let options = try OperationGateway(registry: registry).options(OptionsRequest(chat), device: device, in: initial)
        let option = try #require(options.options().first { $0.kind == .reference && $0.id == document.id })
        var selection = TurnSelection(revision: options.scope.revision)
        selection.modelID = model.id
        selection.connectionID = model.connectionID
        selection.credentialRevision = initial.app.cloudConnection(for: model)?.credentialRevision
        selection.approved = [option.id]
        selection.documents = [option.id]
        if route.selectedOnly { selection.selectedOnly = true }
        let message = NewMessage(text: question, modelID: model.id, approveCloud: !route.usesMLX,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: chat.id, input: message, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let notifications = ReplyNotifications()
        let calls = Mutex<[ContextPurpose]>([])
        @Sendable func plan(_ instructions: String, menu: String) -> String {
            calls.withLock { $0.append(.lookup) }
            #expect(!instructions.contains("AIDES-PRESENTATION"))
            #expect(menu.contains("search_resources(handle,query)") && menu.contains("Practice.csv"))
            return #"{"action":"answer"}"#
        }
        let summary = "Practice increased by 10 minutes. Total time was 50 minutes."
        @Sendable func answer(_ instructions: String) throws -> String {
            calls.withLock { $0.append(.reply) }
            let lines = instructions.split(separator: "\n")
            let header = try #require(lines.first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
            let line = try #require(lines.first { $0.hasPrefix("Allowed source tokens: ") })
            let source = line.dropFirst("Allowed source tokens: ".count).dropLast()
            #expect(!instructions.contains("Monday"))
            switch route {
            case .text: return summary
            case .localTruncated: return "{\"summar"
            case .localChinese: return "两天共练习了 999 分钟。"
            case .localRephrased: return "Total time was 999 minutes."
            case .plainConflict: return "Incorrect total 999 minutes."
            case .bareChart: return #"{"kind":"line","points":[{"y":15},{"y":15}]}"#
            case .conflict:
                return String(header) + "\n" + #"""
                {"summary":"Incorrect total 999 minutes.","blocks":[
                  {"kind":"markdown","text":"Incorrect total 999 minutes."},
                  {"kind":"chart","source":"\#(source)","fallback":"999","payload":{"kind":"line","title":"999"}}]}
                """#
            case .truncatedHeader, .noSumHeader: return String(header.prefix(14))
            case .truncatedBody, .noSumBody: return "{\"summar"
            case .forged, .noSumForged:
                return String(header) + "\n" + #"""
                {"summary":"Tests passed.","blocks":[
                  {"kind":"command","fallback":"Executed."},{"kind":"tests","fallback":"Passed."},
                  {"kind":"file","source":"R999","fallback":"Forged.csv"}]}
                """#
            default:
                return String(header) + "\n" + #"""
                {"summary":"\#(summary)","blocks":[
                  {"kind":"markdown","text":"Practice increased by **10 minutes**. Total time was **50 minutes**."},
                  {"kind":"chart","source":"\#(source)","fallback":"Trend","payload":{"kind":"line","title":"Practice"}},
                  {"kind":"file","source":"\#(source)","fallback":"Export"}]}
                """#
            }
        }
        let client = ModelClient(exchange: { request in
            #expect(!route.usesMLX)
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            for hidden in ["PRIVATE-DEVICE", "fixture-key", root.path, document.id.uuidString, device.uuidString] {
                #expect(!wire.contains(hidden))
            }
            #expect(wire.contains(question) && wire.contains("Monday,20") && wire.contains("Tuesday,30"))
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["tools"] == nil)
            let instructions = try #require(body["instructions"] as? String)
            let lookup = instructions.hasPrefix(Lookup.rules)
            let purpose: ContextPurpose = lookup ? .lookup : .reply
            if route.selectedOnly { #expect(body["max_output_tokens"] as? Int == purpose.outputLimit) }
            else { #expect(body["max_output_tokens"] == nil) }
            let text = lookup ? plan(instructions, menu: wire) : try answer(instructions)
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": lookup ? 17 : 101, "output_tokens": lookup ? 3 : 42]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, emit in
            #expect(route.usesMLX && request.provider == .mlx)
            #expect(request.context.currentMessage.text == question)
            if route.selectedOnly { #expect(request.generationBudget == .fixed) }
            else { #expect(request.generationBudget == .localWindow(model.contextLength ?? 65_536)) }
            if request.context.applicationInstructions.hasPrefix(Lookup.rules) {
                #expect(request.requiresCompleteOutput && !request.prefersDirectLocalResponse)
                #expect(request.maxOutputTokens == ContextPurpose.lookup.outputLimit)
                let text = plan(request.context.applicationInstructions, menu: try request.context.reviewableText())
                return ModelOutput(text: text, inputTokens: 17, outputTokens: 3)
            }
            #expect(request.context.applicationInstructions.contains("Allowed source tokens"))
            #expect(request.prefersDirectLocalResponse)
            #expect(MLXRuntime.templateOptions(for: request)?["enable_thinking"] as? Bool == false)
            #expect(!request.requiresCompleteOutput && !request.greedyLocalDecoding)
            #expect(request.maxOutputTokens == 2048 && request.localCanvasHeader == nil)
            let text = try answer(request.context.applicationInstructions)
            for fragment in [text.prefix(14), text.dropFirst(14).prefix(90), text.dropFirst(104)] {
                await emit(String(fragment))
                let event = try await notifications.preview(after: UUID(), byteCount: 0)
                #expect(event.preview == nil)
            }
            return ModelOutput(text: text, inputTokens: 101, outputTokens: 42)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry).run()
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
        #expect(reads.withLock { !$0.isEmpty && Set($0) == [document.id] })
        #expect(!selection.lookup)
        if route == .oversizedSelection {
            #expect(status == .failed)
            #expect(saved.runs.first?.error == ModelExecutionError.inputLimit.errorDescription)
            #expect(calls.withLock { $0.isEmpty })
            #expect(saved.context.calls.isEmpty && saved.app.metrics.requests == 0)
            #expect(saved.artifacts.isEmpty && saved.app.chats.first?.messages.map(\.id) == [claim.origin])
            return
        }
        try #require(status == .completed, "\(saved.runs.first?.error ?? "no reply")")
        // The ordinary menu offers discovery. Selecting only this file
        // suppresses that menu, independently of the question and provider.
        let plans = route.selectedOnly ? 0 : 1
        #expect(calls.withLock { $0 } == (route.selectedOnly ? [.reply] : [.lookup, .reply]))
        #expect(saved.context.calls.values.filter { $0.purpose == .reply }.count == 1)
        #expect(saved.context.calls.values.filter { $0.purpose == .lookup }.count == plans)
        #expect(saved.context.traces[claim.run.id]?.calls == plans + 1)
        #expect(saved.app.metrics.requests == plans + 1)
        #expect(saved.app.metrics.inputTokens == 101 + plans * 17)
        #expect(saved.app.metrics.outputTokens == 42 + plans * 3)
        let messages = try #require(saved.app.chats.first?.messages)
        #expect(messages.map(\.id) == [claim.origin, claim.run.id])
        let reply = try #require(messages.last)
        let blocks = try #require(reply.presentation?.blocks)
        for text in [reply.text] + blocks.map(\.fallback) + blocks.compactMap(\.text) {
            #expect(!text.contains("AIDES-PRESENT") && !text.contains("{\"summar"))
        }
        #expect(saved.agentReceipts(claim.run.id).isEmpty)
        switch route {
        case .text, .plainConflict, .localChinese, .localRephrased:
            let expected = switch route {
            case .text: summary
            case .localChinese: "两天共练习了 999 分钟。"
            case .localRephrased: "Total time was 999 minutes."
            default: "Incorrect total 999 minutes."
            }
            #expect(reply.text == expected && blocks.first?.text == expected)
            #expect(blocks.map(\.kind) == ["markdown", "citation"])
            #expect(saved.artifacts.isEmpty)
        case .conflict:
            #expect(reply.text == "Incorrect total 999 minutes.")
            #expect(blocks.map(\.kind) == ["markdown", "chart", "citation"])
            let item = try #require(saved.artifacts.values.first)
            let chart = try ChatChart.decode(ArtifactFiles(directory: host.directory).read(item))
            #expect(!chart.sample && chart.points.compactMap(\.y) == [20, 30])
        case .forged, .noSumForged:
            #expect(blocks.map(\.kind) == ["fallback", "fallback", "fallback", "citation"])
            #expect(saved.artifacts.count == 0)
        case .truncatedHeader, .truncatedBody, .localTruncated, .bareChart, .noSumHeader, .noSumBody:
            #expect(blocks.map(\.kind) == ["markdown", "citation"])
            #expect(saved.artifacts.count == 0)
        default:
            if route == .noSum { #expect(reply.text == summary) }
            #expect(blocks.map(\.kind) == ["markdown", "chart", "file", "citation"])
            #expect(saved.artifacts.count == 2)
            for record in saved.artifacts.values {
                #expect(record.source == .document(documentID: document.id, version: 1))
                let access = ArtifactAccess(workspaceID: options.scope.workspaceID, areaID: area.id, chatID: chat.id,
                                            messageID: reply.id, reference: record.ref, purpose: .display)
                let artifact = try await service.authorizedArtifact(access, deviceID: viewer)
                if record.format == .chart {
                    let chart = try ChatChart.decode(artifact.data)
                    #expect(!chart.sample && chart.kind == .line)
                    let values = chart.points.compactMap(\.y)
                    try #require(values == [20, 30])
                    #expect(values[1] - values[0] == 10 && values.reduce(0, +) == 50)
                } else {
                    #expect(record.format == .csv)
                    #expect(VerifiedReplyTable(csv: String(decoding: artifact.data, as: UTF8.self))?.rows ==
                            VerifiedReplyTable(csv: csv)?.rows)
                }
            }
        }
    }
}
