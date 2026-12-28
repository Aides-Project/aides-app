#if DEBUG
import AidesCore
import Foundation
import Synchronization
@testable import AidesServer

/// The recorder belongs to one CPU trial. Only positions, counts and closed
/// categories survive a callback. No claim, argument, label or name is stored.
final class ComponentListTrace: Sendable {
    typealias Trial = ComponentInputTrial
    typealias Bindings = [UUID: String]

    struct Entry: Encodable, Sendable {
        let stage: String
        var call, step, offerCount: Int?
        var tables, scope, unblocked: [String]?
        var source, namedList, target, record, resolution: String?
        var forbidden, needsCount, requiresMethod, exactCommand, ready, replacing: Bool?
        var matchesSource, matchesPredicate: String?
        var literalCount, inQuestion, inCorrection: Int?
    }

    struct Page: Encodable {
        let table: String?
        let rows: [String]
        let count, total: Int
        let partial: Bool
        init(_ page: Trial.Page, table: String? = nil) {
            self.table = table
            let known = Set(RealComponentFixture.Package.allCases.flatMap(\.ids))
            rows = page.ids.filter(known.contains)
            count = page.items.count
            total = page.total
            partial = page.partial
        }
    }

    struct Request: Encodable {
        let purpose: String
        let step: Int?
        let containsCorrection, correctionAcceptedDuringCall: Bool
        let receiptCount: Int
        let pages: [Page]
    }

    struct Result: Encodable {
        let id: String
        let mode = "cpu-trace"
        let admitted: Bool
        let status, correction, priorFit: String
        let questionMentions: [String]
        let correctionMentions: [String]?
        let events: [Entry]
        let requests: [Request]
        let receipts: [Page]
        let skippedProposals: [Int]
        let unusedProposals, cardCount: Int
    }

    private let log = Mutex([Entry]())

    func record(_ e: Entry) { log.withLock { $0.append(e) } }

    func observe(_ event: ListReadProbe.Event, bindings: Bindings) {
        func table(_ id: UUID) -> String { bindings[id] ?? "unknown" }
        func snapshot(_ stage: String, _ c: ReadConditions?, _ all: [ComponentContextRead]) -> Entry {
            let lists = all.filter(ReadConditions.pagedList)
            var e = Entry(stage:stage)
            e.tables = lists.map { table($0.binding.id) }.sorted()
            guard let c else { e.resolution = "unknown"; return e }
            let row = c.recordRestriction
            e.namedList = c.probeNamedList.map(table)
            e.scope = c.scope?.map(table).sorted()
            e.unblocked = lists.filter { !c.blocks($0) }.map { table($0.binding.id) }.sorted()
            e.target = row?.target.map { table($0.id) }
            e.record = row?.probeKind ?? "nil"
            if c.scope?.isEmpty == true { e.resolution = "empty-scope" }
            else if let row { e.resolution = row.resolved ? "resolved" : "unresolved" }
            else { e.resolution = "no-predicate" }
            e.forbidden = c.forbidden
            e.needsCount = c.needsCount
            e.requiresMethod = c.method
            e.exactCommand = row?.exactRecordCommand
            return e
        }
        switch event {
        case let .catalog(c, lists): record(snapshot("catalog",c,lists))
        case let .revision(c, lists, replacing, conflict):
            var e = snapshot("revision",c,lists)
            if conflict { e.resolution = "conflict" }
            e.replacing = replacing
            record(e)
        case let .menu(c, lists, ready):
            var e = snapshot("menu",c,lists)
            e.ready = ready
            record(e)
        case let .selector(c, action, input, rejected):
            let row = c?.recordRestriction
            var e = Entry(stage:rejected ? "selector-rejected" : "selector-passed")
            e.source = table(action.binding.id)
            e.record = c == nil ? "unknown" : row?.probeKind ?? "nil"
            e.matchesSource = row?.target.map { $0 == action.location ? "yes" : "no" } ?? "unknown"
            e.matchesPredicate = row?.resolved == true ? (row?.matches(input) == true ? "yes" : "no") : "unknown"
            record(e)
        case .barrierRejected: record(Entry(stage:"barrier-rejected"))
        case .invoking: record(Entry(stage:"gateway-entered"))
        case .returned: record(Entry(stage:"gateway-returned"))
        }
    }

    // Count lexical coincidences independently from the actual host predicate.
    // A quoted, denied or superseded literal can occur in the question too.
    func proposal(_ proposal: Trial.Step, step: Int, call: Int, trial: Trial, matches: Int) {
        let input = proposal.input
        var literals = input["ids"]?.strings ?? []
        literals += input["filter"]?.objectValue?.values.compactMap(\.stringValue) ?? []
        literals += input["where"]?.list.compactMap { $0["value"]?.stringValue } ?? []
        var e = Entry(stage:matches == 1 ? "proposed" : "no-unique-offer",call:call,step:step)
        e.source = proposal.table.rawValue
        e.offerCount = matches
        e.literalCount = literals.count
        e.inQuestion = literals.filter { trial.question.contains($0) }.count
        e.inCorrection = trial.correction.map { revision in literals.filter { revision.contains($0) }.count }
        record(e)
    }

    func result(_ r: Trial.Report, trial: Trial) -> Result {
        func mentions(_ text: String) -> [String] {
            let direct = RecallPolicy.direct(text).lowercased()
            return RealComponentFixture.Package.allCases.filter { direct.contains($0.label.lowercased()) }.map(\.rawValue)
        }
        let requests = r.requests.map { call in
            Request(purpose:call.purpose,step:call.scriptedStep,containsCorrection:call.containsCorrection,
                    correctionAcceptedDuringCall:call.correctionAcceptedDuringCall,receiptCount:call.receiptCount,
                    pages:call.pages.map { Page($0) })
        }
        return Result(id:r.id,admitted:r.admitted,status:r.status,correction:r.correction,priorFit:r.priorFit,
            questionMentions:mentions(trial.question),correctionMentions:trial.correction.map(mentions),
            events:log.withLock { $0 },requests:requests,receipts:r.receipts.map { Page($0.page,table:$0.table) },
            skippedProposals:r.skippedProposals,unusedProposals:r.unusedProposals,cardCount:r.observedCardRows.count)
    }
}
#endif
