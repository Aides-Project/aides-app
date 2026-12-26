import AidesCore
import CryptoKit
import Foundation
import os

/// Mail providers re-seal the same object for every grant. Compare their
/// native object and revision *before* sealing. Only commitments live in this
/// search or MailTurn. No ID, pin, subject or body is copied between tasks.
final class WorkspaceMailIndex: Sendable {
    struct Stamp: Equatable, Sendable {
        let object: String
        let revision: String
    }

    @TaskLocal static var current: WorkspaceMailIndex?
    private static let key = SymmetricKey(size: .bits256)
    private let rows = OSAllocatedUnfairLock(initialState: [String: Stamp]())

    private func key(_ row: CJ) throws -> String {
        try TaskBasis.fingerprint([row.field("id"), row.field("version")])
    }

    private static func seal(_ fields: [String]) throws -> String {
        let encoded = try JSONEncoder().encode(fields)
        return Data(HMAC<SHA256>.authenticationCode(for: encoded, using: key)).base64EncodedString()
    }

    func record(row: CJ, object: String, revision: String) throws {
        guard !object.isEmpty, !revision.isEmpty else { throw ComponentAdapterError.invalid }
        let key = try key(row)
        let stamp = try Stamp(object: Self.seal(["object", object]),
                              revision: Self.seal(["revision", object, revision]))
        try rows.withLock { entries in
            guard entries.count < 100, entries[key] == nil || entries[key] == stamp else {
                throw ComponentAdapterError.conflict
            }
            entries[key] = stamp
        }
    }

    func stamp(_ row: CJ) throws -> Stamp {
        let key = try key(row)
        guard let value = rows.withLock({ $0[key] }) else { throw ComponentAdapterError.denied }
        return value
    }

    /// Keep the comparison inside the actual approved target task. A model
    /// response, a View pin or a previous attempt cannot populate this index.
    static func target(_ request: HostRequest) async -> WorkspaceMailIndex? {
        guard request.caller == "agent", request.operation["id"] == .string("find"),
              ContentUse.mail(request.execution) else { return nil }
        let state = await request.store.snapshot()
        guard let receipt = state.components.receipts[request.id],
              receipt["status"] == .string("dispatching"),
              let task = receipt["task"]?.uuid, let pin = state.context.requests[task],
              pin.handoffDigest != nil, pin.deviceID == request.device,
              let turn = state.context.mail[task], turn.binding == request.binding.id,
              turn.active(task, in: state) else { return nil }
        return turn.workspaceMail
    }
}
