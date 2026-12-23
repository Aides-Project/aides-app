import AidesCore
import Foundation

/// Private, durable recovery evidence. The operation UUID and this ledger
/// are sealed before dispatch. No recipients, body or filenames in receipts.
struct MailSubmission: Codable, Sendable {
    let operation: UUID
    let scope: String
    let key: String
    var sequence: Int = 0
    let email: String
    let identity: String
    let baseline: String
    let blob: String
    let sent: String
    let drafts: String
    var submission: String?
    var status = "unknown"
    var filed = false
    // One approved IMAP composition cannot be replayed by staging it again.
    var replyID: UUID?

    var result: CJ {
        .object(["status":.string(status), "operation":.id(operation), "filed":.bool(filed)])
    }

    func reserve(_ request: HostRequest) async throws -> Self {
        try await request.check()
        return try await request.store.update { state in
            try request.checkConnectionLease(in:state)
            guard var storage = state.components.mail,
                  state.components.receipts[operation]?["status"] == .string("dispatching"),
                  storage.remote[key]?.scope == scope,
                  storage.submissions.count < 50000, storage.submissions[operation] == nil,
                  !storage.submissions.values.contains(where: {
                      ($0.key == key || (replyID != nil && $0.replyID == replyID)) && $0.status != "rejected"
                  })
            else { throw ComponentAdapterError.conflict }
            // Workspace date encoding may truncate to seconds. Preserve
            // dispatch order across restarts and concurrent client calls.
            var reserved = self
            // Purging a different account can leave holes. Never reuse an
            // ordering number and accidentally reconcile an older operation.
            let last = storage.submissions.values.map(\.sequence).max() ?? 0
            guard last < Int.max else { throw ComponentAdapterError.limit }
            reserved.sequence = last + 1
            storage.submissions[operation] = reserved
            state.components.mail = storage
            return reserved
        }
    }

    func record(_ request: HostRequest) async throws -> CJ {
        try await request.store.update { state in
            try request.checkConnectionLease(in:state)
            guard let prior = state.components.mail?.submissions[operation], prior.scope == scope,
                  prior.key == key else { throw ComponentAdapterError.conflict }
            guard !["verified","rejected"].contains(prior.status),
                  prior.submission == nil || prior.submission == submission else { return prior.result }
            state.components.mail?.submissions[operation] = self
            return result
        }
    }
}
