import AidesCore
import Foundation

extension ComponentJSON {
    /// Use the server's bounded reason code, never arbitrary strings from a
    /// target application or provider.
    var appleGatewayNotice: String? {
        guard let failure = AppleFailure(rawValue:text("appleFailure")) else { return nil }
        switch failure {
        case .partial: return L10n.text("Partially completed. Check the destination before taking further action.")
        case .unknown: return L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
        case .cancelled: return L10n.text("Cancelled")
        case .timeout: return L10n.text("The operation timed out on the selected Mac.")
        case .locked: return L10n.text("Unlock the selected Mac to continue.")
        case .headless: return L10n.text("Sign in and open Aides on the selected Mac.")
        case .unsupported, .unavailable: return L10n.text("This service is unavailable on the selected Mac.")
        case .offline: return L10n.text("Device unavailable. Check access and reconnect.")
        case .revoked, .unauthorized: return L10n.text("Check access on the selected Mac and select the source again.")
        case .conflict: return L10n.text("Reload before saving.")
        case .invalid: return L10n.text("Operation unavailable.")
        case .busy: return L10n.text("The selected Mac is busy. Try again later.")
        case .tooLarge: return L10n.text("This request exceeds the size limit.")
        }
    }
}

/// A list refresh can discard a submitted row and reset its editor. Keep
/// only a short status and the top-level button to lock, never the output.
struct AppleWriteReceipt {
    enum Status { case submitted, verified, completed }
    let status: Status
    let blockedAction: String?

    init?(_ form: ComponentActionForm, operation: ComponentJSON, confirmed: Bool = false) {
        guard let action = form.actionID, let row = form.submittedRow,
              form.submittedFields == form.fields, form.result != nil || confirmed,
              let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["capability"] == .string("apple"),
              ["create","update","delete"].contains(execution.text("action")) else { return nil }
        blockedAction = row == .null ? action : nil
        if form.result?["status"] == .string("submitted") { status = .submitted }
        else if form.result?["status"] == .string("verified"), form.result?.flag("readBack") == true {
            status = .verified
        } else { status = .completed }
    }

    var message: String {
        switch status {
        case .submitted: L10n.text("Submitted. The change was not read back.")
        case .verified: L10n.text("Verified on the selected Mac.")
        case .completed: L10n.text("Completed")
        }
    }
}
