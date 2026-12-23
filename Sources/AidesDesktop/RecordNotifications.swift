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

    private var center: UNUserNotificationCenter? {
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
        await MainActor.run {
            NSApp.activate(ignoringOtherApps:true)
            NotificationCenter.default.post(name:Self.selected,object:identifier)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner,.sound]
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

    func run(_ workspace:Workspace) async {
        guard !workspace.isPreview, workspace.isConnected, let id = workspace.currentWorkspaceID,
              let device = workspace.deviceID else { return }
        let client = ComponentClient(workspace:workspace,area:nil)
        let prefix = "record.\(id).\(device)."
        let center = center
        var session: RecordNotificationSession?
        var requested = false
        while !Task.isCancelled && workspace.currentWorkspaceID == id && workspace.deviceID == device {
            do {
                if session == nil {
                    let supports = try await client.request("revision").flag("remoteNotifications")
                    session = RecordNotificationSession(workspace:id,client:client,remote:supports)
                }
                guard let session else { return }
                let revision = workspace.state.revision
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
                if !response.flag("subscribed") {
                    guard session.remote else { return }
                    // A different device can now subscribe this Mac. Reuse the
                    // workspace revision stream instead of polling an idle server.
                    while !Task.isCancelled && workspace.state.revision == revision &&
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
