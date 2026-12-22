import AidesCore
import AppKit
import SwiftUI
import UserNotifications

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

    func run(_ workspace:Workspace) async {
        guard !workspace.isPreview, workspace.isConnected, let id = workspace.currentWorkspaceID,
              let device = workspace.deviceID else { return }
        let client = ComponentClient(workspace:workspace,area:nil)
        let prefix = "record.\(id).\(device)."
        let center = center
        while !Task.isCancelled && workspace.currentWorkspaceID == id && workspace.deviceID == device {
            do {
                let response = try await client.request("notices",["workspace":.string(id.uuidString)])
                let active = Set(response.strings("active").map { prefix + $0 })
                if let center {
                    let old = await center.deliveredNotifications().map(\.request.identifier).filter {
                        $0.hasPrefix("record.") && !active.contains($0)
                    }
                    center.removeDeliveredNotifications(withIdentifiers:old)
                }
                for item in response.items("items") {
                    try Task.checkCancellation()
                    let event = item.text("event")
                    var status = "denied"
                    if let center, await center.notificationSettings().authorizationStatus == .authorized,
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
                if !response.flag("subscribed") { return }
            } catch is CancellationError { return }
            catch { if !workspace.isConnected { return } }
            try? await Task.sleep(for:.seconds(15))
        }
    }
}
