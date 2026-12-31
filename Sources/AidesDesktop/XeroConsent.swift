import AidesCore
import Foundation

enum XeroConsent {
    static var unavailable: String {
        L10n.text("Xero sign-in requires an approved application and a verified HTTPS link on this Mac. Once approved, update Aides here and on the workspace host, then reload account options.")
    }

    static var purpose: String {
        L10n.text("The workspace host verifies your Xero identity and keeps the sign-in active. Select connected organisations separately in each Area. Reports are optional. Accounting data stays in the native view and is never sent to a model.")
    }

    static var revocation: String {
        L10n.text("Revoking Xero access disconnects every organisation this user linked to Aides, including those used in other workspaces. To stop using just one organisation in this Area, remove it from the Xero source in Area Settings.")
    }

    static func permission(_ scope: String) -> String? {
        switch scope {
        case "invoices.read": L10n.text("Read invoices and bills (required)")
        case "reports.read": L10n.text("Read profit and loss reports (optional)")
        default: nil
        }
    }
}
