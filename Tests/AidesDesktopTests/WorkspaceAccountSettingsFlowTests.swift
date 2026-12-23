import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountSettingsFlowTests {
    @Test func installationSelectorHasNoImplicitFallbackAndUsesAccountAndInstallation() throws {
        let installation = UUID(), account = UUID(), workspace = UUID()
        func row(_ package: UUID, _ status: AccountConnectionStatus) -> AccountConnectionSummary {
            .init(id: UUID(), installation: package, component: "Mail", entry: "inbox", declaration: "inbox",
                  method: "oauth", name: "School", scopes: ["mail"], owner: nil, paused: false, status: status, bindings: [])
        }
        let a = row(installation, .active), b = row(installation, .reauthorizationRequired)
        let archived = row(installation, .disconnected), fork = row(UUID(), .active)
        let identity = WorkspaceAccountSummary(id: account, provider: "Microsoft", name: "Demo", paused: false,
                                                category: nil, expectedExpiry: nil, reminderEnabled: false,
                                                connections: [a,b,archived,fork])
        let directory = WorkspaceAccountDirectory(workspaceID: workspace, revision: 9, accounts: [identity])
        func request(_ target: AccountRetirementRequest.Target, remove: Bool = false) -> AccountRetirementRequest {
            .init(directory: directory, account: identity, target: target, remove: remove)
        }
        let same = request(.installation(installation))
        #expect(same.choices == [a, b])
        #expect(same.scope(selection: []) == nil)
        #expect(same.scope(selection: [a.id, fork.id]) == nil)
        #expect(same.scope(selection: [archived.id]) == nil)
        #expect(same.scope(selection: [b.id])?.connections == [b.id])
        #expect(same.scope(selection: [b.id,a.id])?.connections == [a.id,b.id])
        #expect(request(.installation(installation), remove: true).scope(selection: [a.id]) == nil)
        #expect(request(.connection(UUID())).scope(selection: []) == nil)
        let all = try #require(request(.all, remove: true).scope(selection: []))
        #expect(all.connections == nil && all.account == account && all.workspace == workspace && all.revision == 9)
    }

    @Test func additionOnlyOffersValidInstalledConnectorsWithDeclaredConnections() {
        let entry = ComponentJSON.object(["id": .string("inbox"), "name": .string("Mail")])
        let id = UUID().uuidString
        let valid = ComponentJSON.object(["id": .string(id), "manifest": .object([
            "connectors": .array([entry]), "widgets": .array([entry])]),
            "connectors": .object(["inbox": .object(["connections": .array([entry])])])])
        let choices = AccountConnectTarget.targets([valid, valid.updating("invalid", .bool(true)),
            valid.updating("incompatible", .bool(true)), valid.updating("connectors", .object([:]))], revision: 11)
        #expect(choices.count == 1)
        #expect(choices.first?.item == valid && choices.first?.entry == entry && choices.first?.revision == 11)
    }

    @Test func systemAccountIsAnIndependentSourceAndDoesNotGrantAccountActions() throws {
        let workspace = UUID(), device = UUID(), id = UUID()
        let row = ComponentJSON.object(["device": .string(device.uuidString), "id": .string(id.uuidString),
            "label": .string("Demo calendar"), "profile": .string("apple.calendar"), "actions": .array([.string("read")])])
        let snapshot = try AccountsSnapshot(.object(["workspaceID": .string(workspace.uuidString), "revision": .number(1),
            "accounts": .array([]), "appleSources": .array([row])]), workspace: workspace, revision: 1)
        #expect(snapshot.systemSources.first?.device == device)
        #expect(snapshot.groups(.all).isEmpty)
        #expect(snapshot.account(at: .init(workspace: workspace, destination: .connection(id))) == nil)
    }

    #if DEBUG
    @Test func chineseStatusAndDistinctProviderReceipts() throws {
        let suite = "aides.test.accounts.labels." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: prefs)
        locale.language = .simplifiedChinese
        DesktopLocalization.$shared.withValue(locale) {
            #expect(SettingsPane.accounts.title == "账户")
            #expect(AccountCategory.allCases.map(\.localizedTitle) == ["个人", "教育", "工作", "其他"])
            #expect(AccountConnectionStatus.reauthorizationRequired.managementLabel == "需要重新授权")
            let results: [AccountActionReceipt.Provider] = [.accepted, .unconfirmed, .manual, .unsupported, .notRequested]
            #expect(Set(results.map(\.managementLabel)).count == results.count)
            #expect(AccountActionReceipt.Provider.unconfirmed.managementLabel.contains("尚未确认"))
        }
    }
    #endif
}
