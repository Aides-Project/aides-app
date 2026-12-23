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
