import Foundation

#if AIDES_OAUTH_TESTING && (!DEBUG || AIDES_RELEASE_BUILD)
#error("OAuth test registrations are restricted to dedicated debug builds")
#endif

extension TrustedOAuth {
    // See scripts/reviewed-oauth.md for the preflight and rebuild procedure.
    // Source review only. Leave a service absent until its scoped review is complete.
    // Never add credentials or metadata fetched from a service here.
    static let production: [Entry] = [
    ]

    #if DEBUG && !AIDES_RELEASE_BUILD
    static let testing: [Entry] = [
    ]
    #else
    static let testing: [Entry] = []
    #endif

    static var buildEnvironment: Environment? {
        #if AIDES_OAUTH_TESTING
        .testing
        #elseif DEBUG && !AIDES_RELEASE_BUILD
        nil // The ordinary development build has no service registrations.
        #else
        .production
        #endif
    }
}
