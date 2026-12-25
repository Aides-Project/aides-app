import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AccountCredentialPresentationTests {
    @Test func missingDetailsKeepLegacyLabelsAndCannotMaskPauseOrDisconnection() throws {
        let id = UUID()
        let legacy = AccountAccessIssue(id:id, workspace:UUID(), connection:UUID(), label:"Test", status:.reauthorizationRequired)
        let data = try JSONEncoder().encode(legacy)
        #expect(!String(decoding:data, as:UTF8.self).contains("credentialIssue"))
        #expect(try JSONDecoder().decode(AccountAccessIssue.self, from:data).reason == legacy.status.managementLabel)
        for status in [AccountConnectionStatus.paused, .disconnected] {
            #expect(status.label(issue:.expired) == status.managementLabel)
        }
        let labels = [nil, AccountCredentialIssue.expired, .notConfigured, .credentialUnavailable].map {
            AccountConnectionStatus.reauthorizationRequired.label(issue:$0)
        }
        #expect(Set(labels).count == labels.count)
    }

    @Test func detailsListAndChatShareTheExpiredGrantWhileRecoveryIsStillPending() {
        let workspace = UUID()
        func row(pending: Bool) -> AccountConnectionSummary {
            .init(id:UUID(), installation:UUID(), component:"Mail", entry:"mail", declaration:"mail",
                  method:"oauth", name:"Work", scopes:[], owner:nil, paused:false,
                  status:pending ? .active : .reauthorizationRequired, bindings:[],
                  pendingRecovery:pending, credentialIssue:pending ? nil : .expired)
        }
        let expired = row(pending:false), pending = row(pending:true)
        let summary = WorkspaceAccountSummary(id:UUID(), provider:"Mail", name:"Demo", paused:false, category:nil,
            expectedExpiry:nil, reminderEnabled:false, connections:[expired,pending])
        let chat = AccountAccessIssue(id:UUID(), workspace:workspace, connection:expired.id, label:"Mail",
                                      status:.reauthorizationRequired, credentialIssue:.expired)
        let grant = AccountBindingSummary(id:UUID(),area:UUID(),areaName:"Work",enabled:true,
                                          rules:[],name:"Mail",operations:["read"],ruleNames:[])
        #expect(expired.bindingLabel(grant) == L10n.text("Blocked by connection status"))
        #expect(grant.enabled)
        #expect(chat.reason == expired.accessLabel)
        #expect(summary.connectionSummary.contains(chat.reason))
        #expect(summary.connectionSummary.contains(pending.accessLabel))
        #expect(!summary.connectionSummary.contains(AccountConnectionStatus.active.managementLabel))
    }

    @Test(arguments:["paused", "reauthorizationRequired", "disconnected"])
    func nonactiveReviewsCannotPromptForReplacementOrTest(_ status: String) async throws {
        let workspace = UUID()
        let account = ComponentJSON.object(["id":.string(UUID().uuidString), "origin":.string("https://example.org")])
        let client = ComponentClient(area:nil) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                                "connections":.array([account]),"installations":.array([])])
            }
            #expect(payload["action"] == .string("accountStatus"))
            return .object(["status":.string(status),"canRotate":.bool(true)])
        }
        await client.refresh()
        let review = try await client.accountReview(account, workspace:workspace, at:1)
        #expect(review.status.rawValue == status)
        #expect(!review.allowsReplacement && !review.status.message.isEmpty)
        await #expect(throws: ServerError.self) { try await client.testCredential(review) }
    }
}
