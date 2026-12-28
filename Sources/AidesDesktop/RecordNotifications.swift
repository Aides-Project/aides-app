import AidesCore
import AppKit
import SwiftUI
import UserNotifications

/// Only the receiving Mac interacts with macOS. On older servers do not send
/// probes they could mistake for a claim of another pending reminder.
@MainActor
struct RecordNotificationSession {
    let workspace: UUID
    let client: ComponentClient
    let remote: Bool

    func poll(_ permission: String) async throws -> ComponentJSON {
        var payload: ComponentClient.Payload = ["workspace":.string(workspace.uuidString)]
        if remote { payload["permission"] = .string(permission) }
        let result = try await client.request("notices",payload)
        if remote && result.flag("permissionChanged") {
            // Permission telemetry must not lose an already claimed notice.
            _ = try? await client.request("noticePermission",payload)
        }
        return result
    }

    func canDeliver(_ event: String) async throws -> Bool {
        guard remote else { return true }
        let response = try await client.request("notices",["workspace":.string(workspace.uuidString),
            "permission":.string("authorized"),"confirm":.string(event)])
        return response.flag("confirmed")
    }
}

@MainActor
final class RecordNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = RecordNotifications()
    static let enabled = Notification.Name("AidesRecordNotificationsEnabled")
    static let selected = Notification.Name("AidesRecordNotificationSelected")

    var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return center
    }

    func authorize() async {
        _ = try? await center?.requestAuthorization(options:[.alert,.sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        if await receiveHomeResponse(identifier, action: response.actionIdentifier) { return }
        if identifier.hasPrefix(AccountReminderSession.prefix) {
            await MainActor.run { NSApp.activate(ignoringOtherApps: true) }
            await openAccountReminder(identifier)
            return
        }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps:true)
            NotificationCenter.default.post(name:Self.selected,object:identifier)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let identifier = notification.request.identifier
        if identifier.hasPrefix(HomeAgentNotices.prefix) {
            return await MainActor.run {
                self.activeWorkspace?.home.canPresent(identifier) == true ? [.banner] : []
            }
        }
        return [.banner,.sound]
    }

    private func permission(_ center: UNUserNotificationCenter?) async -> String {
        guard let center else { return "unavailable" }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .notDetermined: return "notDetermined"
        default: return "unavailable"
        }
    }

    func localPermission() async -> String { await permission(center) }

    private weak var activeWorkspace: Workspace?

    private var homeTaps = HomeAgentTapQueue()
    private var homeLease: WorkspaceRouteLease?
    private let activateHome: @MainActor () -> Void

    init(activateHome: @escaping @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }) {
        self.activateHome = activateHome
    }

    func homeConnected(_ workspace: Workspace) {
        let current = WorkspaceRouteLease(workspace)
        if let homeLease, homeLease != current || activeWorkspace !== workspace {
            homeTaps = HomeAgentTapQueue()
        }
        homeLease = current
        activeWorkspace = workspace
        if homeTaps.attach(workspace.home) { activateHome() }
    }

    /// The system delegate supplies only these two strings. During a
    /// transient subscription outage keep an opaque tap for the same lease.
    /// Reconnection still requires the host to confirm the exact version.
    func receiveHomeResponse(_ identifier: String, action: String) -> Bool {
        guard identifier.hasPrefix(HomeAgentNotices.prefix) else { return false }
        guard action == UNNotificationDefaultActionIdentifier else { return true }
        let restoring = homeLease == nil && activeWorkspace?.finishedInitialRestore != true
        let interrupted = activeWorkspace.map {
            $0.isConnected && !$0.hasPendingTransition && $0.connectionError != nil &&
                $0.currentWorkspaceID != nil && $0.deviceID != nil && homeLease == WorkspaceRouteLease($0)
        } ?? false
        if homeTaps.receive(identifier, home: activeWorkspace?.home, restoring: restoring || interrupted) {
            activateHome()
        }
        return true
    }

    private func openAccountReminder(_ identifier: String) async {
        guard let workspace = activeWorkspace, workspace.isConnected, !workspace.isPreview,
              let id = workspace.currentWorkspaceID, let device = workspace.deviceID else { return }
        let session = AccountReminderSession(workspace: id, client: ComponentClient(workspace: workspace, area: nil))
        guard let account = try? await session.resolve(identifier), !Task.isCancelled, workspace.isConnected,
              workspace.currentWorkspaceID == id, workspace.deviceID == device else { return }
        NotificationCenter.default.post(name: Notification.Name("Aides.OpenAccount"), object: nil,
            userInfo: ["workspaceID": id, "accountID": account])
    }

    /// Reuse the record notification task and its revision wake-up. Only
    /// immediate notifications are posted, so an obsolete date cannot fire
    /// offline or outlive a disconnection as a scheduled system request.
    private func accountAlerts(_ session: AccountReminderSession, workspace: Workspace, device: UUID,
                               center: UNUserNotificationCenter, access: String) async throws -> Bool {
        func current() -> Bool {
            !Task.isCancelled && workspace.isConnected && workspace.currentWorkspaceID == session.workspace &&
                workspace.deviceID == device && !workspace.hasPendingTransition && workspace.connectionError == nil
        }
        let response = try await session.poll()
        let active = access == "authorized" ? response.active : []
        let stale = await center.deliveredNotifications().map(\.request.identifier).filter {
            $0.hasPrefix(AccountReminderSession.prefix) && !active.contains($0)
        }
        guard current() else { throw CancellationError() }
        center.removeDeliveredNotifications(withIdentifiers: stale)
        guard access == "authorized" else { return response.subscribed }
        for item in response.items where !item.claimed {
            guard current() else { throw CancellationError() }
            let granted = await permission(center)
            guard try await session.claim(item, in: response, permission: granted), current() else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Aides"
            content.body = L10n.text("An account is nearing its estimated expiry. Review it in Settings → Accounts.")
            content.sound = .default
            try await center.add(UNNotificationRequest(identifier: AccountReminderSession.prefix + item.event,
                                                       content: content, trigger: nil))
        }
        return response.subscribed
    }

    func run(_ workspace:Workspace) async {
        activeWorkspace = workspace
        guard !workspace.isPreview, workspace.isConnected, let id = workspace.currentWorkspaceID,
              let device = workspace.deviceID else { return }
        let client = ComponentClient(workspace:workspace,area:nil)
        let prefix = "record.\(id).\(device)."
        let center = center
        var session: RecordNotificationSession?
        var accounts: AccountReminderSession?
        var requested = false
        while !Task.isCancelled && workspace.currentWorkspaceID == id && workspace.deviceID == device {
            do {
                if session == nil {
                    let features = try await client.request("revision")
                    let supports = features.flag("remoteNotifications")
                    if features["accountReminders"]?.intValue == 1 {
                        accounts = AccountReminderSession(workspace: id, client: client)
                    }
                    session = RecordNotificationSession(workspace:id,client:client,remote:supports)
                }
                guard let session else { return }
                let revision = workspace.state.revision
                let zone = TimeZone.current
                let access = await permission(center)
                let response = try await session.poll(access)
                try Task.checkCancellation()
                guard workspace.currentWorkspaceID == id, workspace.deviceID == device, workspace.isConnected else { return }
                let active = Set(response.strings("active").map { prefix + $0 })
                if let center {
                    let old = await center.deliveredNotifications().map(\.request.identifier).filter {
                        $0.hasPrefix("record.") && !active.contains($0)
                    }
                    center.removeDeliveredNotifications(withIdentifiers:old)
                }
                if session.remote, response.flag("subscribed"), access == "notDetermined", !requested {
                    requested = true
                    await authorize()
                    continue
                }
                for item in response.items("items") {
                    try Task.checkCancellation()
                    let event = item.text("event")
                    var status = "denied"
                    if let center, await permission(center) == "authorized",
                       try await session.canDeliver(event), !Task.isCancelled, workspace.isConnected,
                       workspace.currentWorkspaceID == id, workspace.deviceID == device {
                        let content = UNMutableNotificationContent()
                        content.title = "Aides"
                        content.body = item.text("title").isEmpty ? L10n.text("A scheduled record is due.") : item.text("title")
                        content.sound = .default
                        do {
                            try await center.add(UNNotificationRequest(identifier:prefix+event,content:content,trigger:nil))
                            status = "delivered"
                        } catch { status = "failed" }
                    }
                    _ = try await client.request("noticeReceipt",["workspace":.string(id.uuidString),
                        "event":.string(event),"status":.string(status)])
                }
                var checkExpiry = false
                if let accounts, let center {
                    checkExpiry = try await accountAlerts(accounts, workspace: workspace, device: device,
                                                         center: center, access: access)
                }
                if !response.flag("subscribed") {
                    guard session.remote else { return }
                    // A different device can now subscribe this Mac. Reuse the
                    // workspace revision stream instead of polling an idle server.
                    let nextCheck = Date.now.addingTimeInterval(60)
                    while (!checkExpiry || Date.now < nextCheck) && !Task.isCancelled && zone == TimeZone.current &&
                          workspace.state.revision == revision &&
                          workspace.currentWorkspaceID == id && workspace.deviceID == device && workspace.isConnected {
                        try await Task.sleep(for:.seconds(3))
                    }
                    continue
                }
            } catch is CancellationError { return }
            catch { if !workspace.isConnected { return } }
            try? await Task.sleep(for:.seconds(15))
        }
    }
}
