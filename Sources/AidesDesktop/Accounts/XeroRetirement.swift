import AidesCore
import SwiftUI

extension AccountImpact {
    struct XeroGrant: Decodable {
        let connection: UUID
        let entry, name: String
    }

    func validateXero(_ scope: AccountActionScope) throws {
        guard let grants = xero else {
            guard xeroCanRevokeAll == nil else { throw ServerError.invalidResponse }
            return
        }
        let ids = Set(grants.map(\.connection))
        guard xeroCanRevokeAll != nil, !grants.isEmpty, grants.count <= oauth, grants.count <= connections,
              ids.count == grants.count, ids.isDisjoint(with: (nextcloud ?? []).map(\.connection)),
              grants.allSatisfy({ $0.entry == "xero" && !$0.name.trimmed.isEmpty }),
              scope.connections.map({ ids.isSubset(of: $0) }) ?? true
        else { throw ServerError.invalidResponse }
    }

    /// The preview can contain only currently connected members of the
    /// reviewed account. Disconnected recovery rows have no live grant.
    func matchesXero(_ selected: [AccountConnectionSummary], connections: [ComponentJSON]) -> Bool {
        let expected = selected.filter { row in
            row.entry == "xero" && connections.contains { $0.fieldID == row.id.uuidString }
        }
        let grants = xero ?? []
        return expected.count == grants.count && expected.allSatisfy { row in
            row.method == "oauth" && row.declaration == "xero" &&
                grants.contains { $0.connection == row.id && $0.name == row.name }
        }
    }

    var canRevokeXero: Bool {
        XeroAppLink.isEnabled && xeroCanRevokeAll == true && xero?.isEmpty == false
    }

    func verifyXeroReceipt(_ results: [AccountActionReceipt.Outcome], requested: Bool) throws {
        let reported = results.filter { $0.xero == true }
        guard Set(reported.map(\.connection)) == Set((xero ?? []).map(\.connection)),
              reported.allSatisfy({ row in
                  requested ? [.accepted, .unconfirmed].contains(row.provider) : row.provider == .notRequested
              }) else { throw ServerError.invalidResponse }
    }
}

struct XeroRetirementNotice: View {
    let impact: AccountImpact
    @Binding var confirmedPreview: UUID?

    var body: some View {
        if let grants = impact.xero {
            ForEach(grants, id: \.connection) { grant in
                let duplicate = grants.contains { $0.connection != grant.connection && $0.name == grant.name }
                SettingsDetail("Xero", value: grant.name + (duplicate ? " #" + grant.connection.accountTag : ""))
            }
            Text(XeroConsent.revocation)
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            Toggle(ccText("Also revoke this user’s access to all Xero organisations in this app",
                          "同时撤销此用户在本应用中对全部 Xero 组织的授权"),
                   isOn: Binding(get: { confirmedPreview == impact.preview }, set: { enabled in
                       confirmedPreview = enabled && impact.canRevokeXero ? impact.preview : nil
                   }))
                .toggleStyle(.checkbox).disabled(!impact.canRevokeXero)
                .accessibilityIdentifier("account-revoke-all-xero")
            if !impact.canRevokeXero {
                Text(XeroAppLink.isEnabled ?
                    ccText("Only local access will stop. To revoke Xero access, disconnect this user’s other connections in the workspace first.",
                           "仅断开本地访问。要撤销 Xero 授权，请先断开该用户在工作区中的其他连接。") :
                    ccText("Xero revocation is unavailable in this build. Check connected apps in Xero after disconnecting locally.",
                           "当前版本无法撤销 Xero 授权。请在本地断开后检查 Xero 中的已连接应用。"))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension AccountActionReceipt.Outcome {
    var xeroLabel: String {
        switch provider {
        case .accepted:
            ccText("Xero accepted revocation for all of this user’s organisations in this app.",
                   "Xero 已接受撤销此用户在本应用中全部组织授权的请求。")
        case .notRequested:
            ccText("Local access stopped. No revocation request was sent to Xero.",
                   "本地访问已停止，未向 Xero 发送撤权请求。")
        default:
            ccText("Xero revocation is unconfirmed. Check connected apps in Xero.",
                   "Xero 撤权结果尚未确认。请检查 Xero 中的已连接应用。")
        }
    }
}
