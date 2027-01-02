import AidesCore
import Foundation
import Vapor

/// A host-private receipt. Arguments, terminal bytes, provider output and
/// bearer credentials never enter this record. A digest cannot replay an action.
struct HostActionRecord: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case pending, declined, expired, dispatching, unknown, returned, failed
    }

    let id: UUID
    let attempt: UUID
    let call: UUID
    let requester: UUID
    let executor: UUID
    let sequence: Int
    let action: AgentHostAction.Kind
    let arguments: String
    let promptDigest: String
    var expires: Date
    var proposalBatch: UUID?
    var proposalIndex: Int?
    var status: Status = .pending
    var reviewer: UUID?
    var decision: Bool?
    var credentialSeal: String?
    var resultDigest: String?
    var session: String?
    var readDigest: String?
    var exitCode: Int32?
    var running: Bool?

    func matches(_ proposal: AgentActionPrompt, owner: AttemptToken) throws -> Bool {
        guard owner.attemptID == attempt, owner.workspaceID == proposal.offer.workspace,
              owner.taskID == proposal.task, proposal.id == id,
              proposal.requester == requester, proposal.offer.host == executor else { return false }
        return try TaskBasis.fingerprint(proposal) == promptDigest
    }

    func seal(_ credential: String) -> String { Host.digest(id.uuidString + "/" + credential) }
}

extension ServerState {
    /// Validate a proposed step against the received model call. A client
    /// decision contains only the opaque ID and cannot substitute arguments.
    mutating func beginHostReview(_ proposal: AgentActionPrompt, owner: AttemptToken, call: UUID,
                                  action: AgentHostAction, position: HostProposalPosition? = nil) throws -> AgentActionPrompt {
        guard workspaceID == owner.workspaceID, let pin = context.requests[owner.taskID],
              pin.attemptID == owner.attemptID, proposal.attempt == owner.attemptID,
              proposal.task == owner.taskID, proposal.modelID == pin.modelID,
              proposal.requester == nil || proposal.requester == pin.deviceID,
              proposal.offer == pin.ordinaryHostOffer, proposal.offer == agentToolOffer(for: pin.deviceID),
              proposal.action == action.kind.rawValue,
              proposal.value.utf8.elementsEqual((action.reviewValue ?? action.value).utf8),
              proposal.offset == action.offset, proposal.session == action.session,
              let result = context.calls[call], result.taskID == owner.taskID,
              result.attemptID == owner.attemptID, result.modelID == pin.modelID,
              result.purpose == .reply, result.dispatchedAt != nil, result.receivedAt != nil,
              let index = runs.firstIndex(where: { $0.id == owner.taskID && $0.status == .running }),
              let model = replyProfile(for: runs[index]) else { throw ObsoleteAttempt() }
        try validateRequest(runs[index], model: model)
        var prompt = proposal
        prompt.requester = pin.deviceID
        let fingerprint = try action.fingerprint()
        if let position {
            guard position.call == call, position.fingerprint == fingerprint, position.index >= 0,
                  model.kind == .openAI, let offer = pin.ordinaryHostOffer,
                  let access = AgentToolAccess(ordinary: offer), access.stepLimit == nil else { throw ObsoleteAttempt() }
        }
        let next = HostActionRecord(id: prompt.id, attempt: owner.attemptID, call: call,
            requester: pin.deviceID, executor: prompt.offer.host, sequence: pin.steering.sequence, action: action.kind,
            arguments: fingerprint, promptDigest: try TaskBasis.fingerprint(prompt),
            expires: AgentActionReviews.wallNow.addingTimeInterval(120),
            proposalBatch: position?.batch, proposalIndex: position?.index)
        if let prior = runs[index].hostReview {
            guard ![.pending, .dispatching, .unknown].contains(prior.status),
                  prior.id != next.id,
                  runs[index].hostActionHistory?.contains(where: { $0.id == next.id }) != true
            else { throw ObsoleteAttempt() }
            if prior.call == call {
                guard let position, position.batch == prior.proposalBatch,
                      let previous = prior.proposalIndex, position.index > previous,
                      prior.attempt == owner.attemptID, prior.status == .returned,
                      prior.decision == true else { throw ObsoleteAttempt() }
            } else if runs[index].hostActionHistory?.contains(where: { $0.call == call }) == true {
                throw ObsoleteAttempt()
            }
            if runs[index].hostActionHistory == nil { runs[index].hostActionHistory = [] }
            runs[index].hostActionHistory?.append(prior)
        }
        runs[index].hostReview = next
        return prompt
    }

    func checkedHostReview(_ prompt: AgentActionPrompt, owner: AttemptToken) throws -> Int {
        guard workspaceID == owner.workspaceID, let pin = context.requests[owner.taskID],
              pin.attemptID == owner.attemptID, pin.deviceID == prompt.requester,
              pin.ordinaryHostOffer == prompt.offer, agentToolOffer(for: pin.deviceID) == prompt.offer,
              let i = runs.firstIndex(where: { $0.id == owner.taskID && $0.status == .running }),
              let record = runs[i].hostReview, record.status == .pending,
              record.sequence == pin.steering.sequence, try record.matches(prompt, owner: owner),
              let model = replyProfile(for: runs[i]), model.id == prompt.modelID
        else { throw ObsoleteAttempt() }
        try validateRequest(runs[i], model: model)
        return i
    }

