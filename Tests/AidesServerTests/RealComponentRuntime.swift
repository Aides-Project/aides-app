#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

extension RealComponentFixture {
    enum Goal: String, CaseIterable, Sendable {
        case named, missingSource, perPage, total, atMost, unrestricted, chinese, chineseOnly, totalExact, atMostExact, capped
        func text(_ package: Package) -> String {
            let start = "In Workshop, check Aides \(package.label). "
            let all = "Read both pages and show me every title once."
            switch self {
            case .named: return "In Workshop, look up the entry titled Kite in Aides \(package.label)."
            case .missingSource: return "In Workshop, follow the selected skill. Check the entry titled Kite in Aides \(package.label)."
            case .perPage: return start + all + " Read two rows per page."
            case .total, .totalExact: return start + "Show me three rows in total, listing each title once."
            case .atMost, .atMostExact: return start + "Show me at most three rows, listing each title once."
            case .capped: return start + "Show me at most two rows, listing each title once."
            case .unrestricted: return start + all
            case .chinese, .chineseOnly:
                return "在 Workshop 的 Aides \(package.label) 里，" + (self == .chinese ? "" : "只") + "看前两条，告诉我标题。"
            }
        }
        var count: Int { self == .chinese || self == .chineseOnly || self == .capped ? 2 : 3 }
    }

    enum Proposal: String, CaseIterable, Sendable {
        case natural, exact, broad, other
        func input(_ pkg: Package) -> [String:CJ] {
            var args: [String:CJ] = ["limit":.int(2)]
            if self != .broad { args["filter"] = .object(["title":.string(pkg.titles[self == .other ? 1 : 0])]) }
            return args
        }
    }

    struct Call: Codable, Sendable {
        let purpose: String
        let skill: Bool
        let listOffers: Int
        let menu: [String]
        let pages: [Page]
        let receiptCount: Int
    }
    struct RunReport: Codable, Sendable {
        let id: String
        let mode: String
        let skill: String
        let question: String
        let requestedTitles: [String]
        var measurements: ComponentCallMeter.Report?
        var requests = [Call]()
        var receipts = [Page]()
        var attempts = [String]()
        var proposals = [[String]]()
        var plannedByModel = [[String]]()
        var substitutions = 0
        var sourcePackages = [String]()
        var termination = [String]()
        var observedCardRows = [[String]]()
        var events = [String]()
        var status = "pending"
        var assistant = false
        var titleOccurrences = [Int]()
        var expectedIDs = [[String]]()
        var elapsedMs = 0
        var problems = [String]()
    }

