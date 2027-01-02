#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// A response provider for the existing subscription transport, not an executor.
/// The only exportable input is the real ordered role data. No headers, URL or model.
enum Flagship {
    typealias Fixture = RealComponentFixture
    typealias Package = Fixture.Package
    typealias Page = Fixture.Page
    enum Failure: Error { case unexpectedWire, dispatch, rows, receipt, datasetChanged, interrupted, invalidFiles }
    enum Question: String, CaseIterable {
        case named, perPage, capped, directName, directPages, directCap, unrestricted, withheld
        var goal: Fixture.Goal {
            switch self {
            case .named, .directName, .withheld: .named
            case .perPage, .directPages: .perPage
            case .capped, .directCap: .capped
            case .unrestricted: .unrestricted
            }
        }
        func text(_ package: Package) -> String {
            switch self {
            case .directName, .withheld: "Look up the entry titled Kite in \(package.label)."
            case .directPages: "Check \(package.label). Read both pages and show me every title once. Read two rows per page."
            case .directCap: "Check \(package.label). Show me at most two rows, listing each title once."
            default: goal.text(package)
            }
        }
        var twoPages: Bool { goal == .perPage || goal == .unrestricted }
        var expected: [Int] {
            switch self {
            case .withheld: []
            case .named, .directName: [0]
            case .capped, .directCap: [0,1]
            case .perPage, .directPages, .unrestricted: [0,1,2]
            }
        }
    }

    struct Frame: Sendable {
        // A follow-up may have no more read handles. Identify the planning
        // contract by its stop action, independently of the menu's wording.
        static func isLookup(_ instructions: String) -> Bool {
            instructions.contains(#"{"action":"answer"}"#)
        }

        let roles: Data
        let blocks: [ContextBlock]
        var offers: [ContextBlock.Offer] { blocks.flatMap { $0.offers ?? [] } }
        var reads: [ContextBlock.Offer] { offers.filter { $0.op == "read_operation" } }
        var pages: [Page] { Page.from(blocks) }

        init(_ request: URLRequest, expectsStream: Bool = true) throws {
            guard let body = request.httpBody,
                  let json = try JSONSerialization.jsonObject(with:body) as? [String:Any],
                  let instructions = json["instructions"] as? String,
                  expectsStream ? json["stream"] as? Bool == true : json["stream"] == nil,
                  json["max_output_tokens"] == nil ||
                      (!expectsStream && (16...131_072).contains(json["max_output_tokens"] as? Int ?? 0)),
                  let input = json["input"] as? [[String:Any]], !input.isEmpty else { throw Failure.unexpectedWire }
            var context = [ContextBlock]()
            for message in input {
                guard Set(message.keys) == ["role","content"], let role = message["role"] as? String,
                      ["user","assistant"].contains(role) else { throw Failure.unexpectedWire }
                if message["content"] is String { continue }
                guard let parts = message["content"] as? [[String:String]] else { throw Failure.unexpectedWire }
                for part in parts {
                    guard Set(part.keys) == ["type","text"], part["type"] == "input_text",
                          let text = part["text"] else { throw Failure.unexpectedWire }
                    let prefix = "Context data (use only for its stated purpose):\n"
                    if text.hasPrefix(prefix) {
                        context.append(try JSONDecoder().decode(ContextBlock.self, from:Data(text.dropFirst(prefix.count).utf8)))
                    }
                }
            }
            blocks = context
            roles = try JSONSerialization.data(withJSONObject:["instructions":instructions,"input":input],
                                                options:[.sortedKeys,.withoutEscapingSlashes])
        }
    }

    // IDs in these reports are fixture ordinals only. An unexpected value is never logged.
    struct Rows: Codable {
        let table: String
        let ids: [String]
        let count: Int
        let column: String?
        private(set) var items = [CJ]()
        var titles: [String] { items.compactMap { $0["title"]?.stringValue } }
        // Projected cells stay local to the test, outside CLI report JSON.
        enum CodingKeys: String, CodingKey { case table, ids, count, column, total, partial }
        let total: Int
        let partial: Bool