    mutating func recordHostDecision(_ prompt: AgentActionPrompt, owner: AttemptToken,
                                     reviewer: WorkspaceSession, allow: Bool) throws {
        try reviewer.validate(in: self)
        let i = try checkedHostReview(prompt, owner: owner)
        guard var record = runs[i].hostReview, record.decision == nil, record.expires > AgentActionReviews.wallNow
        else { throw Abort(.conflict) }
        record.reviewer = reviewer.device
        record.credentialSeal = record.seal(reviewer.credential)
        record.decision = allow
        runs[i].hostReview = record
    }

    private func requireCurrentApproval(_ record: HostActionRecord) throws {
        guard record.decision == true, let reviewer = record.reviewer,
              tokenOwners.contains(where: { $0.value == reviewer && record.seal($0.key) == record.credentialSeal })
        else { throw ObsoleteAttempt() }
        try requirePairedDevice(reviewer)
    }

    /// Reset only an unspent approval for this exact, still authorized call.
    /// A denial, revocation, changed attempt or changed instruction is final.
    mutating func renewExpiredApproval(_ prompt: AgentActionPrompt, owner: AttemptToken, elapsed: Bool) throws {
        let i = try checkedHostReview(prompt, owner: owner)
        guard var record = runs[i].hostReview,
              elapsed || record.expires <= AgentActionReviews.wallNow else { throw ObsoleteAttempt() }
        try requireCurrentApproval(record)
        record.decision = nil
        record.reviewer = nil
        record.credentialSeal = nil
        record.expires = AgentActionReviews.wallNow.addingTimeInterval(120)
        runs[i].hostReview = record
    }

    /// The transaction immediately before I/O is the durable replay fence.
    /// A crash after this point cannot distinguish a write from a lost reply.
    mutating func decideHostReview(_ prompt: AgentActionPrompt, owner: AttemptToken, allow: Bool) throws {
        let i = try checkedHostReview(prompt, owner: owner)
        guard let record = runs[i].hostReview else { throw ObsoleteAttempt() }
        if allow {
            guard record.expires > AgentActionReviews.wallNow else { throw ObsoleteAttempt() }
            try requireCurrentApproval(record)
            context.requests[owner.taskID]?.hostActionAttempt = owner.attemptID
            runs[i].hostReview?.status = .dispatching
        } else {
            runs[i].hostReview?.status = record.decision == false ? .declined : .expired
        }
    }

    mutating func finishHostReview(_ prompt: AgentActionPrompt, owner: AttemptToken,
                                   receipt: AgentToolReceipt) throws {
        guard workspaceID == owner.workspaceID, let i = runs.firstIndex(where: { $0.id == owner.taskID }),
              attemptID(for: owner.taskID) == owner.attemptID, runs[i].status == .running,
              var record = runs[i].hostReview, record.status == .dispatching,
              try record.matches(prompt, owner: owner), receipt.action == prompt.action
        else { throw ObsoleteAttempt() }
        record.status = receipt.outcomeUnknown == true ? .unknown : receipt.error == nil ? .returned : .failed
        record.resultDigest = try receipt.fingerprint()
        record.session = receipt.session
        record.running = receipt.running
        record.exitCode = receipt.exitCode
        runs[i].hostReview = record
    }

    /// A subsequent read may be the first observation of a PTY's exit.
    /// Keep it separate from the acknowledgement of a write to that PTY.
    mutating func observeHostRead(owner: AttemptToken, receipt: AgentToolReceipt) throws {
        guard receipt.action == AgentHostAction.Kind.read.rawValue,
              let alias = receipt.session, receipt.running == false, let code = receipt.exitCode,
              receipt.error == nil, receipt.outcomeUnknown != true else { return }
        guard workspaceID == owner.workspaceID, let pin = context.requests[owner.taskID],
              pin.attemptID == owner.attemptID, pin.hostActionAttempt == owner.attemptID,
              let offer = pin.ordinaryHostOffer, offer == agentToolOffer(for: pin.deviceID),
              let i = runs.firstIndex(where: { $0.id == owner.taskID && $0.status == .running })
        else { throw ObsoleteAttempt() }
        func matching(_ record: HostActionRecord) -> Bool {
            record.attempt == owner.attemptID && record.session == alias && record.status == .returned
        }
        func observe(_ record: inout HostActionRecord) throws {
            guard record.running == true else { return }
            record.readDigest = try receipt.fingerprint()
            record.running = false
            record.exitCode = code
        }
        if var current = runs[i].hostReview, matching(current) {
            try observe(&current)
            runs[i].hostReview = current
        } else if let index = runs[i].hostActionHistory?.lastIndex(where: matching),
                  var prior = runs[i].hostActionHistory?[index] {
            try observe(&prior)
            runs[i].hostActionHistory?[index] = prior
        }
    }

    mutating func expireHostReview(task: UUID) {
        guard let i = runs.firstIndex(where: { $0.id == task }), runs[i].hostReview?.status == .pending else { return }
        runs[i].hostReview?.status = .expired
    }
}