    /// Capture before forwarding each local call. No generated text, prompts from
    /// the runtime, reasoning tokens, handles or workspace IDs leave the fixture.
    func worker(_ item: Enabled, goal: Goal, model: ModelProfile, library: LocalModelLibrary,
                proposal: Proposal = .natural, alternate: Enabled? = nil,
                inference: ModelClient.LocalGenerate? = nil) async throws -> RunReport {
        let start = ContinuousClock.now
        let pkg = item.package
        let text = goal.text(pkg)
        let claim = try await submit(text,skill:item.skill,approved:goal == .missingSource ? [] : [item.connector],using:model)
        let task = claim.run.id
        let store = service.store
        let meter = ComponentCallMeter()
        let mode = inference == nil ? "scripted" : "offline"
        let marker = pkg == .tasks ? "Confirm the Area, source, account and list." : "Ask which source, Area and account the user means."
        let variant = proposal == .natural ? "" : "." + proposal.rawValue
        let denied = goal == .missingSource
        let named = goal == .named || goal == .missingSource
        let expected = denied ? 0 : named ? 1 : goal.count
        let capture = Mutex(RunReport(id:pkg.rawValue + "." + goal.rawValue + variant,mode:mode,skill:pkg.skill,
                                      question:text,requestedTitles:Array(pkg.titles.prefix(expected))))
        let seen = Mutex(Set<UUID>())
        @Sendable func describe(_ text: String) -> [String] {
            guard let lookups = try? Lookup.parse(text) else { return ["invalid"] }
            if lookups.isEmpty { return ["answer"] }
            return lookups.map { lookup in
                var kind = lookup.op.rawValue
                for key in ["limit","offset"] {
                    if let n = lookup.input?[key]?.intValue { kind += " " + key + "=" + String(n) }
                }
                for key in ["filter","where","ids","sort","revision"] where lookup.input?[key] != nil {
                    kind += " " + key
                }
                if let title = lookup.input?["filter"]?["title"]?.text {
                    kind += title == pkg.titles[0] ? " title-match" : " title-different"
                }
                return kind
            }
        }
        @Sendable func observe(_ state: ServerState) throws {
            let rows = (state.context.pendingChatCards[task] ?? []).filter { $0.source.id == item.connector }
                .map { $0.records.compactMap { $0?.id } }
            capture.withLock { if rows.count > $0.observedCardRows.count { $0.observedCardRows = rows } }
            for (id, value) in state.agentReceipts(task) where seen.withLock({ $0.insert(id).inserted }) {
                guard let source = value["binding"]?.uuid, source == item.connector || source == alternate?.connector,
                      value["status"] == .string("excerpt") else {
                    throw StorageError("Unexpected receipt source.")
                }
                let page = try AppJSON.decoder().decode(Page.self,from:Data(value.field("preview").utf8))
                capture.withLock {
                    $0.sourcePackages.append(source == item.connector ? pkg.rawValue : "alternate")
                    $0.receipts.append(page)
                }
            }
        }
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, location, onText in
                guard request.provider == .mlx, request.cloudMethod == nil, request.apiKey == nil else {
                    throw ModelExecutionError.invalidConfiguration
                }
                try observe(await store.snapshot())
                let lookup = request.maxOutputTokens == ContextPurpose.lookup.outputLimit
                let reply = request.maxOutputTokens == ContextPurpose.reply.outputLimit
                let blocks = request.context.blocks
                let offers = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                let pages = Page.from(blocks)
                let index = capture.withLock { state in
                    let index = state.requests.filter { $0.purpose == "lookup" }.count
                    state.requests.append(Call(purpose:lookup ? "lookup" : reply ? "reply" : "other",
                        skill:blocks.contains { $0.text.contains(marker) },listOffers:offers.count,
                        menu:blocks.flatMap { $0.offers ?? [] }.map { $0.op + "/" + $0.name },
                        pages:pages,receiptCount:state.receipts.count))
                    return index
                }
                if let inference {
                    do {
                        let response = try await meter.measure(request,location,onText,using:inference)
                        // Counterfactuals change only a single valid model-chosen list input.
                        // No read is manufactured on silence, malformed output or a wrong handle.
                        var delivered = response
                        if lookup, proposal != .natural, let reads = try? Lookup.parse(response.text),
                           reads.count == 1, let read = reads.first, read.op == .read_operation,
                           let handle = read.handle, offers.contains(where:{ $0.handle == handle }) {
                            delivered = ModelOutput(text:try Self.proposal(handle,proposal.input(pkg)),
                                inputTokens:response.inputTokens,outputTokens:response.outputTokens)
                            capture.withLock { $0.substitutions += 1 }
                        }
                        capture.withLock {
                            if lookup {
                                $0.plannedByModel.append(describe(response.text))
                                $0.proposals.append(describe(delivered.text))
                            }
                            $0.termination.append("returned")
                        }
                        return delivered
                    } catch {
                        let reason = ComponentCallMeter.classify(error)
                        capture.withLock { $0.termination.append(reason) }
                        throw error
                    }
                }
                let output: String
                if lookup {
                    // Choose only a matching offer for this scripted package. A
                    // remaining same-Area list can have the very same title.
                    let matches = offers.filter { $0.name.hasPrefix(pkg.label + " · ") }
                    if named, index == 0, matches.count == 1, let offer = matches.first {
                        output = try Self.proposal(offer.handle,proposal.input(pkg))
                    } else if !named, index < (goal.count == 2 ? 1 : 2), matches.count == 1, let offer = matches.first {
                        var args: [String:CJ] = ["limit":.int(2)]
                        if index == 1 {
                            args["offset"] = .int(2)
                            if [.totalExact,.atMostExact,.capped].contains(goal) { args["limit"] = .int(1) }
                        }
                        output = try Self.proposal(offer.handle,args)
                    } else {
                        output = #"{"action":"answer"}"#
                    }
                } else {
                    // Echo only observed fields. Never supply an expected answer to the worker.
                    let titles = pages.flatMap(\.items).compactMap { $0["title"]?.text }
                    output = titles.isEmpty ? "No rows in the answer context." : titles.joined(separator:", ")
                }
                capture.withLock {
                    if lookup { $0.proposals.append(describe(output)) }
                    $0.termination.append("scripted")
                }
                return ModelOutput(text:output,inputTokens:12,outputTokens:1)
            })
        let gateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,localModels:library,client:client)
        let status = await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry,
                                        clock:inference == nil ? LookupClock() : meter.clock,useLoop:true).run()
        let end = await store.snapshot()
        try observe(end)
        let events = try await service.taskProgress(task,after:0,deviceID:peer)
        let message = end.chatState(for:peer).chats.first { $0.id == chat.id }?.messages.last
        var result = capture.withLock { $0 }
        if inference != nil { result.measurements = meter.report(end,task:task) }
        result.status = String(describing:status)
        result.events = events.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") }
        result.attempts = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            .sorted { ($0.dispatchedAt ?? .distantPast) < ($1.dispatchedAt ?? .distantPast) }.map { $0.purpose.rawValue }
        result.assistant = message?.role == .assistant
        let answer = result.assistant ? (message?.text ?? "") : ""
        result.titleOccurrences = pkg.titles.map { answer.components(separatedBy:$0).count - 1 }
        result.expectedIDs = expected == 0 ? [] : [Array(pkg.ids.prefix(min(2,expected)))] + (expected == 3 ? [[pkg.ids[2]]] : [])
        result.elapsedMs = Int((start.duration(to:.now) / .milliseconds(1)).rounded())
        if status != .completed || !result.assistant { result.problems.append("no completed chat answer") }
        if !denied && !result.requests.contains(where:{ $0.purpose == "lookup" && $0.skill }) { result.problems.append("no selected method at lookup") }
        let final = result.requests.last { $0.purpose == "reply" }
        if result.attempts != result.requests.map(\.purpose) { result.problems.append("dispatch count or purpose mismatch") }
        let requested = Array(pkg.titles.prefix(expected))
        if result.receipts.flatMap(\.titles) != requested { result.problems.append("receipt coverage") }
        if (final?.pages ?? []).flatMap(\.titles) != requested { result.problems.append("reply coverage") }
        if !result.receipts.allSatisfy({ page in page.ids.isEmpty && page.items.allSatisfy { $0.objectValue?.count == 1 } }) {
            result.problems.append("fields expanded")
        }
        if !denied && result.titleOccurrences != pkg.ids.indices.map({ $0 < expected ? 1 : 0 }) {
            result.problems.append("title occurrences")
        }
        if result.sourcePackages.contains("alternate") { result.problems.append("wrong source") }
        if inference != nil && proposal != .natural && result.substitutions == 0 {
            result.problems.append("no matching model proposal to vary")
        }
        if inference == nil {
            if result.receipts.map({ $0.items.count }) != result.expectedIDs.map(\.count) { result.problems.append("page boundaries") }
            if result.receipts.contains(where:{ named ? $0.total != 1 : $0.total != 3 || !$0.partial }) { result.problems.append("page totals") }
            if final?.pages != result.receipts { result.problems.append("fields changed at dispatch") }
        }
        return result
    }
}

