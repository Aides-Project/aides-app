#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// No live provider, package distribution, web client or process. The real
/// gateway delivers each frame, and the real service approves one action at a time.
@Suite(.serialized)
struct ContinuousMixedToolsTests {
    enum Route: CaseIterable, Sendable { case api, subscription, local }
    enum Recovery: CaseIterable, Sendable { case readTable, newApproval, rotatedHost }
    enum Path: Sendable {
        case tableFirst, webFirst, decline, longSession, repair, idleReads, changingReads
        case repeatedLookup, limited, resumedTable, resumedAction

        var checksProgress: Bool { self == .idleReads || self == .changingReads }
    }

    private static let question = "Compare the catalog, workshop note and approved tool results."
    private static let url = "https://example.org/paints"
    private static let query = "public paints"
    private static let command = "FIXTURE-ONLY"
    private static let corrected = "FIXTURE-REVISED"
    private static let guide = "GUIDE-G81"
    private static let note = "NOTE-N72"
    private static let done = "Complete-M45"
    private static let rows = ["ITEM-A51", "ITEM-B62", "ITEM-C73", "ITEM-D84"]

    private enum Move: Equatable, Sendable {
        case page(Int), load, searchWorkspace, openNote, handoff
        case searchWeb, openPage, start, revise, read(Int), resume, finish

        var purpose: ContextPurpose {
            switch self {
            case .page, .load, .searchWorkspace, .openNote, .handoff: .lookup
            default: .reply
            }
        }

        var function: String? {
            switch self {
            case .searchWeb: "search_web"
            case .openPage: "open_url"
            case .start, .revise: "terminal_start"
            case .read: "terminal_read"
            case .resume: "continue_lookup"
            default: nil
            }
        }

        var approval: String? {
            switch self {
            case .searchWeb: query
            case .openPage: url
            case .start: command
            case .revise: corrected
            default: nil
            }
        }
    }

    private static func script(_ path: Path) -> [Move] {
        switch path {
        case .tableFirst:
            [.page(0), .handoff, .searchWeb, .openPage, .resume,
             .load, .searchWorkspace, .openNote, .page(1), .handoff,
             .start, .resume, .page(2), .page(3), .handoff, .finish]
        case .webFirst:
            [.handoff, .searchWeb, .openPage, .resume, .searchWorkspace,
             .openNote, .load, .page(0), .handoff, .finish]
        case .decline:
            [.page(0), .handoff, .searchWeb, .start, .finish]
        case .repair:
            [.handoff, .start, .resume, .load, .page(0), .handoff, .revise, .finish]
        case .repeatedLookup:
            [.handoff, .resume, .page(0), .handoff, .resume, .page(1), .handoff,
             .resume, .page(2), .handoff, .finish]
        case .limited:
            [.handoff, .searchWeb, .finish]
        case .resumedTable:
            [.resume, .page(0), .handoff, .finish]
        case .resumedAction:
            [.start, .finish]
        case .idleReads, .changingReads:
            [.page(0), .handoff, .start, .read(1), .read(2), .read(3), .finish]
        case .longSession:
            [.handoff, .start] + (1...24).map { Move.read($0) } +
                [.resume, .page(0), .handoff, .finish]
        }
    }

