import AidesCore
import CryptoKit
import Foundation
import UserNotifications

/// All system effects are injected. Only a live desktop uses the existing
/// notification delegate. A test peer cannot request a real permission.
@MainActor
struct HomeAgentNotices {
    nonisolated static let prefix = "home-agent."
    let permission: @MainActor () async -> String
    let authorize: @MainActor () async -> Void
    let delivered: @MainActor () async -> Set<String>
    let withdraw: @MainActor (Set<String>) -> Void
    let post: @MainActor (String) async throws -> Void
    var device: HomeAgentDevice? = nil

    static func identifier(workspaceID: UUID, deviceID: UUID, item: HomeAgentItem) -> String {
        let fields = [workspaceID.uuidString, deviceID.uuidString, item.id, item.version]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return prefix + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let disabled = Self(permission: { "unavailable" }, authorize: {}, delivered: { [] },
                               withdraw: { _ in }, post: { _ in throw CancellationError() })

    /// Only the platform boundary is replaceable in the paired transport
    /// fixture. Permission policy, request construction and withdrawal are
    /// shared with the live app.
    struct Center {
        let settings: @MainActor () async -> (UNAuthorizationStatus, UNNotificationSetting)?
        let authorize: @MainActor (UNAuthorizationOptions) async -> Void
        let delivered: @MainActor () async -> Set<String>
        let removePending: @MainActor ([String]) -> Void
        let removeDelivered: @MainActor ([String]) -> Void
        let add: @MainActor (UNNotificationRequest) async throws -> Void
        let device: HomeAgentDevice
    }

    static func platform(_ center: Center) -> Self {
        Self(permission: {
            guard let (status, alerts) = await center.settings() else { return "unavailable" }
            switch status {
            case .authorized: return alerts == .enabled ? "authorized" : "denied"
            case .denied: return "denied"
            case .notDetermined: return "notDetermined"
            default: return "unavailable"
            }
        }, authorize: {
            await center.authorize([.alert])
        }, delivered: center.delivered, withdraw: { identifiers in
            guard !identifiers.isEmpty else { return }
            let ids = Array(identifiers)
            center.removePending(ids)
            center.removeDelivered(ids)
        }, post: { identifier in
            let content = UNMutableNotificationContent()
            content.title = "Aides"
            content.body = L10n.text("There’s a time-sensitive item to review in Home.")
            // Respect Focus, preview and sound preferences. No task details,
            // credentials, target links, or actions enter the notification.
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }, device: center.device)
    }

    static let system = platform(Center(settings: {
        guard let center = RecordNotifications.shared.center else { return nil }
        let settings = await center.notificationSettings()
        return (settings.authorizationStatus, settings.alertSetting)
    }, authorize: { options in
        _ = try? await RecordNotifications.shared.center?.requestAuthorization(options: options)
    }, delivered: {
        guard let center = RecordNotifications.shared.center else { return [] }
        return Set(await center.deliveredNotifications().map(\.request.identifier))
    }, removePending: {
        RecordNotifications.shared.center?.removePendingNotificationRequests(withIdentifiers: $0)
    }, removeDelivered: {
        RecordNotifications.shared.center?.removeDeliveredNotifications(withIdentifiers: $0)
    }, add: { request in
        guard let center = RecordNotifications.shared.center else { throw CancellationError() }
        try await center.add(request)
    }, device: .system))
}


/// At launch macOS can supply a tap before the authenticated workspace
/// exists. Keep only its opaque identifier and transfer it once, on restore.
@MainActor
struct HomeAgentTapQueue {
    private var pending: String?

    mutating func receive(_ identifier: String, home: HomeAgentClient?, restoring: Bool) -> Bool {
        guard identifier.hasPrefix(HomeAgentNotices.prefix) else { return false }
        guard let home, home.supported else {
            pending = restoring ? identifier : nil
            return false
        }
        pending = nil
        home.queueSelection(identifier)
        return true
    }

    mutating func attach(_ home: HomeAgentClient) -> Bool {
        guard let identifier = pending else { return false }
        return receive(identifier, home: home, restoring: false)
    }
}