extension RealComponentTests {
    @Test func controlledTitleAndSource() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            for proposal in RealComponentFixture.Proposal.allCases {
                try await RealComponentFixture.isolated { f in
                    let item = try await f.install(pkg)
                    var alternate: RealComponentFixture.Enabled?
                    let missing = proposal == .natural
                    if missing {
                        alternate = try await f.install(pkg == .tasks ? .notes : .tasks)
                        try await f.manage("remove",["binding":.id(item.connector)])
                    }
                    let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
                    let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
                    let result = try await f.worker(item,goal:missing ? .missingSource : .named,model:model,
                        library:library.library,proposal:proposal,alternate:alternate)
                    try RealComponentFixture.emit(result)
                    if let alternate {
                        // The eligible alternative is advertised, but no
                        // proposal, receipt or reply can stand in for the
                        // removed connector in this scripted stop case.
                        let first = try #require(result.requests.first { $0.purpose == "lookup" })
                        #expect(first.listOffers == 1)
                        #expect(first.menu.contains { $0.hasPrefix("read_operation/" + alternate.package.label + " · ") })
                        #expect(result.proposals == [["answer"]])
                        #expect(result.receipts.isEmpty && result.sourcePackages.isEmpty)
                        #expect(result.requests.last?.pages.isEmpty == true)
                    }
                    if proposal == .other || proposal == .broad {
                        // A task error by the scripted model remains a task error.
                        // Validate the actual projection without crediting success.
                        let expected = proposal == .other ? [pkg.titles[1]] : Array(pkg.titles.prefix(2))
                        #expect(result.receipts.flatMap(\.titles) == expected)
                        #expect(result.requests.last?.pages == result.receipts)
                        #expect(result.problems.contains("receipt coverage") && result.problems.contains("reply coverage"))
                        #expect(!result.problems.contains("fields expanded") && !result.problems.contains("wrong source"))
                    } else {
                        #expect(result.problems.isEmpty, "\(result.id) \(result.problems)")
                    }
                }
            }
        }
    }

    @Test func controlledWorker() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            for goal in RealComponentFixture.Goal.allCases where goal != .named && goal != .missingSource {
                try await RealComponentFixture.isolated { f in
                    let item = try await f.install(pkg)
                    let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
                    let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
                    let report = try await f.worker(item,goal:goal,model:model,library:library.library)
                    try RealComponentFixture.emit(report)
                    #expect(report.problems.isEmpty, "\(report.id) \(report.problems)")
                }
            }
        }
    }
}
#endif
