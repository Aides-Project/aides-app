import AidesCore
import Foundation

/// The receiver never needs an account label, credentials, connector grants
/// or a device identifier in a notification. Resolve taps against live state.
@MainActor
struct AccountReminderSession {
    nonisolated static let prefix = "account-expiry."
    let workspace: UUID
    let client: ComponentClient

    struct Poll: Decodable {
        struct Item: Decodable {
            let account: UUID
            let event: String
            let claimed: Bool
        }
        let workspaceID: UUID
        let revision: Int
        let subscribed: Bool
        let items: [Item]

        var active: Set<String> {
            Set(items.map { AccountReminderSession.prefix + $0.event })
        }
    }

    func poll() async throws -> Poll {
        let response = try await client.request("accountReminders", [
            "workspaceID": .string(workspace.uuidString), "timeZone": .string(TimeZone.current.identifier)
        ])
        let result = try JSONDecoder().decode(Poll.self, from: JSONEncoder().encode(response))
        guard result.workspaceID == workspace, result.revision >= 0,
              Set(result.items.map(\.event)).count == result.items.count,
              Set(result.items.map(\.account)).count == result.items.count,
              result.items.allSatisfy({ $0.event.wholeMatch(of: /[0-9a-f]{64}/) != nil })
        else { throw ServerError.invalidResponse }
        return result
    }

    func claim(_ item: Poll.Item, in poll: Poll, permission: String) async throws -> Bool {
        guard permission == "authorized", !item.claimed, poll.workspaceID == workspace,
              poll.items.contains(where: { $0.account == item.account && $0.event == item.event && !$0.claimed })
        else { return false }
        let response = try await client.request("claimAccountReminder", [
            "workspaceID": .string(workspace.uuidString), "timeZone": .string(TimeZone.current.identifier),
            "revision": .number(Double(poll.revision)), "event": .string(item.event), "permission": .string(permission)
        ])
        return response.flag("confirmed") && response["event"] == .string(item.event)
    }

    func resolve(_ identifier: String) async throws -> UUID? {
        guard identifier.hasPrefix(Self.prefix) else { return nil }
        let result = try await poll()
        return result.items.first { $0.claimed && Self.prefix + $0.event == identifier }?.account
    }
}
