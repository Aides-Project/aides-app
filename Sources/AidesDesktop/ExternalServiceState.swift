import AidesCore
import Foundation

/// Presentation only. A service status can explain why a capability is missing,
/// but it cannot grant one. Never display an arbitrary response or provider URL.
enum ExternalServiceState: String, CaseIterable, Error {
    case notConfigured, notApproved, signInRequired, expired, insufficientPermissions
    case healthNotLinked, adminConsentRequired, organizationPolicy, noResources, partial, rateLimited
    case unavailable, offline, timedOut, intervention, unknownResult, paused, disconnected, credentialUnavailable

    static func resolve(_ value: String) -> Self? {
        switch value {
        case "unregistered", "missing": .notConfigured
        case "missingReview": .notApproved
        case "reauthorizationRequired", "unauthorized": .signInRequired
        case "restricted", "denied", "forbidden": .insufficientPermissions
        case "timeout": .timedOut
        case "unknown": .unknownResult
        case "confirmationRequired", "actionRequired": .intervention
        default: Self(rawValue: value)
        }
    }

    static func classify(_ error: Error) -> Self? {
        switch error {
        case let state as Self: state
        case ServerError.response(408, _), ServerError.response(504, _): .timedOut
        case ServerError.response(429, _): .rateLimited
        case ServerError.response(403, _): .insufficientPermissions
        case ServerError.response(401, _): .signInRequired
        case let network as URLError:
            switch network.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed: .offline
            case .timedOut: .timedOut
            default: nil
            }
        default: nil
        }
    }

    /// The transport and provider can both fail. Do not echo their error
    /// descriptions, which may contain a URL, callback or response fragments.
    static func operationError(_ error: Error) -> String {
        (classify(error) ?? .unavailable).message
    }

    /// A service response may contain an incomplete but valid set of rows.
    /// A query with no matches is not evidence that the account has no access.
    static func notice(_ result: ComponentJSON) -> Self? {
        switch result.text("status") {
        case "missing", "unregistered", "healthNotLinked", "adminConsentRequired", "organizationPolicy": return nil
        default: return resolve(result.text("status"))
        }
    }

    /// Provider-specific instructions apply only to the refusing flow.
    static func refusal(_ status: ComponentJSON?, profile: ComponentJSON?) -> Self? {
        guard status?.flag("denied") == true, let profile, !profile.flag("standard") else { return nil }
        if profile.fieldID == "googlehealth", profile.text("ecosystem") == "google",
           status?.flag("healthNotLinked") == true { return .healthNotLinked }
        guard ["outlook", "onedrive"].contains(profile.fieldID) ||
                (profile.text("ecosystem") == "microsoft" && ReviewedAccountConsent.family(profile.fieldID) == "microsoft"),
              let reason = status?["entraRefusal"]?.stringValue else { return nil }
        switch reason {
        case "adminConsentRequired": return .adminConsentRequired
        case "organizationPolicy": return .organizationPolicy
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .notConfigured: L10n.text("The workspace host has no sign-in configuration for this service.")
        case .notApproved: L10n.text("New sign-ins are disabled until platform access is approved for this service.")
        case .signInRequired: L10n.text("Sign in again in Settings → Accounts to restore access.")
        case .expired: L10n.text("This credential has expired.")
        case .insufficientPermissions: L10n.text("This connection lacks the required permission. Review access in Settings → Accounts.")
        case .healthNotLinked: ccText("Set up a Google Health profile in the mobile app, then reconnect with the same Google Account.",
                                      "请先在手机应用中建立 Google Health 档案，再使用同一个 Google 账户重新连接。")
        case .adminConsentRequired: L10n.text("Microsoft requires administrator consent. Ask your organization’s administrator to approve this app.")
        case .organizationPolicy: L10n.text("Your organization’s policy blocks Microsoft sign-in. Contact your administrator.")
        case .noResources: L10n.text("No accessible resources. Check the account and the resources shared with it.")
        case .partial: L10n.text("Some results are incomplete.")
        case .rateLimited: L10n.text("The service is limiting requests. Wait before trying again.")
        case .unavailable: L10n.text("Operation unavailable.")
        case .timedOut: ccText("The request timed out. Check for a result before trying again.", "请求超时。请先核实结果，再决定是否重试。")
        case .offline: L10n.text("The connection is offline. Reconnect and reload.")
        case .intervention: L10n.text("Review the pending request before continuing.")
        case .unknownResult: L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
        case .paused: L10n.text("This connection is paused. Review it in Settings → Accounts.")
        case .disconnected: L10n.text("This connection is disconnected. Review it in Settings → Accounts.")
        case .credentialUnavailable: L10n.text("Credential unavailable. Check the service registration or reconnect the account.")
        }
    }
}
