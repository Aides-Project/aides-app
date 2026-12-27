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

#if DEBUG && !AIDES_RELEASE_BUILD
extension TrustedOAuth {
    /// Public test reservations only. These have neither review evidence nor
    /// an activation path. Only a separately reviewed Entry can enable login.
    struct TestClient: Sendable {
        let service: Service
        let clientID: String
        let local: Set<String>
        let external: Set<String>

        var googleProject: Substring? {
            clientID.hasSuffix(".apps.googleusercontent.com") ? clientID.prefix { $0 != "-" } : nil
        }

        static let reserved: [Self] = [
            .init(service:.gmail,
                  clientID:"701536319955-94hutn2cac7lsg9v1288oko16jgp6hhu.apps.googleusercontent.com",
                  local:["mail.list"], external:["openid","https://www.googleapis.com/auth/gmail.readonly"]),
            .init(service:.gmailagent,
                  clientID:"656960311391-jc66h3sv7lp2aeigt4ecj9o4esona1lv.apps.googleusercontent.com",
                  local:["mail.agent","mail.list","mail.local"],
                  external:["openid","https://www.googleapis.com/auth/gmail.messages.readonly"]),
            .init(service:.googledrive,
                  clientID:"698527671404-c4uehh296s07kv7dsu38grn78ib7tuj3.apps.googleusercontent.com",
                  local:["drive.list"], external:["openid","https://www.googleapis.com/auth/drive.file"]),
            .init(service:.googledriveagent,
                  clientID:"654180342696-6g0m904n2csqidquolhc6o9235f6a5eg.apps.googleusercontent.com",
                  local:["drive.list","drive.agent","drive.local"],
                  external:["openid","https://www.googleapis.com/auth/drive.file"]),
            .init(service:.outlook,clientID:"952b59d0-9ab0-43c3-82d3-4288ccecda93",
                  local:["mail.list"], external:["openid","offline_access","User.Read","Mail.ReadBasic"]),
            .init(service:.onedrive,clientID:"51a1fe3b-07b3-4949-9b15-804c106eb7cc",
                  local:["drive.read"], external:["openid","offline_access","User.Read","Files.Read"])
        ]

        // The debug preflight validates both catalogs, including production.
        // Reserve the whole Google project because revocation is project-wide.
        static func allows(_ registration: Registration) -> Bool {
            for client in reserved {
                if registration.clientID == client.clientID {
                    return registration.environment == .testing && registration.review.service == client.service
                        && registration.scopes == client.external
                }
                if let project = client.googleProject, project == registration.googleProject { return false }
            }
            return true
        }
    }
}
#endif
