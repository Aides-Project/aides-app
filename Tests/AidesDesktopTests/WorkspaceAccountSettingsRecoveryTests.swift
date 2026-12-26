import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountSettingsRecoveryTests {
    let target = AccountRecoveryTarget(workspace: UUID(), account: UUID())
    let installation = UUID()

    private func row(_ status: AccountConnectionStatus = .active, install: UUID? = nil,
                     paused: Bool = false, verified: Bool = true, pending: Bool = false,
                     method: String = "oauth", bindings: [AccountBindingSummary] = []) -> AccountConnectionSummary {
        .init(id: UUID(), installation: install ?? installation, component: "Mail", entry: "inbox",
              declaration: "inbox", method: method, name: "School", scopes: ["read"], owner: UUID(),
              paused: paused, status: status, bindings: bindings, canReauthorize: verified, pendingRecovery: pending)
    }

    private func identity(_ rows: [AccountConnectionSummary], id: UUID? = nil, paused: Bool = false) -> WorkspaceAccountSummary {
        .init(id: id ?? target.account, provider: "Microsoft", name: "University", paused: paused, category: .education,
              expectedExpiry: nil, reminderEnabled: false, connections: rows)
    }

    private func directory(_ accounts: [WorkspaceAccountSummary], revision: Int = 1) throws -> ComponentJSON {
        let value = WorkspaceAccountDirectory(workspaceID: target.workspace, revision: revision, accounts: accounts)
        return try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(value))
    }

    private func catalog(revision: Int = 1) -> ComponentJSON {
        .object(["revision": .number(Double(revision)), "workspaceID": .string(target.workspace.uuidString),
                 "installations": .array([.object(["id": .string(installation.uuidString)])])])
    }

    @Test func directoryDoesNotReauthorizeOrFallBackToNames() async throws {
        let other = identity([row()], id: UUID())
        let expired = row(.reauthorizationRequired), active = row()
        let account = identity([expired, active, row(.disconnected), row(pending: true),
            row(.paused), row(paused: true), row(verified: false), row(method: "token"), row(install: UUID())])
        var results = try [directory([other, account]), directory([other, identity([expired, active], paused: true)]),
                           directory([other])]
        let client = ComponentClient(area: nil) { fields in
            switch fields["action"] {
            case .string("revision"): return .object(["revision": .number(1), "accountDirectory": .number(1)])
            case .string("catalog"): return self.catalog()
            case .string("accounts"): return results.removeFirst()
            default: Issue.record("Opening the overview must only load the directory"); throw ServerError.invalidResponse
            }
        }
        let overview = try #require(try await target.load(using: client))
        #expect(overview.account == account)
        #expect(overview.account.connections.map(overview.availability) == [
            .signIn, .signIn, .signIn, .review, .connectionPaused, .connectionPaused,
            .unverified, .unverified, .missingComponent
        ])
        let paused = try #require(try await target.load(using: client))
        #expect(paused.account.connections.map(paused.availability) == [.accountPaused, .accountPaused])
        let removed = try await target.load(using: client)
        #expect(removed == nil)
    }

    @Test func impactChecksOnlyTheChosenConnectionAndRejectsChangedScope() async throws {
        let selected = row(.reauthorizationRequired), sibling = row(), paused = row(.paused), pending = row(pending: true)
        let account = identity([selected, sibling, paused, pending])
        let counts = ComponentJSON.object(["drafts": .number(1), "remoteReferences": .number(0), "submissions": .number(0),
                                           "checkpoints": .number(1), "reviews": .number(0), "resourceSelections": .number(2)])
        var sent = [ComponentClient.Payload]()
        let client = ComponentClient(area: nil) { fields in
            if fields["action"] == .string("catalog") { return self.catalog() }
            sent.append(fields)
            return sent.count == 1 ? counts : counts.updating("reviews", .number(-1))
        }
        await client.refresh()
        for invalid in [row(), paused, pending] {
            await #expect(throws: ServerError.self) {
                try await client.reauthorizationImpact(workspace: self.target.workspace, revision: 1, account: account, connection: invalid)
            }
        }
        for (workspace, revision) in [(UUID(), 1), (target.workspace, 0)] {
            await #expect(throws: ServerError.self) {
                try await client.reauthorizationImpact(workspace: workspace, revision: revision, account: account, connection: selected)
            }
        }
        #expect(sent.isEmpty)
        let impact = try await client.reauthorizationImpact(workspace: target.workspace, revision: 1,
                                                            account: account, connection: selected)
        #expect(impact == counts)
        #expect(sent == [["action": .string("reauthorizationImpact"), "workspaceID": .string(target.workspace.uuidString),
                          "revision": .number(1), "connection": .string(selected.id.uuidString)]])
        await #expect(throws: ServerError.self) {
            try await client.reauthorizationImpact(workspace: self.target.workspace, revision: 1, account: account, connection: sibling)
        }
    }
}

