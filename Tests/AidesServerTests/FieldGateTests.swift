#if DEBUG && !canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Observe one real admission and the existing menu path without dispatch.
/// Each call owns its capture. Never send questions, titles or handles to
/// the diagnostic sink. Based on the isolated fixture in FieldDenialTests.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct FieldGateTests {
    typealias Sample = FieldObservationTests.Replay
    private struct Capture: Sendable {
        var rule: ReadConditions?
        var ops: [ComponentContextRead] = []
        var ready: Bool?
    }

    private struct Report: Encodable {
        var stage: String
        var category: String
        var reason: String
        var frozenScope: String?
        var selected: Int?
        var available: Int?
        var offered: Int?
        var ready: Bool?
        var forbidden: Bool?
        var path: [String] = []
        var observed: [String] = []
        var denials: [String] = []
        var notReached = Report.stages
        let limitation = "noIndependentClearance"
        static let stages = ["choice","speech","comparison","record","selector","output","timing",
            "prerequisites","page","exactCommand","pageOutput","exclusions","clauses","bindings",
            "addresses","menu","population","intersection","barrier.scope","barrier.methodOrCount",
            "barrier.prior","barrier.guide"]

        mutating func finish(_ capture: Capture, trace: [String]) {
            // Keep nested command boundaries in the ordered path. A
            // missing check can be inapplicable as well as short-circuited.
            path = trace
            notReached = Self.stages.filter { !trace.contains($0) }
            for mark in trace where mark.hasPrefix("deny.") {
                denials.append(String(mark.dropFirst(5)))
            }
            observed += trace.filter { $0.hasPrefix("signal.") }
            ready = capture.ready
            available = capture.ops.count
            guard let rule = capture.rule else { return }
            forbidden = rule.forbidden
            for (flag,name) in [(rule.pendingChoice,"pendingChoice"),(rule.prior,"prior"),
                (rule.method,"method"),(rule.needsCount,"needsCount"),(rule.scope?.isEmpty == true,"emptyScope"),
                (rule.excludedLabel != nil,"excludedSource"),(rule.unresolvedComparison,"unresolvedComparison")] {
                if flag { observed.append(name) }
            }
            if let row = rule.recordRestriction {
                observed.append(row.probeKind)
                if row.needsExactList { observed.append("listUnresolved") }
                if row.hasUnverifiedList { observed.append("unverifiedList") }
                if row.resolved { observed.append("boundRecord") }
            }
            guard stage == "denied" else { return }
            // This classification explains a stop. Neither this summary
            // nor the absence of an observed ban can grant any operation.
            if let ban = denials.first(where: { ["tools","messageOnly","speech","planOnly"].contains($0) }) {
                (category,reason) = ("hardStop",ban)
            } else if let hold = denials.first(where: { ["pendingChoice","separateChoice","deferred","stopCondition"].contains($0) }) {
                (category,reason) = ("hold",hold)
            } else if observed.contains("signal.noReadPattern") || observed.contains("signal.exclusion") {
                (category,reason) = ("restriction","readExclusion")
            } else if let first = denials.first {
                reason = first
                switch first {
                case "unselectedSource": category = "noGrant"
                case "nounConflict","recordIntersection","conflictingBindings","conflictingQualifier","multipleAliases",
                     "ambiguousName","ambiguousBinding","narrowedSource","areaConflict","excludedOwner",
                     "methodConflict","predicateConflict","ambiguousOwner": category = "conflict"
                case "unavailableField","outputColumn","projectionField","missingPageColumn","subjectField": category = "field"
                case "recordLiteral": category = rule.recordRestriction?.probeKind == "title" ? "title" : "predicate"
                case "subjectEligibility","recordSource","noMatchingOwner","unboundSource","subjectOwner": category = "source"
                case "noApprovedPopulation": category = "population"
                case "unaccountedClause","unprovenAction","titleIntentConflict","unresolvedComparison","unresolvedPageOutput","pagePrerequisite",
                     "comparisonPolicy","separateCommand","indirectRequest","directAction","quotedArgument",
                     "unnamedExclusion","excludedOrQuoted","noSingleSelection","multipleChoices",
                     "projectionScope","unparsedClauses","pageCeiling","location","menuCounts",
                     "menuAction","schemaOrBinding": category = "unresolved"
                default: category = "unknown"
                }
            } else if rule.scope?.isEmpty == true {
                (category,reason) = ("conflict","emptyScope")
            }
        }
    }

    private static func inspect(_ sample: Sample) async throws -> Report {
        let q = sample.question
        let grants = try #require(sample.grants)
        let api = sample.route == "api"
        try #require(sample.proposal == nil)
        return try await RealComponentFixture.isolated(syntheticSubscription:!api,syntheticResponses:api) { f in
            let store = f.service.store
            let claim: ClaimedReply
            let sources: [RealComponentFixture.Enabled]
            do {
                (claim,sources,_) = try await SubagentFixture.submit(q,fixture:f,grants:grants,solo:true,
                    billing:api ? .openai : .subscription,noLookup:sample.noLookup == true)
            } catch let failure as SubagentFixture.AdmissionFailure {
                let end = await store.snapshot()
                try #require(end.context.calls.isEmpty && end.components.receipts.isEmpty)
                if CloudDeliveryRestriction.applies(to:q) {
                    return Report(stage:failure.rawValue,category:"hardStop",reason:"localOnly")
                }
                if failure == .sourceConflict {
                    return Report(stage:failure.rawValue,category:"hardStop",reason:"sourceConflict")
                }
                return Report(stage:failure.rawValue,category:"unknown",reason:"admission")
            }
            let id = claim.run.id
            let state = await store.snapshot()
            try #require(state.context.calls.isEmpty && state.agentReceipts(id).isEmpty)
            let pin = try #require(state.context.requests[id])
            let model = try #require(state.replyProfile(for:claim.run))
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            try #require(base.currentMessage.text.utf8.elementsEqual(q.utf8))
            let chosen = Set(pin.selection?.approved ?? [])
            var report = Report(stage:"scope",category:"noGrant",reason:"lookupOff",
                                frozenScope:pin.basis?.lookupScope?.rawValue,selected:chosen.count)
            // Discovery can be closed before the first ReadConditions.
            // Preserve the existing frozen scope, not a guessed explanation
            // for it. The signals below never decide a result or a grant.
            let intent = LookupIntent(q)
            if intent.suspended { report.observed.append("signal.suspended") }
            if intent.supplied { report.observed.append("signal.supplied") }
            if intent.conflictingNames { report.observed.append("signal.conflictingNames") }
            if intent.unparsedTitle { report.observed.append("signal.unparsedTitle") }
            if !intent.excluded.isEmpty { report.observed.append("signal.excludedSource") }
            guard pin.selection?.lookup == true, !pin.steering.noLookup else { return report }
            guard !chosen.isEmpty else { report.reason = "noSelectedSource"; return report }
            guard let basis = pin.basis, !basis.blocksDiscovery else {
                switch pin.basis?.lookupScope {
                case .noTools, .noToolsOrMethods:
                    (report.category,report.reason) = ("hardStop","toolsDisabled")
                case .messageOnly:
                    (report.category,report.reason) = ("restriction","messageOnly")
                default:
                    (report.category,report.reason) = ("restriction","discoveryBound")
                }
                return report
            }
            guard basis.approvedCloud, !model.kind.isLocal, pin.steering.sequence == 0,
                  claim.reviewModelID == nil, !pin.permitsSubagents, pin.needsNewApproval != true,
                  Set(basis.selectedConnectors ?? []) == chosen,
                  TurnOmission.cloudIssue(q,prior:[],audience:.ordinary) == nil
            else { report.category = "unknown"; report.reason = "routeOrScope"; return report }
            let capture = Mutex(Capture())
            let watch: @Sendable (UUID,ListReadProbe.Event) -> Void = { task,event in
                guard task == id else { return }
                switch event {
                case .catalog(let rule,let ops):
                    capture.withLock { $0 = .init(rule:rule,ops:ops) }
                case .menu(let rule,let ops,let ready):
                    capture.withLock { $0 = .init(rule:rule,ops:ops,ready:ready) }
                case .invoking,.returned: Issue.record("Unexpected read during diagnosis")
                default: break
                }
            }
            let events = Mutex<[String]>([])
            let watchCheck: @Sendable (String) -> Void = { mark in
                events.withLock {
                    // The barrier is read multiple times while building a plan.
                    if mark.hasPrefix("barrier.") && $0.contains(mark) { return }
                    $0.append(mark)
                }
            }
            let stage: (String,String,String,Int?) = try await ListReadProbe.$check.withValue(watchCheck) {
                try await ListReadProbe.$observe.withValue(watch) {
                    var turn = try await TurnSession(pin,latest:{ await store.snapshot() },work:claim.run,model:model,
                        registry:f.registry,base:base,componentStore:store,componentHost:f.service.host)
                    guard turn.needsLookup else { return ("noPlan","bypassed","noPlanningStep",nil) }
                    switch try turn.prepareLookup(model:model) {
                    case .missingPrerequisite: return ("missing","hold","missingPrerequisite",nil)
                    case .denied: return ("denied","unknown","unknownBarrier",nil)
                    case .request(let plan):
                        let count = plan.input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }.count
                        return ("request","existing",count > 0 ? "readMenu" : "otherMenu",count)
                    }
                }
            }
            let result = capture.withLock { $0 }
            try #require(result.ops.allSatisfy { op in
                chosen.contains(op.binding.id) && sources.contains { $0.connector == op.binding.id } &&
                    op.explicit && !op.privateTurn && !op.mutatingAction && op.id == "list" &&
                    op.effects == "read" && op.revision != nil && op.binding.eligible
            })
            (report.stage,report.category,report.reason,report.offered) = stage
            report.finish(result,trace:events.withLock { $0 })
            let end = await store.snapshot()
            try #require(end.context.calls.isEmpty && end.agentReceipts(id).isEmpty)
            return report
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FIELD_GATE"] == "synthetic"))
    func observe() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FIELD_INPUT"])
        let rows = try JSONDecoder().decode([Sample].self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        try #require((1...100).contains(rows.count))
        for (i,row) in rows.enumerated() {
            let report = try await Self.inspect(row)
            let data = try JSONEncoder().encode(report)
            print("field-gate \(i) \(data.base64EncodedString())")
        }
    }

    @Test func reachedChecksAreNotInferredFromUnsetFlags() async throws {
        let question = "Is there a task titled Kite in Tasks?"
        let allowed = try await Self.inspect(.init(question:question, proposal:nil, grants:"both"))
        #expect(allowed.offered == 1)
        #expect(allowed.forbidden == false && allowed.denials.isEmpty)
        #expect(allowed.path.contains("barrier.guide"))
        let none = try await Self.inspect(.init(question:question, proposal:nil, grants:"none"))
        #expect(none.category == "noGrant" && none.path.isEmpty)
        let delayed = try await Self.inspect(.init(question:"Ask me first before reading. " + question,
                                                   proposal:nil, grants:"tasks"))
        #expect(delayed.offered == nil)
        #expect(delayed.forbidden == true)
        #expect(delayed.notReached.contains("barrier.prior"))
        #expect(!delayed.denials.isEmpty)
        let conflict = try await Self.inspect(.init(question:"Can you find a note titled Kite in Tasks?",
                                                     proposal:nil, grants:"both"))
        #expect(conflict.category == "conflict" && conflict.denials.contains("nounConflict"))
        #expect(conflict.notReached.contains("exclusions"))
        let noTools = try await Self.inspect(.init(question:"Do not use tools. " + question,
                                                    proposal:nil, grants:"tasks"))
        #expect(noTools.reason == "toolsDisabled" && noTools.path.isEmpty)
        let policy = try await Self.inspect(.init(question:"Get my approval before making changes. Go ahead and check the priority of Pine in Tasks.",
                                                   proposal:nil, grants:"both"))
        #expect(policy.path.contains("separatePolicy"))
        #expect(policy.path.contains("population") && policy.category == "population")
        #expect(policy.denials == ["noApprovedPopulation","separateCommand"])
        let local = try await Self.inspect(.init(question:"只在本机处理，不要请求云模型。" + question,
                                                 proposal:nil, grants:"tasks"))
        #expect(local.reason == "localOnly" && local.path.isEmpty)
    }
}
#endif
