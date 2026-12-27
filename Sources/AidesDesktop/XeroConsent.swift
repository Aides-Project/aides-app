import AidesCore
import Foundation

enum XeroConsent {
    static var unavailable: String {
        ccText("Xero sign-in requires an approved application and a verified HTTPS link on this Mac. Once approved, update Aides here and on the workspace host, then reload account options.",
               "Xero 登录需先获应用授权，并在本机验证 HTTPS 链接。获准后请更新本机和工作区主机的 Aides，再重新载入账户选项。")
    }

    static var purpose: String {
        ccText("The workspace host verifies your Xero identity and keeps the sign-in active. Select connected organisations separately in each Area. Reports are optional. Accounting data stays in the native view and is never sent to a model.",
               "工作区主机会核验你的 Xero 身份并维持登录。请在各领域分别选择已连接的组织。报表权限可选。账务数据仅在原生界面显示，不会发送给模型。")
    }

    static var revocation: String {
        ccText("Revoking Xero access disconnects every organisation this user linked to Aides, including those used in other workspaces. To stop using just one organisation in this Area, remove it from the Xero source in Area Settings.",
               "撤销 Xero 授权会断开此用户与 Aides 连接的所有组织，包括其他工作区使用的组织。如只需在此领域停用一个组织，请在领域设置的 Xero 来源中移除该组织。")
    }

    static func permission(_ scope: String) -> String? {
        switch scope {
        case "invoices.read": ccText("Read invoices and bills (required)", "读取应收和应付发票（必需）")
        case "reports.read": ccText("Read profit and loss reports (optional)", "读取损益表（可选）")
        default: nil
        }
    }
}
