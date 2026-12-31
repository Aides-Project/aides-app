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
        case .healthNotLinked: L10n.text("Set up a Google Health profile in the mobile app, then reconnect with the same Google Account.")
        case .adminConsentRequired: L10n.text("Microsoft requires administrator consent. Ask your organization’s administrator to approve this app.")
        case .organizationPolicy: L10n.text("Your organization’s policy blocks Microsoft sign-in. Contact your administrator.")
        case .noResources: L10n.text("No accessible resources. Check the account and the resources shared with it.")
        case .partial: L10n.text("Some results are incomplete.")
        case .rateLimited: L10n.text("The service is limiting requests. Wait before trying again.")
        case .unavailable: L10n.text("Operation unavailable.")
        case .timedOut: L10n.text("The request timed out. Check for a result before trying again.")
        case .offline: L10n.text("The connection is offline. Reconnect and reload.")
        case .intervention: L10n.text("Review the pending request before continuing.")
        case .unknownResult: L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
        case .paused: L10n.text("This connection is paused. Review it in Settings → Accounts.")
        case .disconnected: L10n.text("This connection is disconnected. Review it in Settings → Accounts.")
        case .credentialUnavailable: L10n.text("Credential unavailable. Check the service registration or reconnect the account.")
        }
    }
}

/// Only host service reads with a declared single summary and a separate
/// collection carry this envelope. Never interpret a row's business status.
struct ServiceReadSummary: Equatable {
    let field: String
    let warning: String?
    let retryAfter: Int?

    var message: String? {
        guard let warning, let retryAfter else { return warning }
        let wait = L10n.text("Try again after \(retryAfter) s.")
        return warning + "\n" + wait
    }
}

extension ExternalServiceState {
    static func notice(_ result: ComponentJSON, for operation: ComponentJSON) -> ServiceReadSummary? {
        guard let execution = operation["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1, execution.text("capability") == "service",
              execution.text("action") == "read", let profile = execution["profile"]?.fieldID,
              operation.strings("availability").contains("view"),
              let output = operation["output"], Set(output.strings("required")).isSuperset(of:["summary","items"]),
              let properties = output["properties"], properties["status"] == nil,
              properties["items"]?.text("type") == "array", let summary = properties["summary"],
              summary.text("type") == "array", summary["minItems"]?.intValue == 1, summary["maxItems"]?.intValue == 1,
              let row = summary["items"], row.text("type") == "object" else { return nil }
        let field: String
        switch (profile, operation.fieldID) {
        case ("aeroapi","status"): field = "outcome"
        case ("youtubepublic","search"), ("openlibrary","lookup"), ("crossref","verifydoi"),
             ("gtfs","departures"): field = "status"
        default: return nil
        }
        guard row.strings("required").contains(field),
              let codes = row["properties"]?[field]?.strings("enum"),
              codes.contains("ok"), codes.contains("empty") else { return nil }
        let unavailable = ServiceReadSummary(field:field,warning:Self.unavailable.message,retryAfter:nil)
        guard result["status"] == nil, result.items("summary").count == 1, let receipt = result.items("summary").first,
              let code = receipt[field]?.stringValue, codes.contains(code), let items = result["items"]?.arrayValue,
              row.strings("required").allSatisfy({ receipt[$0] != nil }) else { return unavailable }
        let warning: String?
        switch code {
        case "empty" where items.isEmpty, "ok" where !items.isEmpty: warning = nil
        case "partial": warning = Self.partial.message
        case "restricted" where profile == "youtubepublic":
            warning = L10n.text("YouTube refused the search. Ask the project operator to check access.")
        case "restricted": warning = Self.insufficientPermissions.message
        case "invalidPage":
            warning = L10n.text("This page is no longer available. Start a new search.")
        case "rateLimited": warning = Self.rateLimited.message
        case "timeout": warning = Self.timedOut.message
        case "offline": warning = Self.offline.message
        case "ambiguous": warning = L10n.text("More than one flight matched. Check the departure time.")
        case "outOfRange": warning = L10n.text("The departure is outside the supported time range.")
        case "checkZone": warning = L10n.text("Check the departure airport’s time zone.")
        case "uncovered": warning = L10n.text("This stop or date is outside the schedule.")
        case "disabled": warning = L10n.text("Transit lookup is disabled.")
        default: warning = Self.unavailable.message
        }
        var delay: Int?
        if ["rateLimited","unavailable"].contains(code), row["properties"]?["retryAfter"]?.text("type") == "integer",
           let seconds = receipt["retryAfter"]?.intValue, seconds >= 0 { delay = seconds }
        return ServiceReadSummary(field:field,warning:warning,retryAfter:delay)
    }
}