#if DEBUG
import SwiftUI
import AppKit

private struct RecoveryNavigationProbe: View {
    let workspace: Workspace
    let target: AccountRecoveryTarget
    let client: ComponentClient
    @SwiftUI.State var location: AccountLocation
    let visited: (AccountLocation) -> Void

    var body: some View {
        AccountsPane(workspace: workspace, workspaceID: target.workspace, client: client, location: location) { next in
            guard let next, next.workspace == target.workspace else { Issue.record("Unexpected navigation"); return }
            visited(next)
            location = next
        }
    }
}

extension WorkspaceAccountSettingsRecoveryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ACCOUNTS_EVIDENCE"] != nil), arguments: [false, true])
    func nativeOverviewChecksOneConnectionAndEscapeReturnsToDetails(pending: Bool) async throws {
        let chosen = AccountBindingSummary(id: UUID(), area: UUID(), areaName: "First", enabled: false,
            rules: [], name: "Inbox", operations: ["read"], ruleNames: [])
        let sibling = AccountBindingSummary(id: UUID(), area: UUID(), areaName: "Second", enabled: false,
            rules: [], name: "Inbox", operations: ["read"], ruleNames: [])
        let active = row(), expired = row(.reauthorizationRequired), paused = row(.paused)
        let review = row(pending: true, bindings: [chosen, sibling])
        let selected = pending ? review : expired
        let data = try directory([identity([selected, paused, active, pending ? expired : review])])
        var requests = [ComponentClient.Payload]()
        let client = ComponentClient(area: nil) { fields in
            requests.append(fields)
            switch fields["action"] {
            case .string("revision"): return .object(["revision": .number(1), "accountDirectory": .number(1)])
            case .string("catalog"): return self.catalog()
            case .string("accounts"): return data
            case .string("accountReceipts"): return .object(["receipts": .array([])])
            case .string("reauthorizationImpact"): throw ServerError.invalidResponse
            case .string("recoveryPreview"):
                let rows: [ComponentJSON] = [chosen, sibling].map { binding in
                    .object(["id": .string(binding.id.uuidString), "area": .string(binding.area.uuidString),
                             "reason": .string("available")])
                }
                return .object(["verified": .bool(true), "choices": .array(rows)])
            case .string("restoreBindings"):
                #expect(fields["workspaceID"] == .string(self.target.workspace.uuidString))
                #expect(fields["connection"] == .string(review.id.uuidString))
                #expect(fields["revision"] == .number(1))
                #expect(fields["bindings"] == .array([.string(chosen.id.uuidString)]))
                return .object(["restored": .number(1)])
            default: Issue.record("No browser or credential transaction expected"); throw ServerError.invalidResponse
            }
        }
        // Only enable the accessibility tree for this test process.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let workspace = Workspace(preview: true)
        let suite = "aides.tests.recovery." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        local.language = .english
        try await DesktopLocalization.$shared.withValue(local) {
            let type = DesktopTypography(ui: 14)
            var visits: [AccountLocation] = []
            let root = RecoveryNavigationProbe(workspace: workspace, target: target, client: client,
                location: target.id, visited: { visits.append($0) })
                .frame(width: 598, height: 650).environment(\.desktopTypography, type).font(type.uiFont(.body))
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.alphaValue = 0
            window.contentView = host
            defer { window.close() }
            window.orderBack(nil)
            // Only target this process's transparent window and its own sheet.
            @MainActor func waitFor(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while !condition() && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(30))
                }
                try #require(condition())
                try await Task.sleep(for: .milliseconds(280))
            }
            // Status summaries may wrap differently for each combination of
            // connections. Locate the chosen control, never a screen position.
            @MainActor func press(_ win: NSWindow, _ identifier: String) throws {
                let view = try #require(win.contentView)
                try #require(AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows) == .success)
                _ = view.accessibilityHitTest(win.convertPoint(toScreen:.init(x:20,y:20)))
                var pending: [AnyObject] = [view]
                var seen = Set<ObjectIdentifier>()
                while let item = pending.popLast(), seen.count < 500 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    // Native switches and SwiftUI buttons expose different roles.
                    // A non-actionable wrapper may share a child's identifier.
                    if item.accessibilityIdentifier?() == identifier, item.accessibilityPerformPress?() == true {
                        return
                    }
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                Issue.record("Missing account control \(identifier)")
                throw ServerError.invalidResponse
            }
            host.layoutSubtreeIfNeeded()
            try await waitFor { requests.last?["action"] == .string("accountReceipts") }
            host.layoutSubtreeIfNeeded()
            try press(window, "account-reauthorize")
            try await waitFor { visits.count == 1 && requests.last?["action"] == .string("accounts") }
            #expect(visits == [AccountLocation(workspace: target.workspace, destination: .recover(target.account))])
            #expect(window.attachedSheet == nil)
            host.layoutSubtreeIfNeeded()
            #expect(requests.allSatisfy { $0["connection"] == nil })
            try press(window, (pending ? "account-review-" : "account-reauthorize-") + selected.id.uuidString)
            let action = pending ? "recoveryPreview" : "reauthorizationImpact"
            try await waitFor { requests.last?["action"] == .string(action) }
            #expect(requests.filter { $0["connection"] != nil }.count == 1)
            #expect(requests.last?["connection"] == .string(selected.id.uuidString))
            @MainActor func escape(_ win: NSWindow) throws {
                let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                win.sendEvent(key)
            }
            if pending {
                try escape(try #require(window.attachedSheet))
                try await waitFor { window.attachedSheet == nil && requests.last?["action"] == .string("accounts") }
                #expect(visits.count == 1)
                #expect(!requests.contains { $0["action"] == .string("restoreBindings") })
                try press(window, "account-review-" + selected.id.uuidString)
                try await waitFor { requests.last?["action"] == .string("recoveryPreview") }
                let sheet = try #require(window.attachedSheet)
                // SwiftUI may attach a toggle's identifier to a non-actionable
                // wrapper. Exercise the two native switches in reading order.
                @MainActor func switches(_ parent: NSView) -> [NSSwitch] {
                    parent.subviews.flatMap { view -> [NSSwitch] in
                        if let control = view as? NSSwitch { return [control] }
                        return switches(view)
                    }
                }
                let content = try #require(sheet.contentView)
                content.layoutSubtreeIfNeeded()
                let toggles = switches(content).sorted {
                    $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
                }
                try #require(toggles.count == 2)
                try #require(toggles.allSatisfy { $0.state == .off && $0.isEnabled })
                _ = toggles[0].accessibilityPerformPress()
                try await Task.sleep(for: .milliseconds(100))
                try #require(toggles[0].state == .on && toggles[1].state == .off)
                try press(sheet, "account-restore-selected")
                try await waitFor { window.attachedSheet == nil && requests.last?["action"] == .string("accounts") }
                #expect(requests.filter { $0["action"] == .string("restoreBindings") }.count == 1)
            }
            try escape(window)
            try await waitFor { window.attachedSheet == nil && requests.last?["action"] == .string("accountReceipts") }
            #expect(visits.count == 2 && visits.last == target.id)
            #expect(requests.filter { $0["connection"] != nil }.count == (pending ? 3 : 1))
        }
    }
}
#endif
