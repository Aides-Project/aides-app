import Foundation

/// A public PKCE client bound to the signed desktop app's HTTPS callback.
/// Registration and associated-domain review are build inputs. No component,
/// workspace request, environment variable or preference can supply a client.
package enum XeroAppLink {
    package static let host = "aides.dev"
    package static let path = "/oauth/xero"
    package static let redirect = "https://" + host + path
    package static let authorize = "https://login.xero.com/identity/connect/authorize"
    package static let origin = "https://api.xero.com"
    package static let scopeMap = [
        "invoices.read":"accounting.invoices.read",
        "reports.read":"accounting.reports.profitandloss.read"
    ]
    package static let requiredScopes: Set<String> = ["openid", "offline_access"]

    #if DEBUG
    @TaskLocal package static var fixtureClientID: String?
    #endif

    package static var clientID: String? {
        #if DEBUG
        if let fixtureClientID, fixtureClientID.wholeMatch(of:/[A-F0-9]{32}/) != nil {
            return fixtureClientID
        }
        #endif
        // No approved registration, AASA path or distribution entitlement yet.
        return nil
    }

    package static var isEnabled: Bool { clientID != nil }
}
