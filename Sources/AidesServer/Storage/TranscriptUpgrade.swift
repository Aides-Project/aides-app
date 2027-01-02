import AidesCore
import Foundation

/// Decode-only compatibility for signatures created before the transcript
/// became the single source of chat text. No legacy option is carried into
/// live state or used to decide which user or assistant messages to show.
extension ServerState {
    private struct LegacyHeader: Decodable {
        let contextVisibility: [UUID: Int]?
    }
    private struct LegacyRequest: Decodable {
        struct Edit: Decodable { let call: UUID; let originalFloor: Int? }
        let documentChanges: [Edit]?
        let echoOrigins: [UUID]?
        let echoDigest: String?
    }

    /// Formats 12–15 fenced both operations and old copy metadata.
    /// A missing ledger is still an error. Require an actual old row
    /// matching a frozen run before accepting the retired reason.
    func hasRetiredCopyFence(_ rows: [String: Data]) -> Bool {
        for run in runs where run.status == .completed {
            guard case .frozen = run.authority, context.requests[run.id]?.attemptID != nil,
                  let row = rows["request:" + run.id.uuidString],
                  let legacy = try? AppJSON.decoder().decode(LegacyRequest.self, from: row),
                  let origins = legacy.echoOrigins, !origins.isEmpty,
                  let digest = legacy.echoDigest, digest.utf8.count == 64,
                  digest.allSatisfy(\.isHexDigit) else { continue }
            return true
        }
        return false
    }

    mutating func restoreRows(_ rows: [String: Data], snapshot: Data) throws -> Bool {
        try restoreRows(rows)
        let decoder = AppJSON.decoder()
        let old = snapshot.range(of: Data("\"contextVisibility\"".utf8)) == nil ? nil :
            try decoder.decode(LegacyHeader.self, from: snapshot).contextVisibility
        let copies = rows.contains { key, data in
            key.hasPrefix("request:") && data.range(of: Data("\"echoOrigins\"".utf8)) != nil
        }
        guard let old else { return copies }
        // Discard summaries that were already invalid on the old host.
        // Keep the position of the change, so it cannot resurrect an
        // earlier summary. Do not turn it into a confirmed restore action.
        let replies = Dictionary(app.chats.flatMap(\.messages).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, request) in context.requests {
            guard var changes = request.documentChanges, !changes.isEmpty,
                  let row = rows["request:" + id.uuidString] else { continue }
            let legacy = try decoder.decode(LegacyRequest.self, from: row)
            var dirty = false
            for (index, edit) in changes.enumerated() where edit.summary != nil {
                let previous = legacy.documentChanges?.first { $0.call == edit.call }
                let source = edit.source
                let changed = [source.user, source.reply, edit.origin] + request.steering.entries.map(\.id)
                let revoked = changed.contains { key in
                    guard let revision = old[key] else { return false }
                    return revision <= 0 || revision > request.cutoff
                }
                // The original stamp also bound the last re-enable event.
                // An older write must not reappear after an off/on cycle.
                let staleSource: Bool
                if let value = old[source.user], let question = replies[source.user], let reply = replies[source.reply] {
                    let digest = LocalImport.digest(Data(question.text.utf8))
                    staleSource = source.stamp != DocumentFrame.digest("\(value)/\(digest)/" + reply.text)
                } else {
                    staleSource = false
                }
                guard revoked || staleSource || previous?.originalFloor != old[edit.origin] else { continue }
                changes[index] = .init(order: edit.order, call: edit.call, source: source,
                                       creator: edit.creator, origin: edit.origin,
                                       updates: edit.updates, summary: nil, seal: "")
                dirty = true
            }
            if dirty { context.requests[id]?.documentChanges = changes }
        }
        return true
    }
}