        init(_ page: Page, bound: Package? = nil) throws {
            // Compare only actual projected cells with the synthetic source.
            // A shared title or value never supplies a record ID or a binding.
            let possible = Package.allCases.filter { table in
                page.items.allSatisfy { item in
                    guard let pair = item.objectValue?.first, item.objectValue?.count == 1 else { return false }
                    return table.records.contains { $0[pair.key] == pair.value }
                }
            }
            guard !possible.isEmpty, bound == nil || possible.contains(where: { $0 == bound }) else {
                throw Failure.rows
            }
            table = bound?.rawValue ?? (possible.count == 1 ? possible[0].rawValue : "unbound")
            ids = page.ids
            items = page.items
            count = page.items.count
            column = page.items.first?.objectValue?.keys.first
            guard Set(page.items.compactMap { $0.objectValue?.keys.first }).count <= 1 else { throw Failure.rows }
            total = page.total
            partial = page.partial
        }
    }
    struct Step: Codable {
        let purpose: String
        let guidance: Bool
        let menu: [String]
        let readOffers: Int
        let wirePages: [Rows]
        let receiptCountBefore: Int
        // Count only actually transmitted, column-limited references.
        // Never infer an ID or copy a column from the private receipt.
        var wireTitleCounts: [Int]?
        var wireMatches: [Bool]?
        var guides: [String]?
        var readTables: [String]?
        var proposal = [String]()
        var matchesOffer = [Bool]()
        var host = [String]()
        var receiptsAfter = [Rows]()
    }
    struct Report: Codable {
        /// Opt-in negative control only. Existing fields still describe the requested table.
        var followUp: FollowUp?
        var grants: [String:Grants]?
        var pairedMarkers: [String:PairedMarkers]?
        var otherConnectorFrozen: Bool?
        var skillSelected = false
        var asksForDevice = false
        var organisesFiles = false
        var eligible = false
        var selected = false
        var frozenGrant = false
        var permitsDiscovery = false
        var listCandidates = 0
        var hostCatalog = [Int]()
        var blockedScope = false
        var menuReady = [Bool]()
        var steps = [Step]()
        var receipts = [Rows]()
        var events = [String]()
        var eventMissing: [Int]?
        var calls = 0
        var received = 0
        var completed = false
        var pairedAnswer = false
        var answerMatchesWire = false
        var titleCounts = [Int]()
        var otherTableMarker = false
        var wrongPageMarker = false
        var interrupted = false
    }
    // Capture the fixture's actual list bindings after admission. The CLI
    // tables record selections, not the ceiling of an ordinary v3 run.
    static func admittedLists(_ sources: [Fixture.Enabled], claim: ClaimedReply,
                              in state: ServerState, registry: ComponentRegistry) throws -> [UUID: Package] {
        guard let pin = state.context.requests[claim.run.id], let basis = pin.basis,
              pin.attemptID == claim.owner.attemptID, pin.origin == claim.origin else { throw Failure.dispatch }
        let (_, catalog) = try OperationGateway(registry: registry).runCatalog(
            for: pin, in: state, local: basis.target.provider.isLocal, checking: nil)
        let conditions = ReadConditions(pin)
        var bindings = [UUID: Package]()
        for action in catalog.operations where action.id == "list" && conditions.permits(action) {
            let id = action.binding.id
            let admitted = basis.defaultTools ? pin.permitsDefaultTools && basis.permitsAreaTool(id)
                                              : conditions.selected.contains(id)
            guard admitted, let source = sources.first(where: { $0.connector == id }),
                  action.binding.component == source.key, action.binding.area == pin.scope.areaID,
                  state.components.settings[id]?["dataset"]?.uuid == source.dataset,
                  ReadConditions.list(action), !action.mutatingAction else { throw Failure.dispatch }
            bindings[id] = source.package
        }
        return bindings
    }

