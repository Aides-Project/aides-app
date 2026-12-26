/// A production registration must be reviewed together with the signed app's
/// associated domain and its AASA route. Never read a client ID or callback
/// from a package, URL, user preference or process environment.
package enum TraktAppLink {
    package static let host = "aides.dev"
    package static let path = "/oauth/trakt"
    package static let redirect = "https://" + host + path

    #if DEBUG
    @TaskLocal package static var fixtureClientID: String?
    #endif

    package static var clientID: String? {
        #if DEBUG
        if let fixtureClientID, !fixtureClientID.isEmpty { return fixtureClientID }
        #endif
        // No approved Production sign-in registration or domain association.
        return nil
    }

    package static var isEnabled: Bool { clientID != nil }
}
