import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AccountMetadataDesktopTests {
    @MainActor private final class Receiver {
        var workspace: UUID
        var removed = false
        init(_ workspace: UUID) { self.workspace = workspace }
    }

    let workspace = UUID()
    let account = UUID()

    @Test func draftKeepsOriginalWorkspaceAndClearsOptionalFields() async throws {
        let summary = WorkspaceAccountSummary(id: account, provider: "Example", name: "School", paused: false,
            category: .education, expectedExpiry: "2026-12-24", reminderEnabled: true, connections: [])
        var commands = [ComponentClient.Payload]()
        let receiver = Receiver(workspace)
        let client = ComponentClient(area: nil) { fields in
            if fields["action"] == .string("catalog") {
                return .object(["workspaceID": .string(receiver.workspace.uuidString), "revision": .number(3), "installations": .array([])])
            }
            commands.append(fields)
            return .object(["revision": .number(4)])
        }
        await client.refresh()
        #expect(client.revision == 3)
        var draft = AccountMetadataDraft(summary, workspace: workspace, revision: 3)
        draft.name = " University of Sydney "
        draft.category = nil
        draft.reminderEnabled = false
        draft.expectedExpiry = nil
        try await draft.save(client)
        #expect(commands.count == 1)
        #expect(commands[0] == ["action": .string("accountMetadata"), "workspaceID": .string(workspace.uuidString),
            "account": .string(account.uuidString), "revision": .number(3), "name": .string("University of Sydney"),
            "category": .null, "expectedExpiry": .null, "reminderEnabled": .bool(false)])
        draft.expectedExpiry = "2026-02-29"
        await #expect(throws: ServerError.self) { try await draft.save(client) }
        draft.expectedExpiry = "2028-02-29"
        draft.category = .work
        receiver.workspace = UUID()
        await client.refresh(force: true)
        await #expect(throws: ServerError.self) { try await draft.save(client) }
        #expect(commands.count == 1)
    }

    @Test func deniedPermissionNeverClaimsAndTapsRevalidateLiveMembership() async throws {
        let event = String(repeating: "a", count: 64)
        let receiver = Receiver(workspace)
        var claimed = false
        var claims = 0
        let client = ComponentClient(area: nil) { request in
            #expect(request["workspaceID"] == .string(self.workspace.uuidString))
            #expect(request["device"] == nil && request["target"] == nil && request["account"] == nil)
            #expect(request["timeZone"] == .string(TimeZone.current.identifier))
            if request["action"] == .string("claimAccountReminder") {
                #expect(request["revision"] == .number(3) && request["permission"] == .string("authorized"))
                claims += 1
                claimed = true
                return .object(["event": .string(event), "confirmed": .bool(true)])
            }
            let item = ComponentJSON.object(["account": .string(self.account.uuidString), "event": .string(event),
                                             "claimed": .bool(claimed)])
            return .object(["workspaceID": .string(self.workspace.uuidString), "revision": .number(3),
                            "subscribed": .bool(!receiver.removed), "items": .array(receiver.removed ? [] : [item])])
        }
        let session = AccountReminderSession(workspace: workspace, client: client)
        let poll = try await session.poll()
        let item = try #require(poll.items.first)
        let identifier = AccountReminderSession.prefix + event
        #expect(poll.active == [identifier])
        for state in ["denied", "notDetermined", "unavailable"] {
            #expect(try await !session.claim(item, in: poll, permission: state))
        }
        #expect(claims == 0)
        #expect(try await session.resolve(identifier) == nil)
        #expect(try await session.claim(item, in: poll, permission: "authorized"))
        #expect(try await session.resolve(identifier) == account)
        let after = try await session.poll()
        let received = try #require(after.items.first)
        #expect(try await !session.claim(received, in: after, permission: "authorized"))
        #expect(claims == 1)
        receiver.removed = true
        #expect(try await session.resolve(identifier) == nil)
        #expect(try await session.poll().active.isEmpty)
        let elsewhere = AccountReminderSession(workspace: UUID(), client: ComponentClient(area: nil) { _ in
            .object(["workspaceID": .string(self.workspace.uuidString), "revision": .number(3),
                     "subscribed": .bool(false), "items": .array([])])
        })
        await #expect(throws: ServerError.self) { try await elsewhere.poll() }
    }

    @Test func localizedControls() {
        for key in ["Edit account details…", "Clear estimated date", "Estimated expiry", "Remind me 7 days in advance",
                    "The estimated date has passed. Check your access with the provider."] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension AccountMetadataDesktopTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ACCOUNT_DATES_EVIDENCE"] != nil))
    func nativeMetadataForm() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_ACCOUNT_DATES_EVIDENCE"])
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.account-dates." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let summary = WorkspaceAccountSummary(id: account, provider: "Example", name: "University of Sydney", paused: false,
            category: .education, expectedExpiry: "2027-07-01", reminderEnabled: true, connections: [])
        let client = ComponentClient(area: nil) { fields in
            guard fields["action"] == .string("catalog") else { throw ServerError.invalidResponse }
            return .object(["workspaceID": .string(self.workspace.uuidString), "revision": .number(3), "installations": .array([])])
        }
        await client.refresh()
        #expect(client.revision == 3)
        let draft = AccountMetadataDraft(summary, workspace: workspace, revision: 3)
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false, true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui: dark ? 19 : 15)
                let rect = NSRect(x: 0, y: 0, width: dark ? 380 : 480, height: 540)
                let root = AccountMetadataEditor(client: client, initial: draft,
                    currentWorkspace: { self.workspace }, completion: {})
                    .frame(width: rect.width, height: rect.height)
                    .background(DesktopSurface.content(in: dark ? .dark : .light))
                    .buttonStyle(.desktopFlat)
                    .environment(\.locale, L10n.locale)
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .font(type.uiFont(.body))
                let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let view = NSHostingView(rootView: root)
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(250))
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: output.appending(path: dark ? "U08-zh-dark.png" : "U08-en-light.png"))
            }
        }
    }
}
#endif