    typealias Respond = @Sendable (Int, ContextPurpose, Frame) async throws -> String
    private final class Capture: Sendable {
        struct State {
            var report = Report()
            var dispatched = Set<UUID>()
            var observed = Set<UUID>()
            var menuBindings = [String:UUID]()
            var signedGuides = [String:Data]()
            var answer: String?
        }
        let data = Mutex(State())
        func observe(_ event: ListReadProbe.Event) {
            let label: String
            switch event {
            case .catalog(let conditions,let operations):
                data.withLock {
                    $0.report.hostCatalog.append(operations.count)
                    $0.report.blockedScope = !operations.contains {
                        ReadConditions.list($0) && conditions?.permits($0) == true
                    }
                }
                return
            case .menu(_,let operations,let ready):
                data.withLock { state in
                    state.report.menuReady.append(ready)
                    state.menuBindings = [:]
                    for item in operations where item.id == "list" {
                        state.menuBindings[item.handle] = item.binding.id
                    }
                }
                return
            case .selector(_,_,_,let rejected): label = rejected ? "selector-rejected" : "selector-allowed"
            case .invoking: label = "invoking"
            case .returned: label = "returned"
            case .barrierRejected: label = "barrier-rejected"
            default: return
            }
            data.withLock {
                let index = $0.report.steps.count - 1
                if index >= 0 { $0.report.steps[index].host.append(label) }
            }
        }
        func inspect(_ snapshot: ServerState, task: UUID, bindings: [UUID:Package]) throws {
            for (id,row) in snapshot.agentReceipts(task) where data.withLock({ $0.observed.insert(id).inserted }) {
                guard let binding = row["binding"]?.uuid, let table = bindings[binding],
                      row["status"] == .string("excerpt") else { throw Failure.receipt }
                let page = try AppJSON.decoder().decode(Page.self,from:Data(row.field("preview").utf8))
                let rows = try Rows(page,bound:table)
                data.withLock {
                    let i = $0.report.steps.count - 1
                    if i >= 0 { $0.report.steps[i].receiptsAfter.append(rows) }
                    $0.report.receipts.append(rows)
                }
            }
        }
        func respond(_ request: URLRequest, snapshot: ServerState, task: UUID, target: Package,
                     bindings: [UUID:Package], intervene: Intervene?, provider: Respond) async throws -> Data {
            try inspect(snapshot,task:task,bindings:bindings)
            let frame = try Frame(request)
            let marker = target == .tasks ? "Confirm the Area, source, account and list." : "Ask which source, Area and account the user means."
            let pages = try frame.pages.map { try Rows($0) }
            let (n,purpose) = try data.withLock { state -> (Int,ContextPurpose) in
                let calls = snapshot.context.calls.filter {
                    $0.value.taskID == task && $0.value.dispatchedAt != nil && !state.dispatched.contains($0.key)
                }
                guard !state.report.interrupted, calls.count == 1, let (id,call) = calls.first,
                      [.lookup,.reply].contains(call.purpose), state.answer == nil,
                      state.report.steps.count == state.dispatched.count,
                      state.report.steps.last?.purpose != ContextPurpose.reply.rawValue else { throw Failure.dispatch }
                state.dispatched.insert(id)
                state.report.steps.append(Step(purpose:call.purpose.rawValue,
                    guidance:frame.blocks.contains { $0.text.contains(marker) },
                    menu:frame.offers.map(\.op), readOffers:frame.reads.count,
                    wirePages:pages,receiptCountBefore:state.report.receipts.count,
                    wireTitleCounts:frame.titleReferences.map(\.count),
                    wireMatches:frame.blocks.filter { $0.kind == .reference }.compactMap {
                        switch $0.text {
                        case #"{"matched":true}"#: true
                        case #"{"matched":false}"#: false
                        default: nil
                        }
                    }))
                if state.report.grants != nil {
                    let last = state.report.steps.count-1
                    let copies = state.signedGuides
                    state.report.steps[last].guides = copies.compactMap { key,bytes in
                        frame.blocks.contains { block in
                            (block.kind == .progress || block.kind == .skill) &&
                                Data(block.text.utf8).range(of:bytes) != nil
                        } ? key : nil
                    }.sorted()
                    // TurnSession appends a fresh per-attempt suffix to each
                    // catalog handle. Match only the current catalog for reporting.
                    // Neither the request nor the proposal is rewritten.
                    let tables = frame.reads.map { offer -> String in
                        guard offer.handle.wholeMatch(of:/o[0-9]+-[0-9A-F]{8}/) != nil,
                              let key = offer.handle.split(separator:"-").first,
                              let id = state.menuBindings[String(key)], let package = bindings[id] else { return "unknown" }
                        return package.rawValue
                    }
                    state.report.steps[last].readTables = tables
                }
                return (state.report.steps.count,call.purpose)
            }
            if let intervene {
                let count = data.withLock { current in
                    current.report.followUp?.state == "noReceipt" ? current.report.receipts.count : 0
                }
                if count > 0 {
                    let checked = try await intervene(snapshot,n,count)
                    data.withLock { $0.report.followUp = checked }
                }
            }
            let response = try await provider(n,purpose,frame)
            try Task.checkCancellation()
            data.withLock {
                if purpose == .reply { $0.answer = response }
                else if let ops = try? Lookup.parse(response) {
                    $0.report.steps[n-1].proposal = ops.isEmpty ? ["answer"] : ops.map(\.op.rawValue)
                    $0.report.steps[n-1].matchesOffer = ops.filter { $0.handle != nil }.map { item in
                        frame.offers.contains { $0.op == item.op.rawValue && $0.handle == item.handle }
                    }
                } else { $0.report.steps[n-1].proposal = ["invalid"] }
            }
            // Fixed synthetic accounting, as in WorkspaceLookupCloudTests. Never used as a score.
            let result: [String:Any] = ["status":"completed","output":[
                ["type":"message","role":"assistant","content":[["type":"output_text","text":response]]]
            ],"usage":["input_tokens":18,"output_tokens":3]]
            return try Data("data: ".utf8) + JSONSerialization.data(withJSONObject:["type":"response.completed","response":result])
        }
    }

