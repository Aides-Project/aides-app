import AidesCore
import Foundation

extension FastmailReader {
    static let queryVersion = "inbox-count-v1"

    static func snapshot(_ session: ServiceSession) async throws -> CJ {
        guard let snapshot = try await session.cachedSync(operation: "refresh", input: .object([:]),
                                                           queryVersion: queryVersion),
              let count = snapshot.result["unread"]?.intValue, count >= 0,
              let timestamp = snapshot.result["updated"]?.stringValue else {
            return .object(["status":.string("empty")])
        }
        return .object(["status":.string("ok"), "unread":.int(count), "updated":.string(timestamp),
                        "stale":.bool(snapshot.stale)])
    }

    func refresh() async throws -> CJ {
        try await session.sync(queryVersion: Self.queryVersion, mode: .delta) { cursor in
            var states = [String:String]()
            if let baseline = cursor.baseline, let bytes = Data(base64Encoded: baseline),
               let previous = try? JSONDecoder().decode([String:String].self, from: bytes) {
                states = previous
            }
            var changed = false
            for kind: JMAPKind in [.email, .thread, .mailbox] {
                let key = kind.rawValue
                if let prior = states[key] {
                    do {
                        let pages = try await client.changePages(kind, since: prior, maxChanges: 500)
                        guard let current = pages.last?["newState"]?.stringValue else {
                            throw ComponentAdapterError.invalid
                        }
                        states[key] = current
                        changed = changed || prior != current
                        continue
                    } catch JMAPError.cannotCalculateChanges {
                        // Rebuild only this lost data type, retaining the other
                        // watermarks. The projection never stores message rows.
                    }
                }
                changed = true
                if kind != .mailbox {
                    let result = try await client.get(kind, ids: [], properties: ["id"])
                    states[key] = try result.field("state")
                }
            }
            if !changed { return .unchanged }
            let result = try await client.get(.mailbox, ids: nil, properties: ["id","role","unreadEmails"])
            let boxes = result["list"]?.list ?? []
            let inbox = try role("inbox", in: boxes)
            guard let unread = boxes.first(where: { $0["id"] == .string(inbox) })?["unreadEmails"]?.intValue,
                  unread >= 0 else { throw ComponentAdapterError.invalid }
            states[JMAPKind.mailbox.rawValue] = try result.field("state")
            guard states.values.allSatisfy({ !$0.contains("://") }) else { throw ComponentAdapterError.invalid }
            let baseline = try JSONEncoder().encode(states).base64EncodedString()
            return .page([.upsert("inbox", .int(unread))], next: nil, baseline: baseline)
        } project: { rows in
            guard let count = rows["inbox"]?.intValue else { throw ComponentAdapterError.invalid }
            return .object(["status":.string("ok"), "unread":.int(count),
                            "updated":.string(ISO8601DateFormatter().string(from:.now))])
        }
    }
}
