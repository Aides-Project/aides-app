#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension RealComponentFixture {
    func submit(_ text: String, skill: UUID?, approved: [UUID] = [],
                using chosen: ModelProfile? = nil) async throws -> ClaimedReply {
        let modelID = (chosen ?? model).id
        let state = await service.store.snapshot()
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = modelID
        selection.approved = approved
        selection.skill = skill
        let input = NewMessage(text:text, modelID:modelID, approveCloud:false, cloudPreferenceRevision:nil,
                               computerObservation:nil, attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil,
                               selection:selection)
        _ = try await service.message(in:chat.id,input:input,deviceID:peer)
        return try #require(try await service.store.claimQueuedReply())
    }

    static func proposal(_ handle: String, _ input: [String:CJ], column: String? = nil) throws -> String {
        var fields: [String:CJ] = ["op":.string("read_operation"),"handle":.string(handle),"input":.object(input)]
        if let column { fields["column"] = .string(column) }
        let step = CJ.object(fields)
        return String(decoding:try AppJSON.encoder().encode(CJ.object(["requests":.array([step])])),as:UTF8.self)
    }

    struct Page: Codable, Equatable, Sendable {
        let items: [CJ]
        let total: Int
        let revision: Int
        let partial: Bool
        var titles: [String] { items.compactMap { $0["title"]?.stringValue } }
        var ids: [String] { items.compactMap { $0["id"]?.text } }

        // Keep page shape and counts in the CLI. Source cells are checked
        // against the live projection in memory, never written to reports.
        private enum ReportKey: CodingKey { case items, total, revision, partial }
        func encode(to encoder: Encoder) throws {
            var out = encoder.container(keyedBy:ReportKey.self)
            let shapes: [CJ] = items.map { .object(($0.objectValue ?? [:]).mapValues { _ in .null }) }
            try out.encode(shapes,forKey:.items)
            try out.encode(total,forKey:.total)
            try out.encode(revision,forKey:.revision)
            try out.encode(partial,forKey:.partial)
        }

        static func from(_ blocks: [ContextBlock]) -> [Page] {
            blocks.filter { $0.kind == .reference }.compactMap {
                try? AppJSON.decoder().decode(Self.self,from:Data($0.text.utf8))
            }
        }
    }
    struct Trial {
        let id: String
        let question: String
        let args: [[String:CJ]]
        let rows: [[Int]]
        let total: Int
        var selected = true
        // Independent task goal for deliberately mismatched proposals.
        var requested: [[Int]]?
    }
    struct Trace: Codable {
        let id: String
        let question: String
        let inputs: [[String:CJ]]
        var skillLoaded = false
        var offered = [Bool]()
        var menus = [[String]]()
        var rejected = [Int]()
        var lookupAgain = [Bool]()
        var matchesRequestedRows: Bool?
        var receipts = [Page]()
        var answer = [Page]()
        var restored = [Page]()
        var expected = [[String]]()
        var issues = [String]()
        var elapsedMs = 0
    }

    // No operation payloads from outside the isolated synthetic fixture.
    static func emit(_ value: some Encodable) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_COMPONENT_DIAGNOSTICS"] else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let line = try encoder.encode(value) + Data([10])
        if !FileManager.default.fileExists(atPath:path) {
            try line.write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
        } else {
            let file = try FileHandle(forWritingTo:URL(fileURLWithPath:path))
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf:line)
        }
    }
    func probe(_ t: Trial, _ item: Enabled) async throws -> Trace {
        let started = ContinuousClock.now
        let pkg = item.package
        let claim = try await submit(t.question,skill:t.selected ? item.skill : nil,approved:[item.connector])
        let store = service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        var turn = try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:registry,base:base,
                                         componentStore:store,componentHost:service.host)
        var loop = AgentLoop()
        var trace = Trace(id:pkg.rawValue + "." + t.id,question:t.question,inputs:t.args)
        trace.expected = t.rows.map { group in group.map { pkg.titles[$0] } }
        var receipts = Set<UUID>()
        for (i,input) in t.args.enumerated() {
            guard case .lookup = loop.next(eligible:turn.needsLookup,consumed:turn.calls,reads:turn.reads,
                                           now:.now,deadline:turn.deadline) else {
                trace.issues.append("stopped before page \(i + 1)")
                break
            }
            let lookup = try turn.plan(.lookup,model:model)
            if i == 0 {
                let marker = pkg == .tasks ? "Confirm the Area, source, account and list." : "Ask which source, Area and account the user means."
                trace.skillLoaded = lookup.input.blocks.contains { $0.text.contains(marker) }
                if t.selected && !trace.skillLoaded { trace.issues.append("selected method absent") }
            }
            let op = turn.catalog.operations.first { $0.binding.id == item.connector && $0.id == "list" }
            let offer = op.flatMap { op in turn.offers.first { $0.op == "read_operation" && $0.handle.hasPrefix(op.handle + "-") } }
            trace.menus.append(turn.offers.map { $0.op + "/" + $0.name })
            trace.offered.append(offer != nil)
            guard let handle = offer?.handle else {
                if !t.rows.isEmpty { trace.issues.append("list unavailable") }
                break
            }
            let staged = turn
            do {
                let facts = try await turn.evaluate(Self.proposal(handle,input),latest:latest)
                _ = loop.observe(facts)
            } catch LookupFailure.invalidResponse {
                trace.rejected.append(i)
                turn = staged
                if loop.beginFallback() {
                    turn.planningIncomplete = true
                    try await turn.fallback(after:.invalidResponse,latest:latest)
                }
            }
            if case .lookup = loop.next(eligible:turn.needsLookup,consumed:turn.calls,reads:turn.reads,
                                        now:.now,deadline:turn.deadline) {
                trace.lookupAgain.append(true)
            } else { trace.lookupAgain.append(false) }
            let fresh = (await latest()).agentReceipts(claim.run.id).filter { receipts.insert($0.0).inserted }
            for (_, row) in fresh {
                try #require(row["binding"]?.uuid == item.connector && row["status"] == .string("excerpt"))
                let preview = try row.field("preview")
                let page = try AppJSON.decoder().decode(Page.self,from:Data(preview.utf8))
                trace.receipts.append(page)
                if page.total != t.total { trace.issues.append("wrong filtered total") }
                if !page.ids.isEmpty || !page.items.allSatisfy({ $0.objectValue?.count == 1 }) {
                    trace.issues.append("unexpected fields")
                }
            }
            if fresh.isEmpty { break }
        }
        trace.answer = Page.from(try turn.plan(.reply,model:model).input.blocks)
        let evidence = try turn.evidence()
        var resumed = try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:registry,base:base,
                                           recovering:true,componentStore:store,componentHost:service.host)
        try await resumed.restore(evidence,latest:latest)
        trace.restored = Page.from(try resumed.plan(.reply,model:model).input.blocks)
        if trace.receipts.map(\.titles) != trace.expected { trace.issues.append("unexpected receipt titles") }
        if let requested = t.requested {
            trace.matchesRequestedRows = trace.answer.map(\.titles) == requested.map { $0.map { pkg.titles[$0] } }
        }
        if trace.answer != trace.receipts { trace.issues.append("main answer differs from receipts") }
        if trace.restored != trace.answer { trace.issues.append("restored answer differs") }
        #expect((await latest()).agentReceipts(claim.run.id).count == receipts.count)
        trace.elapsedMs = Int((started.duration(to:.now) / .milliseconds(1)).rounded())
        try Self.emit(trace)
        return trace
    }
}

extension RealComponentTests {
    @Test func singlePage() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            try await RealComponentFixture.isolated { f in
                let item = try await f.install(pkg)
                let t = RealComponentFixture.Trial(id:"first",question:"In Workshop, show me just the first two \(pkg.rawValue) in Aides \(pkg.label).",
                                                 args:[["limit":.int(2)]],rows:[[0,1]],total:3)
                let result = try await f.probe(t,item)
                #expect(result.issues.isEmpty)
            }
        }
    }
}
#endif