    private actor Probe: WebAccess, TerminalAccess {
        let path: Path
        let route: Route
        let script: [Move]
        let session = UUID()
        private(set) var effects = [Move]()
        private(set) var frames = 0
        private(set) var closed = false
        private var reads = 0

        init(_ path: Path, _ route: Route) {
            self.path = path
            self.route = route
            script = ContinuousMixedToolsTests.script(path)
        }

        func search(query value: String) -> [WebHit] {
            #expect(value == query)
            effects.append(.searchWeb)
            return [.init(title: "Paints", url: url, snippet: "SNIPPET-S84")]
        }

        func open(url value: String, offset: Int) -> WebPage {
            #expect(value == url && offset == 0)
            effects.append(.openPage)
            return .init(title: "Paints", url: url, text: "PAGE-W95", nextOffset: nil)
        }

        func start(command value: String) -> TerminalFrame {
            if path == .repair {
                let retry = effects == [.start]
                #expect(value == (retry ? corrected : command) && !closed)
                effects.append(retry ? .revise : .start)
                return .init(id: UUID(), text: retry ? "PASS-P51" : "FAIL-F52", running: false,
                             exitCode: retry ? 0 : 17, truncated: false)
            }
            #expect(value == command && !closed)
            effects.append(.start)
            let running = path == .longSession || path.checksProgress
            return .init(id: session, text: "START-T37", running: running,
                         exitCode: running ? nil : 0, truncated: false)
        }

        func read(id: UUID) throws -> TerminalFrame {
            try #require(id == session && !closed)
            reads += 1
            effects.append(.read(reads))
            if path.checksProgress {
                try #require(reads <= 3)
                // The same empty first read in both runs. Only actual output
                // changes on the second poll, not the action or session.
                let text = path == .idleReads || reads == 1 ? "" : "FRAME-T\(reads)."
                return .init(id: session, text: text, running: true, exitCode: nil, truncated: false)
            }
            try #require(path == .longSession && reads <= 24)
            return .init(id: session, text: "FRAME-T\(reads).", running: reads < 24,
                         exitCode: reads < 24 ? nil : 0, truncated: false)
        }

        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() { closed = true }

        // An offer for another phase, a stale handle, or the leading search
        // hit is not proof of delivery. Select only from this frame's menu.
        private func propose(_ rules: String, text: String, blocks: [ContextBlock],
                             native: [String] = []) throws -> (String?, String) {
            try #require(script.indices.contains(frames))
            let move = script[frames]
            let prior = script.prefix(frames)
            frames += 1
            try #require(Flagship.Frame.isLookup(rules) == (move.purpose == .lookup))
            #expect(text.contains(question))
            #expect(!text.contains("PRIVATE-ROW-") && !text.contains("HIDDEN-X99"))
            #expect(!rules.contains(note) && !rules.contains("PAGE-W95") && !rules.contains("START-T37"))
            for (i, marker) in rows.enumerated() where !prior.contains(.page(i)) {
                #expect(!text.contains(marker))
            }
            if move.purpose == .reply {
                for (i, marker) in rows.enumerated() where prior.contains(.page(i)) {
                    #expect(text.contains(marker))
                }
                if prior.contains(.openNote) { #expect(text.contains(note)) }
                if prior.contains(.load) { #expect(text.contains(guide)) }
            }
            if prior.last == .resume || move == .finish {
                if prior.contains(.openPage) { #expect(text.contains("PAGE-W95")) }
                if prior.contains(.read(24)) { #expect(text.contains("FRAME-T24.")) }
                if prior.contains(.start) && path == .tableFirst { #expect(text.contains("START-T37")) }
            }
            if prior.last == .searchWeb { #expect(text.contains("SNIPPET-S84")) }
            if path == .repair && prior.contains(.start) {
                #expect(text.contains("FAIL-F52"))
                #expect(text.contains("PASS-P51") == prior.contains(.revise))
            }
            let offers = blocks.flatMap { $0.offers ?? [] }
            func handle(_ name: String) throws -> String {
                try #require(offers.first { $0.op == name }?.handle)
            }
            let request: String
            switch move {
            case .page(let offset):
                let key = try handle("read_operation")
                request = #"{"op":"read_operation","handle":"\#(key)","column":"title","input":{"limit":1,"offset":\#(offset)}}"#
            case .load:
                let key = try handle("load_skill")
                request = #"{"op":"load_skill","handle":"\#(key)"}"#
            case .searchWorkspace:
                try #require(text.contains("search_workspace"))
                request = #"{"op":"search_workspace","query":"Pigments"}"#
            case .openNote:
                let key = try handle("read_workspace")
                request = #"{"op":"read_workspace","handle":"\#(key)"}"#
            case .handoff: return (nil, #"{"action":"answer"}"#)
            case .finish:
                if path.checksProgress {
                    let canRead = route == .api ? native.contains("terminal_read") :
                        rules.contains(#""action":"terminal_read""#)
                    #expect(canRead)
                    if path == .idleReads {
                        #expect(text.contains("unchangedReads"))
                        #expect(!text.contains("This action did not run."))
                    } else { #expect(text.contains("FRAME-T3.")) }
                }
                if path == .decline {
                    #expect(native.isEmpty && !rules.contains("continue_lookup"))
                    #expect(text.contains("Not authorized. No operation performed."))
                    #expect(!text.contains("START-T37"))
                }
                return (nil, done)
            default:
                let name = try #require(move.function)
                try #require(route == .api ? native.contains(name) : rules.contains(name))
                var arguments: [String: Any]
                switch move {
                case .searchWeb: arguments = ["query": query]
                case .openPage: arguments = ["url": url, "offset": 0]
                case .start: arguments = ["command": command]
                case .revise: arguments = ["command": corrected]
                case .read(let n):
                    if n > 1 && (!path.checksProgress || (path == .changingReads && n == 3)) {
                        try #require(text.contains("FRAME-T\(n - 1)."))
                    }
                    arguments = ["session": "T1"]
                    if route == .api { arguments["waitSeconds"] = NSNull() }
                case .resume: arguments = [:]
                default: throw ModelExecutionError.unexpectedResponse
                }
                if route != .api { arguments["action"] = name }
                let bytes = try JSONSerialization.data(withJSONObject: arguments)
                return (route == .api ? name : nil, String(decoding: bytes, as: UTF8.self))
            }
            return (nil, #"{"requests":[\#(request)]}"#)
        }

        func local(_ request: ModelRequest) throws -> ModelOutput {
            try #require(route == .local && request.provider == .stub && request.apiKey == nil)
            let context = request.context
            let result = try propose(context.applicationInstructions, text: context.reviewableText(), blocks: context.blocks)
            return .init(text: result.1, inputTokens: 22, outputTokens: 8)
        }

        func api(_ request: URLRequest) throws -> HTTPPayload {
            let body = try cloud(request, stream: false)
            if path == .limited && frames == script.count {
                return HTTPPayload(statusCode: 429, body: Data())
            }
            return HTTPPayload(statusCode: 200, body: body)
        }

        func cloud(_ request: URLRequest, stream: Bool) throws -> Data {
            try #require(route == (stream ? .subscription : .api))
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "request")
            let rules = try #require(body["instructions"]?.stringValue)
            let menu = body["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
            let lookup = Flagship.Frame.isLookup(rules)
            let blocks = lookup ? try Flagship.Frame(request, expectsStream: stream).blocks : []
            let summary = "Earlier attempt, last approved host action: search_web, returned."
            if path == .limited {
                #expect(!rules.contains(summary))
                if effects == [.searchWeb] {
                    let items = try #require(body["input"]?.arrayValue)
                    let output = try #require(items.first {
                        $0["type"]?.stringValue == "function_call_output" && $0["call_id"]?.stringValue == "call_mix_2"
                    }?["output"]?.stringValue)
                    let receipt = try JSONDecoder().decode(CJ.self, from: Data(output.utf8))
                    #expect(receipt["action"]?.stringValue == "search_web" && receipt["query"]?.stringValue == query)
                    let hit = try #require(receipt["links"]?.arrayValue?.first)
                    #expect(hit["url"]?.stringValue == url && hit["snippet"]?.stringValue == "SNIPPET-S84")
                }
            } else if path == .resumedTable || path == .resumedAction {
                let wire = String(decoding: data, as: UTF8.self)
                #expect(rules.contains(summary))
                #expect(!wire.contains("SNIPPET-S84") && !wire.contains(query))
                #expect(!wire.contains("example.org") && !wire.contains("call_mix_2"))
                if path == .resumedAction && frames > 0 { #expect(wire.contains("START-T37")) }
            }
            if !stream && !lookup && effects.contains(.openPage) {
                let items = try #require(body["input"]?.arrayValue)
                let pair = items.filter { $0["name"]?.stringValue == "open_url" }
                let id = try #require(pair.first?["call_id"]?.stringValue)
                #expect(pair.count == 1 && pair.first?["type"]?.stringValue == "function_call")
                let outputs = items.filter { $0["call_id"]?.stringValue == id && $0["type"]?.stringValue == "function_call_output" }
                #expect(outputs.count == 1 && outputs.first?["output"]?.stringValue?.contains("PAGE-W95") == true)
            }
            if !stream && path.checksProgress && !lookup && script.indices.contains(frames)
                && script[frames] == .finish {
                let items = try #require(body["input"]?.arrayValue)
                let reads = items.filter { $0["name"]?.stringValue == "terminal_read" }
                try #require(reads.count == 3)
                for (index, call) in reads.enumerated() {
                    let id = try #require(call["call_id"]?.stringValue)
                    let output = try #require(items.first {
                        $0["type"]?.stringValue == "function_call_output" && $0["call_id"]?.stringValue == id
                    }?["output"]?.stringValue)
                    let receipt = try JSONDecoder().decode(CJ.self, from: Data(output.utf8))
                    let silent = path == .idleReads || index == 0
                    #expect(receipt["session"]?.stringValue == "T1" && receipt["running"]?.boolValue == true)
                    #expect(receipt["unchangedReads"]?.intValue == (silent ? index + 1 : nil))
                    #expect(receipt["text"]?.stringValue == (silent ? "" : "FRAME-T\(index + 1)."))
                }
            }
            if path == .repair && !lookup && effects == [.start, .revise] {
                let items = try #require(body["input"]?.arrayValue)
                let starts = items.filter { $0["name"]?.stringValue == "terminal_start" }
                try #require(starts.count == 2)
                for (i, call) in starts.enumerated() {
                    let id = try #require(call["call_id"]?.stringValue)
                    let output = try #require(items.first {
                        $0["type"]?.stringValue == "function_call_output" && $0["call_id"]?.stringValue == id
                    }?["output"]?.stringValue)
                    let receipt = try JSONDecoder().decode(CJ.self, from: Data(output.utf8))
                    #expect(receipt["exitCode"]?.intValue == (i == 0 ? 17 : 0))
                    #expect(receipt["session"]?.stringValue == (i == 0 ? "T1" : "T2"))
                }
            }
            let (name, answer) = try propose(rules, text: String(decoding: data, as: UTF8.self), blocks: blocks, native: menu)
            let item: [String: Any]
            if let name {
                item = ["type": "function_call", "status": "completed", "name": name,
                        "id": "fc_mix_\(frames)", "call_id": "call_mix_\(frames)", "arguments": answer]
            } else {
                item = ["type": "message", "status": "completed", "role": "assistant",
                        "content": [["type": "output_text", "text": answer]]]
            }
            let result: [String: Any] = ["status": "completed", "output": [item],
                                         "usage": ["input_tokens": 22, "output_tokens": 8]]
            if !stream { return try JSONSerialization.data(withJSONObject: result) }
            let event: [String: Any] = ["type": "response.completed", "response": result]
            return try Data("data: ".utf8) + JSONSerialization.data(withJSONObject: event)
        }
    }

    private func model(for route: Route, service: AidesService, owner: UUID) async throws -> ModelProfile {
        let connection: UUID
        switch route {
        case .api:
            let app = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                    method: .openAIKey, deviceID: owner)
            connection = try #require(app.cloudConnections?.first { $0.method == .openAIKey }?.id)
        case .subscription:
            let profile = try await SubscriptionBudgetTests.authorize(service, device: owner)
            connection = try #require(profile.connectionID)
        case .local:
            let profile = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { $0.app.models.append(profile); $0.revise() }
            return profile
        }
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        return try #require(app.chatModels.first { $0.connectionID == connection })
    }

    private func review(_ client: PairedReviewClient, claim: ClaimedReply,
                        offer: AgentToolOffer, probe: Probe, path: Path) async throws {
        var seen = Set<UUID>()
        var priorProof: String?
        for move in Self.script(path) where move.approval != nil {
            let (prompt, first) = try await client.pending(claim.run.id)
            try #require(prompt.task == claim.run.id && prompt.modelID == claim.run.modelID)
            try #require(prompt.requester == client.id && prompt.attempt == claim.owner.attemptID)
            try #require(prompt.offer == offer && prompt.action == move.function && prompt.value == move.approval)
            try #require(prompt.offset == (move == .openPage ? 0 : nil))
            let fresh = seen.insert(prompt.id).inserted
            try #require(fresh)
            let proof: String
            if let priorProof {
                await client.reject(claim.run.id, prompt: prompt.id, proof: priorProof)
                let (rechecked, freshProof) = try await client.pending(claim.run.id)
                try #require(rechecked == prompt)
                proof = freshProof
            } else { proof = first }
            let effects = await probe.effects
            #expect(effects.count == seen.count - 1)
            let allow = path != .decline || move != .start
            try await client.decide(prompt, proof: proof, allow: allow)
            priorProof = proof
        }
    }

    private func exercise(_ path: Path, _ route: Route, recovery: Recovery? = nil) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let probe = Probe(path, route)
        let client = ModelClient(exchange: { request in
            try await probe.api(request)
        }, exchangeLines: { request, receive in
            let event = try await probe.cloud(request, stream: true)
            try await receive(event)
            return event.count
        })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
            #","context_window":32768"#
        }
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let studio = try await service.pair(code: host.createInvite(), name: "Studio")
        let peer = try await service.pair(code: host.createInvite(), name: "Laptop")
        let reviewer = PairedReviewClient(service, workspace: workspace, pairing: path == .webFirst ? peer : studio)
        let owner = studio.deviceID
        let requester = reviewer.id
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(owner, alias: "Studio", description: host.deviceDescription)
        registration.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(registration, device: owner)
        let profile = try await model(for: route, service: service, owner: owner)
        let area = Area(name: "Workshop", icon: .book, sortOrder: 0)
        let archive = Area(name: "Archive", icon: .book, sortOrder: 1)
        let chat = Chat(title: "Mixed tools", role: .task, areaID: area.id)
        try await service.store.update { state in
            state.app.areas = [area, archive]
            state.app.chats = [chat]
            state.revise()
        }
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, service: service, area: area.id,
                                            guidance: Self.guide, paged: true, offset: true, titled: true)
        let source = try await service.store.update { state -> UUID in
            let binding = try #require(state.bindings?.first { $0.kind == .connector })
            let dataset = try #require(state.components.settings[binding.id]?["dataset"]?.uuid)
            for var item in state.bindings ?? [] {
                item.eligible = true
                try state.bind(item)
            }
            let labels = Self.rows + ["HIDDEN-X99"]
            state.components.datasets[dataset]?.records["rows"] = labels.enumerated().map { index, name in
                .object(["id": .string("PRIVATE-ROW-\(index)"), "title": .string(name)])
            }
            var note = ContextNote(scope: .area(archive.id), topic: "Pigments", value: Self.note)
            note.eligible = true
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: owner)
            state.revise()
            return note.id
        }
        let snapshot = await service.store.snapshot()
        let target = try #require(ChatModelRoute(profile, in: snapshot.app))
        let offer = try #require(snapshot.agentToolOffer(for: requester))
        try #require(offer.host == owner && offer.workspace == workspace && offer.version == 4)
        let input = NewMessage(text: Self.question, modelID: profile.id, approveCloud: !profile.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil, expectedRoute: target, requestID: UUID())
        try #require(input.inputPolicyVersion == 4)
        if path == .decline {
            var old = input
            old.inputPolicyVersion = 3
            do {
                _ = try await WorkspaceSession.$current.withValue(reviewer.session) {
                    try await service.message(in: chat.id, input: old, deviceID: requester)
                }
                Issue.record("Accepted an old unconfirmed policy for a new ordinary turn")
            } catch let error as Abort {
                #expect(error.status.code == 409)
            }
            let before = await service.store.snapshot()
            try #require(before.runs.isEmpty && before.context.calls.isEmpty)
        }

        _ = try await WorkspaceSession.$current.withValue(reviewer.session) {
            try await service.message(in: chat.id, input: input, deviceID: requester)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        try #require(pin.deviceID == requester && pin.selection == nil && pin.ordinaryHostOffer == offer)
        try #require(pin.basis?.defaultTools == true && pin.basis?.ordinaryToolsVersion == 2)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true, web: probe, terminal: probe)
        if let recovery {
            try await recover(recovery, runtime: runtime, claim: claim, reviewer: reviewer,
                              studio: studio, peer: peer, probe: probe, offer: offer)
            return
        }
        let returned = Mutex(0)
        let job = Task {
            await ListReadProbe.$observe.withValue({ id, event in
                if id == task, case .returned = event { returned.withLock { $0 += 1 } }
            }) {
                await ModelClient.$stubReceiver.withValue({ try await probe.local($0) }) { await runtime.run() }
            }
        }
        do {
            try await review(reviewer, claim: claim, offer: offer, probe: probe, path: path)
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
        let status = await job.value
        let end = await service.store.snapshot()
        let script = Self.script(path)
        let calls = end.context.calls.values.filter { $0.taskID == task }
        #expect(await probe.frames == script.count)
        let effects = script.filter { move in
            if path == .decline && move == .start { return false }
            if case .read = move { return true }
            return move.approval != nil
        }
        #expect(await probe.effects == effects)
        #expect(await probe.closed)
        try #require(status == .completed, "\(end.runs.first?.error ?? "Missing answer")")
        #expect(calls.count == script.count)
        #expect(calls.filter { $0.purpose == .lookup }.count == script.filter { $0.purpose == .lookup }.count)
        #expect(calls.allSatisfy {
            $0.attemptID == claim.owner.attemptID && $0.modelID == profile.id &&
                $0.dispatchedAt != nil && $0.receivedAt != nil && $0.subagent == nil &&
                $0.inputTokens == 22 && $0.outputTokens == 8
        })
        let trace = try #require(end.context.traces[task])
        #expect(trace.calls == calls.count && trace.inputTokens == calls.count * 22)
        #expect(end.app.metrics.requests == calls.count)
        #expect(end.app.metrics.inputTokens == calls.count * 22 && end.app.metrics.outputTokens == calls.count * 8)
        let pages = script.filter { if case .page = $0 { true } else { false } }.count
        let operations = trace.sources.filter { $0.location.position.hasPrefix("operation/read0000/") }
        #expect(returned.withLock { $0 } == pages)
        #expect(Set(operations.map(\.location)).count == pages)
        #expect(trace.sources.contains { $0.location.id == source } == script.contains(.openNote))
        for (id, before) in snapshot.components.datasets {
            let after = try #require(end.components.datasets[id])
            #expect(after.revision == before.revision && after.records == before.records)
        }
        let messages = try #require(end.app.chats.first { $0.id == chat.id }?.messages)
        #expect(messages.map(\.role) == [.user, .assistant])
        let answer = try #require(messages.last?.text)
        #expect(answer.contains(Self.done))
        if script.contains(.openPage) { #expect(answer.contains(Self.url)) }
    }

    @Test(arguments: Route.allCases, [Path.tableFirst, .webFirst, .decline])
    func sameClaimKeepsReceiptsAndIndependentApprovals(_ route: Route, _ path: Path) async throws {
        try await exercise(path, route)
    }

    @Test func twentyFifthHostResultCanStillLeadToAComponentRead() async throws {
        try await exercise(.longSession, .api)
    }

    @Test func knownExitAllowsANewReviewedActionAfterCheckingTheGuideAndTable() async throws {
        try await exercise(.repair, .api)
    }

    @Test(arguments: Route.allCases)
    func successiveLookupReturnsRetainEveryPage(_ route: Route) async throws {
        try await exercise(.repeatedLookup, route)
    }

    @Test(arguments: Route.allCases, [Path.idleReads, .changingReads])
    func thirdIdenticalReadIsStillAvailableAfterQuietPolls(_ route: Route, _ path: Path) async throws {
        try await exercise(path, route)
    }

    @Test(arguments: Recovery.allCases)
    func rateLimitAfterSearchRequiresExplicitRecovery(_ recovery: Recovery) async throws {
        try await exercise(.limited, .api, recovery: recovery)
    }

    private func recover(_ mode: Recovery, runtime: AgentRuntime, claim: ClaimedReply,
                         reviewer: PairedReviewClient, studio: PairingResult, peer: PairingResult,
                         probe: Probe, offer: AgentToolOffer) async throws {
        let task = claim.run.id
        let host = reviewer.service.host
        let first = Task { await runtime.run() }
        defer { first.cancel() }
        let (prompt, proof) = try await reviewer.pending(task)
        try #require(prompt.attempt == claim.owner.attemptID && prompt.offer == offer)
        try #require(prompt.action == "search_web" && prompt.value == Self.query)
        try #require(await probe.effects.isEmpty)
        try await reviewer.decide(prompt, proof: proof, allow: true)
        let status = await first.value
        let stopped = await reviewer.service.store.snapshot()
        let run = try #require(stopped.runs.first { $0.id == task })
        let record = try #require(run.hostReview)
        try #require(record.status == .returned && record.id == prompt.id && record.resultDigest != nil)
        try #require(record.attempt == claim.owner.attemptID && record.decision == true)
        #expect(stopped.context.calls[record.call]?.receivedAt != nil)
        try #require(await probe.frames == 3)
        try #require(await probe.effects == [.searchWeb])
        try #require(status == .waiting && run.status == .waiting, "\(run.error ?? "missing error")")
        #expect(run.error == ModelExecutionError.rateLimited.errorDescription)
        let sent = stopped.context.calls.filter { $0.value.taskID == task }
        let failed = sent.filter { $0.value.receivedAt == nil }
        try #require(sent.count == 3 && failed.count == 1 && stopped.app.metrics.requests == 2)
        let lost = try #require(failed.first)
        #expect(lost.value.dispatchedAt != nil && lost.value.purpose == .reply)
        #expect(stopped.context.traces[task] == nil && stopped.app.chats.first?.messages.count == 1)
        #expect(try await reviewer.service.store.claimQueuedReply() == nil)

        // Reopen the database with entirely fresh adapters. Only the host's
        // digest, not the old query, URL or result, may carry across attempts.
        let path: Path = mode == .newApproval ? .resumedAction : .resumedTable
        let next = Probe(path, .api)
        let client = ModelClient(exchange: { try await next.api($0) },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unexpectedResponse })
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
            #","context_window":32768"#
        }
        let user = PairedReviewClient(reopened, workspace: claim.owner.workspaceID, pairing: studio)
        let saved = await reopened.store.snapshot()
        try #require(saved.runs.first?.status == .waiting && saved.runs.first?.hostReview?.resultDigest == record.resultDigest)
        try #require(saved.agentToolOffer(for: user.id) == offer)
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let event = try #require(try await reopened.taskProgress(task, after: 0, deviceID: user.id).summary)
        try #require(event.status == .waiting && event.attemptID == claim.owner.attemptID)
        if mode == .rotatedHost {
            for id in [peer.deviceID, studio.deviceID] {
                var registration = DeviceCall(.register, workspace: claim.owner.workspaceID)
                registration.profile = .init(id, alias: "Fixture", description: host.deviceDescription)
                registration.localProof = try host.createDesktopProof(workspace: claim.owner.workspaceID, device: id)
                _ = try await reopened.deviceCall(registration, device: id)
            }
            let rotated = try #require(await reopened.store.snapshot().agentToolOffer(for: user.id))
            try #require(rotated.host == offer.host && rotated.executionRevision != offer.executionRevision)
            await #expect(throws: (any Error).self) {
                try await reopened.resumeTask(task, after: event.sequence, deviceID: user.id)
            }
            #expect(try await reopened.store.claimQueuedReply() == nil)
            #expect(await next.frames == 0)
            #expect(await next.effects.isEmpty)
            return
        }

        _ = try await reopened.resumeTask(task, after: event.sequence, deviceID: user.id)
        let fresh = try #require(try await reopened.store.claimQueuedReply())
        try #require(fresh.run.id == task && fresh.owner.attemptID != claim.owner.attemptID)
        try #require(fresh.run.modelID == claim.run.modelID && fresh.run.inputMessageID == claim.run.inputMessageID)
        let pin = try #require(await reopened.store.snapshot().context.requests[task])
        #expect(pin.ordinaryHostOffer == offer && pin.hostActionAttempt == nil)
        let gateway = ModelGateway(host: host, store: reopened.store, chatGPT: reopened.chatGPT,
                                   localModels: reopened.localModels, client: client)
        let agent = AgentRuntime(fresh, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true, web: next, terminal: next)
        let second = Task { await agent.run() }
        defer { second.cancel() }
        if mode == .newApproval {
            let (proposed, _) = try await user.pending(task)
            try #require(proposed.id != prompt.id && proposed.attempt == fresh.owner.attemptID)
            try #require(proposed.action == "terminal_start" && proposed.value == Self.command)
            await user.reject(task, prompt: prompt.id, proof: proof)
            await user.reject(task, prompt: proposed.id, proof: proof)
            let (again, ticket) = try await user.pending(task)
            try #require(again == proposed && ticket != proof)
            try #require(await next.effects.isEmpty)
            try await user.decide(again, proof: ticket, allow: true)
        }
        let outcome = await second.value
        let state = await reopened.store.snapshot()
        let final = try #require(state.runs.first { $0.id == task })
        try #require(outcome == .completed && final.status == .completed, "\(final.error ?? "missing answer")")
        let count = Self.script(path).count
        #expect(await next.frames == count)
        #expect(await next.effects == (mode == .newApproval ? [.start] : []))
        #expect(await probe.effects == [.searchWeb])
        let receipts = (final.hostActionHistory ?? []) + [try #require(final.hostReview)]
        #expect(receipts.count == (mode == .newApproval ? 2 : 1))
        #expect(receipts.first?.id == record.id && receipts.first?.resultDigest == record.resultDigest)
        let calls = state.context.calls.values.filter { $0.taskID == task }
        #expect(calls.count == count + sent.count && state.app.metrics.requests == count + 2)
        #expect(calls.filter { $0.attemptID == fresh.owner.attemptID && $0.receivedAt != nil }.count == count)
        #expect(state.context.calls[lost.key]?.attemptID == claim.owner.attemptID && state.context.calls[lost.key]?.receivedAt == nil)
        let trace = try #require(state.context.traces[task])
        #expect(trace.sources.contains { $0.location.position.hasPrefix("operation/read0000/") } == (mode == .readTable))
        let messages = try #require(state.app.chats.first?.messages)
        #expect(messages.map(\.role) == [.user, .assistant])
        let answer = try #require(messages.last?.text)
        #expect(answer.contains(Self.done) && !answer.contains(Self.url) && !answer.contains("SNIPPET-S84"))
    }
}
#endif