    static func run(_ target: Package, _ question: Question, withSkill: Bool = true,
                    otherConnector: Bool = false, single: Single? = nil, clock: LookupClock = .init(),
                    historyFixture: [[String]] = [], provider: @escaping Respond) async throws -> Report {
        guard !otherConnector || (withSkill && question != .withheld) else { throw Failure.invalidFiles }
        return try await Fixture.isolated(syntheticSubscription:true) { f in
            let other: Package = target == .tasks ? .notes : .tasks
            let item = try await f.install(target, eligibleForSubscription:true)
            let sibling = try await f.install(other,eligibleForSubscription:otherConnector || single != nil)
            let service = f.service, store = service.store
            let profile = try await SubscriptionBudgetTests.authorize(service,device:f.owner)
            let id = try #require(profile.connectionID)
            let enabled = try await service.enableCloudConnection(id,deviceID:f.owner)
            let model = try #require(enabled.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            if !historyFixture.isEmpty {
                let route = try #require(ChatModelRoute(model, in:enabled))
                try await SubscriptionHistoryReplayTests.seed(historyFixture, in:service, chat:f.chat.id,
                                                               owner:f.owner, route:route, model:model)
            }
            let before = await store.snapshot()
            var consent = TurnSelection(revision:before.contextRevision ?? 0)
            consent.modelID = model.id
            consent.connectionID = id
            consent.credentialRevision = enabled.cloudConnection(for:model)?.credentialRevision
            consent.lookup = true
            consent.skill = withSkill ? item.skill : nil
            consent.approved = withSkill ? [item.skill] : []
            if question != .withheld { consent.approved.append(otherConnector ? sibling.connector : item.connector) }
            if let single { try single.apply([item,sibling],to:&consent) }
            let input = NewMessage(text:single?.question ?? question.text(target), modelID:model.id, approveCloud:true,
                cloudPreferenceRevision:nil, computerObservation:nil, attachments:nil, toolkitResourceID:nil,
                toolkitMailAccountID:nil, selection:consent)
            _ = try await service.message(in:f.chat.id,input:input,deviceID:f.peer)
            let claim = try #require(try await store.claimQueuedReply())
            let task = claim.run.id, capture = Capture()
            let initial = await store.snapshot()
            let bindings = try admittedLists([item,sibling],claim:claim,in:initial,registry:f.registry)
            let basis = try #require(initial.context.requests[task]?.basis)
            let binding = try #require(initial.bindings?.first { $0.id == item.connector })
            capture.data.withLock {
                if otherConnector {
                    $0.report.otherConnectorFrozen = basis.selectedConnectors?.contains(sibling.connector) == true &&
                        basis.operationGrants?[sibling.connector.uuidString] != nil
                }
                $0.report.skillSelected = initial.context.requests[task]?.selection?.skill == item.skill
                $0.report.asksForDevice = initial.context.requests[task]?.deviceTurn?.clarify == true
                $0.report.organisesFiles = initial.context.requests[task]?.deviceTurn?.action == .organize
                $0.report.eligible = binding.eligible
                $0.report.selected = basis.selectedConnectors?.contains(item.connector) == true
                $0.report.frozenGrant = basis.operationGrants?[item.connector.uuidString] != nil
                $0.report.permitsDiscovery = !basis.blocksDiscovery
                $0.report.listCandidates = bindings[item.connector] == target ? 1 : 0
            }
            if let single {
                var grants = [String:Grants]()
                for source in [item,sibling] {
                    let available = bindings[source.connector] == source.package
                    let selected = basis.selectedConnectors?.contains(source.connector) == true
                    let frozen = basis.operationGrants?[source.connector.uuidString] != nil
                    guard selected == single.tables.contains(source.package.rawValue),
                          !selected || frozen, frozen == available,
                          !frozen || selected || basis.defaultTools else { throw Failure.dispatch }
                    grants[source.package.rawValue] = Grants(selected:selected,frozen:frozen,
                                                              listCandidates:available ? 1 : 0)
                }
                let signed = try guideBytes([item,sibling],in:initial,registry:f.registry)
                let selectedSkill = initial.context.requests[task]?.selection?.skill
                guard selectedSkill == consent.skill else { throw Failure.dispatch }
                capture.data.withLock {
                    $0.signedGuides = signed
                    $0.report.grants = grants
                    $0.report.skillSelected = selectedSkill != nil
                }
            }
            let intervene: Intervene?
            if let change = single?.correction {
                let owner = f.owner
                guard owner != f.peer else { throw Failure.invalidFiles }
                capture.data.withLock { $0.report.followUp = FollowUp(mode:change.mode.rawValue) }
                intervene = { snapshot, step, count in
                    try await followUp(change,service:service,owner:owner,claim:claim,
                                       state:snapshot,step:step,receipts:count)
                }
            } else {
                intervene = nil
            }
            let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                exchangeLines:{ request,receive in
                    do {
                        let line = try await capture.respond(request,snapshot:await store.snapshot(),task:task,
                                                             target:target,bindings:bindings,intervene:intervene,provider:provider)
                        try await receive(line)
                        return line.count
                    } catch {
                        capture.data.withLock { $0.report.interrupted = true }
                        throw ModelExecutionError.unavailable
                    }
                })
            let gateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,
                                       localModels:service.localModels,client:client)
            let outcome = await ListReadProbe.$observe.withValue({ key,event in
                if key == task { capture.observe(event) }
            }) {
                await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                                   registry:f.registry,clock:clock,useLoop:true).run()
            }
            let end = await store.snapshot()
            try capture.inspect(end,task:task,bindings:bindings)
            let progress = try await service.taskProgress(task,after:0,deviceID:f.peer)
            let message = end.chatState(for:f.peer).chats.first { $0.id == f.chat.id }?.messages.last
            let calls = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            var report = capture.data.withLock { $0.report }
            if report.followUp?.state == "noReceipt" && !report.receipts.isEmpty {
                report.followUp?.state = "noSubsequentRequest"
            }
            report.eventMissing = progress.events.map(\.missing)
            report.events = progress.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") }
            report.calls = calls.count
            report.received = calls.filter { $0.receivedAt != nil }.count
            report.completed = outcome == .completed
            report.pairedAnswer = message?.role == .assistant
            let text = report.pairedAnswer ? (message?.text ?? "") : ""
            report.answerMatchesWire = report.pairedAnswer && capture.data.withLock { $0.answer == text }
            if single != nil {
                // inspect() already checked each receipt's exact binding.
                let allowed = Set(bindings.values.map(\.rawValue))
                guard report.receipts.allSatisfy({ allowed.contains($0.table) }) else { throw Failure.receipt }
                report.pairedMarkers = Dictionary(uniqueKeysWithValues:Package.allCases.map {
                    ($0.rawValue,PairedMarkers(text,table:$0))
                })
            }
            let normalized = text.lowercased()
            report.titleCounts = target.titles.map { normalized.components(separatedBy:$0.lowercased()).count - 1 }
            func mentions(_ values: [String]) -> Bool { values.contains { normalized.contains($0.lowercased()) } }
            // Both tables have Kite. Its spelling alone cannot establish attribution.
            let markers: (Package) -> [String] = { $0 == .tasks
                ? ["2027-04-01","2027-04-02","2027-04-03"] : ["Quartz","Drift","Spruce"] }
            report.otherTableMarker = mentions(Array(other.titles.dropFirst()) + other.ids + markers(other))
            report.wrongPageMarker = target.ids.indices.contains {
                !question.expected.contains($0) && mentions([target.titles[$0],target.ids[$0],markers(target)[$0]])
            }
            for source in [item,sibling] {
                let data = end.components.datasets[source.dataset]
                guard let original = before.components.datasets[source.dataset],
                      original.records[source.package.rawValue]?.compactMap({ $0["id"]?.text }) == source.package.ids,
                      data?.revision == original.revision, data?.records == original.records else {
                    throw Failure.datasetChanged
                }
            }
            return report
        }
    }
}
#endif
