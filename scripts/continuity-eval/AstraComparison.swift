// Build only with astra-comparison.py in a disposable, network-denied test tree.
// The harness inserts the same questions, changed cells, receipts and paired
// projection checks as MLXContinuity. The only transport out is an exact body
// through a private channel. No real credential is present in this process.
#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

struct AstraComparison {
    // INCLUDE AUDIT

    struct Boundary: Encodable {
        var provider: String
        var configuredWindow, pinnedWindow: Int?
        var eligibleBindings, approvedDocuments: Int
        var cloudApproved, continuing: Bool
        var apiDocumentChecksVersion: Int?
        // The optional flag on SubagentProgress only applies to cancellations.
        // Match all dispatches to the transport by call UUID, never by ordinal.
        var cancelledAfterCloudDispatch: [Int]
        var budgets: [Budget]
    }
    struct Budget: Encodable {
        let id: UUID
        let inputLimit: Int
        let outputLimit: Int?
        let reserved: Int?
        let dispatchedAt, receivedAt: Date?
    }
    struct Result: Encodable {
        let boundary: Boundary
        let report: Report
    }

    /// Every call has a unique, host-assigned ID. The runner observes the
    /// original bytes once, independently of completion/cancellation order.
    private static func exchange(_ request: URLRequest, root: URL) async throws -> HTTPPayload {
        let body = try SubagentAPI.body(request)
        guard let id = ModelGateway.currentCallID else { throw SubagentAPI.Failure.unexpectedWire }
        let dir = root.appending(path: id.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let status = dir.appending(path: "status")
        try Task.checkCancellation()
        try body.write(to: dir.appending(path: "body"), options: .atomic)
        let deadline = ContinuousClock.now.advanced(by: .seconds(150))
        defer {
            if Task.isCancelled { try? Data().write(to: dir.appending(path: "cancelled")) }
        }
        while !FileManager.default.fileExists(atPath: status.path) {
            guard ContinuousClock.now < deadline else { throw SubagentAPI.Failure.invalidResponse }
            try await Task.sleep(for: .milliseconds(15))
        }
        try Task.checkCancellation()
        guard let code = Int(try String(contentsOf: status, encoding: .utf8)),
              (100...599).contains(code) else { throw SubagentAPI.Failure.invalidResponse }
        let response = try Data(contentsOf: dir.appending(path: "response"))
        guard response.count <= ModelTransport.maximumResponseBytes else { throw ModelExecutionError.outputLimit }
        return HTTPPayload(statusCode: code, body: response)
    }

    @Test func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["AIDES_ASTRA_TRIAL"]))
        let variant = try #require(environment["AIDES_ASTRA_CASE"])
        try #require(["ordinary", "values", "documents", "reverse"].contains(variant))
        let team = variant == "documents" || variant == "reverse"
        let trial: Trial = team ? .documents : .ordinary
        let reverse = variant == "reverse"
        let result = try await RealComponentFixture.isolated(syntheticResponses: true) { f in
            let store = f.service.store
            let sources: [RealComponentFixture.Enabled]
            let documents: [UUID]
            if team {
                sources = []
                let ordered = try await Self.logs(f)
                documents = reverse ? Array(ordered.reversed()) : ordered
            } else {
                if variant == "values" { sources = try await Self.installChangedLists(f) }
                else {
                    sources = try await [f.install(.tasks, eligibleForSubscription: true),
                                         f.install(.notes, eligibleForSubscription: true)]
                }
                documents = []
            }
            let connection = try await SubagentAPI.connection(f)
            let enabled = try await f.service.enableCloudConnection(connection, deviceID: f.owner)
            let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
            try #require(model.kind == .openAI && model.model == SubagentAPI.model)
            let route = try #require(ChatModelRoute(model, in: enabled))
            let initial = await store.snapshot()
            let eligible = (initial.bindings ?? []).filter { $0.eligible == true && $0.kind == .connector }
            try #require(eligible.count == (team ? 1 : 2))
            var selection: TurnSelection?
            if team {
                var choice = TurnSelection(revision: try #require(initial.contextRevision))
                choice.modelID = route.modelID
                choice.connectionID = route.connectionID
                choice.credentialRevision = route.credentialRevision
                choice.preferenceRevision = initial.app.settings.preferenceRevision
                choice.lookup = true
                choice.subagents = true
                choice.documents = documents
                choice.approved = documents
                choice.sharedSubagentInput = SharedSubagentInput(trial.question, continuing: true)
                selection = choice
            }
            let message = NewMessage(text: trial.question, modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            let sender = f.peer
            let start = ContinuousClock.now
            _ = try await f.service.message(in: f.chat.id, input: message, deviceID: sender)
            let claim = try #require(try await store.claimQueuedReply())
            let task = claim.run.id
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[task])
            try pin.validateFormat()
            try #require(pin.deviceID == sender && pin.modelID == model.id && pin.connectionID == connection)
            try #require(pin.permitsSubagents == team && pin.continuingTeam == team)
            try #require(pin.hasAPIDocumentChecks == team)
            try #require(pin.credentialRevision == route.credentialRevision)
            let admitted = try Flagship.admittedLists(sources, claim: claim, in: state, registry: f.registry)
            if team {
                try #require(documents.count == 2 && Set(documents).count == 2 && admitted.isEmpty)
                try #require(pin.selection?.documents == documents && pin.selection?.approved == documents)
                try #require(pin.ordinaryHostOffer == nil)
            } else {
                try #require(pin.selection == nil && pin.permitsDefaultTools && pin.basis?.defaultTools == true)
                try #require(admitted.values.map(\.rawValue).sorted() == ["notes", "tasks"])
            }

            let client = ModelClient(exchange: { request in
                try await Self.exchange(request, root: root)
            }, exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: f.service.localModels, client: client)
            // INCLUDE MONITOR
            let status = try await Self.dispatch(task: task, trial: trial, tables: admitted, audit: audit, mark: mark) {
                await runtime.run()
            }
            let elapsed = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
            let end = await store.snapshot()
            try end.validateSubagentCalls()
            let progress = try await f.service.taskProgress(task, after: 0, deviceID: sender)
            let workers = progress.summary?.subagents ?? []
            try #require(workers.allSatisfy { !$0.local })
            let captured = audit.data.withLock { $0 }
            // INCLUDE VERIFY
            let budgets = captured.frames.compactMap { frame -> Budget? in
                guard let entry = booked[frame.id] else { return nil }
                return Budget(id: frame.id, inputLimit: ContextBudget(model: model, purpose: entry.purpose).limit,
                    outputLimit: frame.outputLimit, reserved: entry.executionTokenReservation,
                    dispatchedAt: entry.dispatchedAt, receivedAt: entry.receivedAt)
            }
            let boundary = Boundary(provider: model.model, configuredWindow: model.contextLength,
                pinnedWindow: pin.contextLength, eligibleBindings: eligible.count,
                approvedDocuments: pin.selection?.approved.count ?? 0, cloudApproved: true,
                continuing: pin.continuingTeam,
                apiDocumentChecksVersion: pin.basis?.apiDocumentChecksVersion,
                cancelledAfterCloudDispatch: workers.filter { $0.sentToCloud == true }.map(\.ordinal),
                budgets: budgets)
            let report = Report(trial: trial, peer: true, model: model.model, window: model.contextLength,
                policy: pin.basis?.selectionPolicy, defaultTools: pin.basis?.defaultTools == true,
                continuingTeam: pin.continuingTeam, listAccess: admitted.values.map(\.rawValue).sorted(),
                status: status, calls: calls, timeline: timeline.withLock { $0 },
                progress: progress.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") },
                workers: workers.map(Worker.init), preview: captured.preview, decoding: nil,
                workerCallIDs: calls.filter { $0.worker != nil }.map(\.id),
                validation: captured.validation, originalOrder: reverse ? [2, 1] : documents.indices.map { $0 + 1 },
                receipts: receipts, elapsedMS: elapsed, answer: owner.answer, noSubtasksDispatched: both,
                negotiated: true, inspected: nil, audit: captured.frames, variant: variant,
                operations: captured.operations, delivery: delivery)
            return Result(boundary: boundary, report: report)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(result).write(to: root.appending(path: "report.json"), options: .withoutOverwriting)
    }
}
#endif
