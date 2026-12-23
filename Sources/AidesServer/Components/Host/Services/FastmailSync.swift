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

    private func statistics(_ plan: MailStatistics, inbox: String) async throws -> [SyncChange] {
        let limit = min(client.service.limits["maxObjectsInGet"]?.intValue ?? 50,50)
        guard limit > 0 else { throw ComponentAdapterError.limit }
        let result = try await client.query(filter:["inMailbox":.string(inbox)],position:0,limit:limit + 1)
        let ids = result["ids"]?.strings ?? []
        guard !ids.isEmpty else { return try plan.changes([],partial:false) }
        let page = try await client.get(.email,ids:Array(ids.prefix(limit)),
                                        properties:["id","keywords","receivedAt","mailboxIds"])
        let items = try (page["list"]?.list ?? []).map { row -> MailStatistics.Item in
            guard row["mailboxIds"]?[inbox] == .bool(true),
                  let flags = row["keywords"]?.objectValue, flags.values.allSatisfy({ $0 == .bool(true) })
            else { throw ComponentAdapterError.conflict }
            return try .init(starred:flags["$flagged"] != nil,unread:flags["$seen"] == nil,
                             received:MailStatistics.Item.timestamp(row.field("receivedAt")))
        }
        return try plan.changes(items,partial:items.count < ids.count || (result["total"]?.intValue ?? 0) > items.count)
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
            // "Today" is calendar-relative even when the provider delta is empty.
            let plan = try await MailStatistics.plan(session)
            if !changed && plan == nil { return .unchanged }
            let result = try await client.get(.mailbox, ids: nil, properties: ["id","role","unreadEmails"])
            let boxes = result["list"]?.list ?? []
            let inbox = try role("inbox", in: boxes)
            guard let unread = boxes.first(where: { $0["id"] == .string(inbox) })?["unreadEmails"]?.intValue,
                  unread >= 0 else { throw ComponentAdapterError.invalid }
            states[JMAPKind.mailbox.rawValue] = try result.field("state")
            guard states.values.allSatisfy({ !$0.contains("://") }) else { throw ComponentAdapterError.invalid }
            let baseline = try JSONEncoder().encode(states).base64EncodedString()
            var rows: [SyncChange] = [.upsert("inbox", .int(unread))]
            if let plan { rows += try await statistics(plan,inbox:inbox) }
            return .page(rows, next: nil, baseline: baseline)
        } project: { rows in
            guard let count = rows["inbox"]?.intValue else { throw ComponentAdapterError.invalid }
            return .object(["status":.string("ok"), "unread":.int(count),
                            "updated":.string(ISO8601DateFormatter().string(from:.now))])
        }
    }
}
