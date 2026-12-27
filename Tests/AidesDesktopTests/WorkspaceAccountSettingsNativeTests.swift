#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountSettingsNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ACCOUNTS_EVIDENCE"] != nil))
    func syntheticWorkspaceWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_ACCOUNTS_EVIDENCE"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.test.accounts." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let workspace = Workspace()
        let workspaceID = UUID(), host = UUID(), peer = UUID(), account = UUID(), connection = UUID(), install = UUID()
        workspace.deviceID = peer
        workspace.files.board.host = host
        workspace.files.board.profiles = [.init(host, alias: "Studio", enabled: false), .init(peer, alias: "MacBook", enabled: false)]
        let mail = UUID()
        let entry = ComponentJSON.object(["id": .string("files"), "name": .string("Files")])
        let item = ComponentJSON.object(["id": .string(install.uuidString), "manifest": .object([
            "id": .string("drive"), "name": .string("OneDrive"), "version": .string("1.0.0"), "connectors": .array([entry])]),
            "connectors": .object(["files": .object(["connections": .array([entry])])])])
        let outlook = ComponentJSON.object(["id": .string(mail.uuidString), "manifest": .object([
            "id": .string("outlook"), "name": .string("Outlook"), "version": .string("1.0.0")])])
        let binding = AccountBindingSummary(id: UUID(), area: UUID(), areaName: "School", enabled: true,
            rules: [UUID()], name: "Seminars", operations: ["list", "download"], ruleNames: ["Read course updates"])
        func row(_ name: String, id: UUID, status: AccountConnectionStatus, pending: Bool = false) -> AccountConnectionSummary {
            .init(id: id, installation: name == "OneDrive" ? install : (name == "Outlook" ? mail : UUID()), component: name,
                  entry: name == "Outlook" ? "mail" : "files", declaration: name.lowercased(), method: "oauth",
                  name: "Example", scopes: ["read"], owner: host, paused: false, status: status, bindings: [binding],
                  canReauthorize: true, pendingRecovery: pending,
                  credentialIssue: status == .reauthorizationRequired ? .expired : nil)
        }
        let school = WorkspaceAccountSummary(id: account, provider: "Microsoft", name: "Example University", paused: false,
            category: .education, expectedExpiry: "2027-08-11", reminderEnabled: true,
            connections: [row("OneDrive", id: connection, status: .reauthorizationRequired), row("Outlook", id: UUID(), status: .active, pending: true)])
        let personal = WorkspaceAccountSummary(id: UUID(), provider: "Microsoft", name: "Personal", paused: false,
            category: .personal, expectedExpiry: nil, reminderEnabled: false, connections: [row("Outlook", id: UUID(), status: .active)])
        let other = WorkspaceAccountSummary(id: UUID(), provider: "Google", name: "Family", paused: true,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: [row("Drive", id: UUID(), status: .paused)])
        let directory = WorkspaceAccountDirectory(workspaceID: workspaceID, revision: 7, accounts: [other, school, personal])
        let response = try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(directory))
        let transport: @MainActor (ComponentClient.Payload) async throws -> ComponentJSON = { fields in
            switch fields["action"] {
            case .string("revision"): return .object(["revision": .number(7), "accountDirectory": .number(1)])
            case .string("catalog"):
                return .object(["workspaceID": .string(workspaceID.uuidString), "revision": .number(7), "installations": .array([item, outlook])])
            case .string("accounts"): return response
            case .string("accountReceipts"): return .object(["receipts": .array([])])
            case .string("accountImpact"):
                return .object(["preview": .string(UUID().uuidString), "connections": .number(2), "oauth": .number(2),
                    "manual": .number(0), "resourceSelections": .number(2), "areas": .array([.string("School")]), "components": .array([.string("OneDrive"), .string("Outlook")]),
                    "bindings": .number(2), "plans": .number(2), "drafts": .number(4), "submissions": .number(1),
                    "remoteReferences": .number(0), "checkpoints": .number(5), "reviews": .number(2)])
            default:
                Issue.record("Rendering account management cannot probe the provider or mutate authorizations")
                throw ServerError.invalidResponse
            }
        }
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false, true] {
                local.language = dark ? .simplifiedChinese : .english
                let typography = DesktopTypography(ui: dark ? 20 : 13)
                @MainActor func capture(_ name: String, _ view: some View) async throws {
                    let size = NSSize(width: dark ? 320 : 550, height: dark ? 300 : 522)
                    let theme: DesktopTheme = dark ? .study : .blueprint
                    let palette = theme.palette(dark: dark)
                    let root = view.frame(width: size.width, height: size.height)
                        .background(palette.surface.color)
                        .foregroundStyle(palette.text.color)
                        .defaultAppStorage(preferences)
                        .environment(\.desktopTypography, typography)
                        .environment(\.desktopAccent, DesktopAccent(theme: theme))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .font(typography.uiFont(.body))
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let hosting = NSHostingView(rootView: root)
                    window.contentView = hosting
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(400))
                    hosting.layoutSubtreeIfNeeded()
                    let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                    hosting.cacheDisplay(in: hosting.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: name + (dark ? "-zh-dark.png" : "-en-light.png")))
                }
                let client = ComponentClient(area: nil, transport: transport)
                await client.refresh()
                try await capture("accounts", AccountsPane(workspace: workspace, workspaceID: workspaceID, client: client,
                                                           location: nil, navigate: { _ in }))
                let accountView = ComponentClient(area: nil, transport: transport)
                await accountView.refresh()
                try await capture("account-connections", AccountsPane(workspace: workspace, workspaceID: workspaceID,
                    client: accountView, location: .init(workspace: workspaceID, destination: .account(account)), navigate: { _ in }))
                let detail = ComponentClient(area: nil, transport: transport)
                await detail.refresh()
                try await capture("detail", AccountsPane(workspace: workspace, workspaceID: workspaceID, client: detail,
                    location: .init(workspace: workspaceID, destination: .connection(connection)), navigate: { _ in }))
                try await capture("recovery", AccountRecoverySheet(workspace: workspace,
                    client: ComponentClient(area: nil, transport: transport),
                    target: .init(workspace: workspaceID, account: school.id)))
                try await capture("recovery-paused", AccountRecoverySheet(workspace: workspace,
                    client: ComponentClient(area: nil, transport: transport),
                    target: .init(workspace: workspaceID, account: other.id)))
                await client.refresh()
                let draft = AccountMetadataDraft(school, workspace: workspaceID, revision: 7)
                let editor = AccountMetadataEditor(client: client, initial: draft, currentWorkspace: { workspaceID }, completion: {})
                try await capture("metadata", editor)
                let accountForm = Form {
                    CloudflareAccountForm(replacing: nil, recovery: false, offered: [], availability: nil,
                        draft: .constant(.init(name: "Example", declaration: "cloudflare")),
                        secret: .constant("synthetic-test-value"))
                }.formStyle(.desktopSettings)
                try await capture("credential", accountForm)
                let smtp = Form {
                    ComponentMailForm(profile: .smtp, replacing: nil,
                        draft: .constant(.init(name: "Demo", subject: "example@example.org",
                                               mailServer: .init(host: "smtp.example.org", port: "465"))),
                        secret: .constant(""), offered: [])
                }.formStyle(.desktopSettings)
                try await capture("outgoing", smtp)
                let request = AccountRetirementRequest(directory: directory, account: school, target: .all, remove: true)
                try await capture("remove", AccountReviewSheet(request: request, client: client, completion: { _ in }))
                let source = ComponentJSON.object(["id": .string(UUID().uuidString), "device": .string(host.uuidString),
                    "profile": .string("apple.calendar"), "actions": .array([.string("read")]), "label": .string("Demo calendar")])
                let payload = response.updating("accounts", .array([])).updating("appleSources", .array([source]))
                let values = try AccountsSnapshot(payload, workspace: workspaceID, revision: 7)
                let system = Form {
                    AccountsIndex(workspace: workspace, snapshot: values, items: [item],
                                  filter: .constant(.all), select: { _ in })
                }.formStyle(.desktopSettings).buttonStyle(.desktopFlat)
                try await capture("system", system)
                // The initiating pane knows the exact reviewed targets. A
                // different client receives a redacted receipt only.
                let disconnect = AccountRetirementRequest(directory: directory, account: school,
                                                         target: .all, remove: false)
                let receipt = AccountActionReceipt(id: UUID(), local: .disconnected, cleanupPending: true,
                    results: school.connections.map { .init(connection: $0.id, provider: .unconfirmed) })
                var titles = AccountReceiptTitles()
                titles.record(receipt, reviewed: disconnect)
                titles.dismiss(receipt)
                let reviewed = titles.labels(receipt, workspace: workspaceID)
                #expect(reviewed.connections.count == school.connections.count)
                #expect(reviewed.account?.contains(school.name) == true)
                @MainActor func report(_ receipt: AccountActionReceipt, labels: AccountReceiptLabels) -> some View {
                    Form {
                        Section {
                            AccountReceiptView(receipt: receipt, labels: labels, retry: {})
                        } header: { DesktopSectionHeader(L10n.text("Disconnects and removals")) }
                    }.formStyle(.desktopSettings).buttonStyle(.desktopFlat)
                }
                try await capture("receipt", report(receipt, labels: reviewed))
                let unknown = AccountActionReceipt(id: UUID(), local: .disconnected, cleanupPending: true,
                    results: [.init(connection: connection, provider: .unconfirmed), .init(connection: UUID(), provider: .manual)])
                let unverified = titles.labels(unknown, workspace: workspaceID)
                #expect(unverified.isEmpty)
                try await capture("receipt-unknown", report(unknown, labels: unverified))
            }
        }
    }
}
#endif
