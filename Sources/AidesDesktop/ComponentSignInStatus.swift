import Foundation

extension ComponentAccountAccess.Failure {
    /// Never echo a response body or an underlying URL into the form.
    static func message(_ error: Error, browser: Bool) -> String {
        switch error {
        case let refusal as MastodonSignIn.Failure:
            refusal.message
        case let refusal as ExternalServiceState:
            refusal.message
        case ServerError.response(429,_):
            ExternalServiceState.rateLimited.message
        case XeroSignIn.Failure.unavailable:
            ccText("Could not open secure Xero sign-in. Retry from account settings on this Mac.",
                   "无法打开 Xero 安全登录。请在本机账户设置中重试。")
        case XeroSignIn.Failure.cancelled:
            ccText("Xero sign-in was cancelled. Sign in again to continue.",
                   "已取消 Xero 登录。如需继续，请重新登录。")
        case XeroSignIn.Failure.invalidReturn:
            ccText("Could not verify the Xero reply. Start a new sign-in and keep the callback link private.",
                   "无法核验 Xero 回复。请重新发起登录，切勿分享回调链接。")
        case TraktSignIn.Failure.unavailable:
            L10n.text("This Mac could not start secure Trakt sign-in. Update Aides and retry from the account settings on this Mac.")
        case TraktSignIn.Failure.cancelled:
            L10n.text("Trakt sign-in was cancelled. Choose Sign in to start again.")
        case TraktSignIn.Failure.invalidReturn:
            L10n.text("Aides could not verify the Trakt reply. Start a new sign-in on this Mac. Never copy or share the callback link.")
        case Self.upgrade:
            L10n.text("Update Aides on the workspace host to connect this account from here.")
        case Self.offline:
            L10n.text("Reconnect to the workspace before managing this account.")
        case Self.expired, OAuthLoopbackReceiver.Failure.timedOut, ServerError.response(401,_),
             ServerError.response(403,_), ServerError.response(409,_), is CancellationError:
            L10n.text("This authorization expired or changed. Reload the account and try again.")
        case Self.invalidService, OAuthLoopbackReceiver.Failure.invalidRequest:
            L10n.text("The sign-in service could not be verified. Reload the component before signing in.")
        case OAuthLoopbackReceiver.Failure.airtablePortUnavailable:
            L10n.text("Airtable sign-in requires local port 43827. If another sign-in is in progress, finish or cancel it and try again.")
        case OAuthLoopbackReceiver.Failure.unavailable:
            L10n.text("Aides could not receive a browser response on this Mac. Try signing in again.")
        case Self.browser:
            L10n.text("The browser could not open on this Mac. Check your default browser and try again.")
        case Self.unknownResult:
            L10n.text("The host did not confirm sign-in. Check workspace accounts before trying again.")
        case is URLError:
            L10n.text("Could not reach the workspace host. Check your connection and try again.")
        default:
            browser ? L10n.text("Sign-in failed or expired. Check the account and permissions, then try again.")
                : L10n.text("The host could not save this credential. Check the account and permissions, then try again.")
        }
    }

    static func unavailable(standard: Bool, status: String?) -> String {
        guard standard else {
            if status == "untrustedComponent" {
                return L10n.text("Install the official component before signing in to this service.")
            }
            if status == "available" {
                return message(Self.invalidService, browser: true)
            }
            return (status.flatMap(ExternalServiceState.resolve) ?? .notConfigured).message
        }
        switch status {
        case "unregistered": return L10n.text("No sign-in service is registered for this installation.")
        case "offline": return L10n.text("The host is offline and has no valid service list. Reconnect and check for updates.")
        case "disabled": return L10n.text("This sign-in service is disabled.")
        case "withdrawn": return L10n.text("This sign-in service was withdrawn. Check for component updates.")
        case "incompatible": return L10n.text("Update Aides on the workspace host to use this sign-in service.")
        case "expired": return L10n.text("The trusted service list expired. Check for updates before signing in.")
        case "invalid": return L10n.text("The host could not verify the service list. Check for updates before signing in.")
        case "missing": return L10n.text("The host has no trusted service list yet. Check for updates before signing in.")
        default: return L10n.text("This installation has no active sign-in service. Check for component updates.")
        }
    }
}

extension ComponentAccountAccess {
    var refreshNotice: String? {
        switch refreshStatus {
        case "offline":
            L10n.text("The host could not refresh the service list. The last verified list is still valid.")
        case "rejected":
            L10n.text("The host rejected a service update. The last verified list is still valid.")
        default: nil
        }
    }
}
