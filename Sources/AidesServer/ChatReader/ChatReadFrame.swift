import AidesCore
import AidesExecution
import Foundation

/// A synchronous check for the host's review, reservation and commit
/// transactions. The host owns the approval and the per-call bindings in
/// the snapshot. Neither the model nor a paired client supplies these.
struct ChatReadFrame: Sendable {
    typealias Failure = ChatReadAccess.Failure

    /// Write alongside the host's accounting of the actual lookup result.
    /// No prompt, answer, provider metadata or command text is retained.
    struct Account: Sendable, Equatable {
        let task, attempt, grant, call: UUID
        let frameDigest, commandDigest: String
    }

    let plan: ContextPlan
    private let window: ChatReadAccess.Window
    private let prior: [ChatReadReceipt]
    private let digest: String

    /// The account binds the exact issued frame. Revalidation must reuse
    /// these scalars, even after time passes and this call settles.
    static func meter(_ purpose: ContextPurpose, window: ChatReadAccess.Window,
                      state: ServerState) throws -> ContextPlan.Meter? {
        let pin = window.request
        guard pin.basisVersion == 13, pin.selection?.permitsChatBrowse == true,
              pin.permitsContinuedPlanning else { return nil }
        guard let run = state.runs.first(where: { $0.id == pin.taskID }) else { throw Failure.changed }
        let usage = try state.executionTokenUsage(for: pin.taskID, modelID: window.model.id, purpose: purpose)
        return ContextPlan.Meter(usage, model: window.model, purpose: purpose, previous: nil,
            elapsed: Date.now.timeIntervalSince(run.createdAt), cost: .init(in: state, for: pin.taskID),
            method: pin.basis?.method)
    }

    init(_ purpose: ContextPurpose, window: ChatReadAccess.Window, reading: ChatReading,
         meter: ContextPlan.Meter? = nil) throws {
        var plan = try reading.plan(purpose, window: window)
        if let meter { plan = try plan.metered(meter) }
        self.plan = plan
        self.window = window
        self.prior = reading.receipts
        self.digest = try TaskBasis.fingerprint([purpose.rawValue, plan.input.reviewableText(),
            TaskBasis.fingerprint(plan.trace.sources), window.approval.offer.historyDigest] +
            reading.receipts.map { $0.call.uuidString })
    }

    func account(_ result: CallResult) throws -> Account {
        guard plan.purpose == .lookup, result.output.functionCall == nil else { throw Failure.invalid }
        let scope = window.approval.offer
        return Account(task: scope.task, attempt: scope.attempt, grant: window.approval.id, call: result.id,
                       frameDigest: digest, commandDigest: LocalImport.digest(Data(result.output.text.utf8)))
    }

    /// The caller still runs DispatchPolicy. Pass the additional reply id
    /// only at commit, after the reply itself has already been dispatched.
    func validate(_ actual: ContextPlan, in snapshot: ChatReadAccess.Snapshot,
                  committingReply: UUID? = nil) throws {
        if plan.purpose == .lookup {
            guard committingReply == nil, prior.last?.finished != true else { throw Failure.exhausted }
        }
        guard actual.purpose == plan.purpose,
              actual.input.currentMessage.sourceMessageID == window.request.origin,
              actual.input.history.isEmpty, actual.input.excerpts.isEmpty, actual.input.userUpdates.isEmpty,
              actual.input.preference == nil, actual.input.attachments.isEmpty, actual.input.responseFunctions == nil,
              actual.input.blocks == plan.input.blocks,
              try actual.input.reviewableText().utf8.elementsEqual(plan.input.reviewableText().utf8),
              actual.dependencies.blocks == plan.dependencies.blocks,
              actual.dependencies.mandatory == plan.dependencies.mandatory,
              actual.dependencies.lookup == plan.dependencies.lookup,
              actual.dependencies.uses == plan.dependencies.uses,
              actual.dependencies.taskID == window.request.taskID,
              actual.dependencies.attemptID == window.request.attemptID,
              actual.trace.calls == plan.trace.calls, actual.trace.restricted, actual.trace.approved,
              actual.trace.omissions == plan.trace.omissions,
              try TaskBasis.fingerprint(actual.trace.sources) == TaskBasis.fingerprint(plan.trace.sources)
        else { throw Failure.changed }
        try Self.check(snapshot, window: window, prior: prior, committingReply: committingReply)
    }

    static func check(_ snapshot: ChatReadAccess.Snapshot, window: ChatReadAccess.Window,
                      prior: [ChatReadReceipt], adding: Account? = nil, committingReply: UUID? = nil) throws {
        let active = try ChatReadAccess.resolve(window.approval, in: snapshot)
        guard active.pairs == window.pairs, active.hasGaps == window.hasGaps else { throw Failure.changed }
        for item in prior {
            guard snapshot.accounts[item.call] == item.account else { throw Failure.changed }
        }
        var ids = Set(prior.map(\.call))
        if let adding {
            guard ids.insert(adding.call).inserted, snapshot.accounts[adding.call] == adding
            else { throw Failure.invalid }
        }
        let pin = active.request
        guard snapshot.state.consumedLookups(for: pin.taskID) == ids.count else { throw Failure.changed }
        var reply = committingReply
        for (id, record) in snapshot.state.context.calls where record.taskID == pin.taskID {
            if record.purpose == .reply {
                guard id == reply, record.attemptID == pin.attemptID, record.subagent == nil,
                      record.modelID == pin.modelID, record.dispatchedAt != nil else { throw Failure.changed }
                reply = nil
            } else if record.purpose == .lookup {
                guard ids.remove(id) != nil, record.attemptID == pin.attemptID, record.subagent == nil,
                      record.modelID == pin.modelID, record.dispatchedAt != nil, record.receivedAt != nil
                else { throw Failure.changed }
            }
        }
        guard ids.isEmpty && reply == nil else { throw Failure.changed }
    }
}
