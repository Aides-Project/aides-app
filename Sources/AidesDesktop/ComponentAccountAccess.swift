import AidesCore
import Foundation

/// Only the authenticated host supplies browser destinations. An installation
/// can require browser sign-in even when no trusted profile is available.
struct ComponentAccountAccess {
    enum Failure: Error {
        case upgrade, expired, offline, invalidService, browser, unknownResult
    }

    let pairedCallbacks: Bool
    let profiles: [ComponentJSON]
    var reservedOrigins: Set<String> = []
    var reservedIDs: Set<String> = []
    var profileStatus = ""
    var availability: String?
    var refreshStatus = "idle"
    var manualScopes: [String] = []

    @MainActor
    static func discover(client: ComponentClient, installation: String, entry: String, workspace: ComponentJSON,
                         local: Bool, standard: Bool) async throws -> Self {
        let capabilities = try await client.request("revision")
        guard let revision = capabilities["revision"]?.intValue, revision == client.revision,
              workspace == client.catalog?["workspaceID"] else { throw Failure.expired }
        let current = capabilities.flag("workspaceAccounts")
        guard current || (local && !standard) else { throw Failure.upgrade }
        var input = ["workspaceID":workspace]
        if current {
            input["installation"] = .string(installation)
            input["entry"] = .string(entry)
        }
        let result = try await client.request("oauthProfiles",input)
        guard result["profiles"]?.arrayValue != nil, current == result.flag("clientCallback"),
              client.revision == revision, workspace == client.catalog?["workspaceID"] else { throw Failure.invalidService }
        return Self(pairedCallbacks:current,profiles:result.items("profiles"),
                    reservedOrigins:Set(result.strings("reservedOrigins")),reservedIDs:Set(result.strings("reservedIDs")),
                    profileStatus:result.text("profileStatus"),
                    availability:result["availability"]?.stringValue,refreshStatus:result.text("refreshStatus"),
                    manualScopes:current ? ReviewedAccountConsent.scopes(result["manualScopes"]) ?? [] : [])
    }

    static func requiresStandardProfile(_ connector: ComponentJSON?) -> Bool {
        connector?.items("operations").contains {
            $0["execution"]?["profile"]?.fieldID.hasPrefix("oauth.") == true
        } == true
    }

    func reserves(_ address: String, entry: String = "", declaration: String = "") -> Bool {
        if reservedIDs.contains(entry.lowercased()) || reservedIDs.contains(declaration.lowercased()) { return true }
        guard let host = URLComponents(string:address)?.host?.lowercased()
            .trimmingCharacters(in:CharacterSet(charactersIn:".")) else { return false }
        return reservedOrigins.contains("https://" + host)
    }

    func profile(entry: String, choice: ComponentJSON?, standard: Bool) -> ComponentJSON? {
        // A stale profile must never override a targeted refusal from the host.
        // Older hosts omit availability for their built-in services.
        guard let choice, availability == nil || availability == "available" else { return nil }
        let matches = profiles.filter { $0["origin"] == choice["origin"] && $0["declaration"] == choice["id"] }
        guard matches.count == 1, let profile = matches.first,
              profile.flag("standard") == (standard || profile.flag("native")),
              !profile.strings("scopes").isEmpty else { return nil }
        if let purpose = GoogleDrivePurpose(rawValue:entry) {
            guard pairedCallbacks, availability == "available", purpose.validProfile(profile) else { return nil }
        }
        let reviewed = ReviewedAccountConsent.applies(profile)
        if ["xero","mastodon","hubspot"].contains(entry) && !reviewed { return nil }
        if reviewed {
            guard pairedCallbacks, availability == "available", profile.fieldID == entry,
                  choice.fieldID == entry, ReviewedAccountConsent(profile) != nil else { return nil }
        }
        if profile.flag("standard") {
            guard pairedCallbacks,
                  profileStatus.isEmpty || profileStatus == "available",
                  profile.fieldID == entry, choice.fieldID == entry,
                  profile.text("callbackPath") == "/oauth/" + entry,
                  let epoch = profile["profileEpoch"]?.intValue, epoch > 0, !profile.text("semanticDigest").isEmpty,
                  !profile.text("name").trimmed.isEmpty else { return nil }
            if !reviewed {
                guard profile["scopes"] == .array([.string("read")]), Self.externalScope(profile) != nil,
                      let issuer = profile["issuer"]?.stringValue, issuer.hasPrefix("https://"),
                      profile.text("authorizationURL").hasPrefix(issuer + "/") else { return nil }
            }
        }
        return profile
    }

    /// The v1 service contract maps read to exactly one external permission.
    static func externalScope(_ profile: ComponentJSON) -> String? {
        let values = profile.items("externalScopes")
        guard values.count == 1, let value = values.first?.stringValue,
              value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/-]{0,255}/) != nil else { return nil }
        return value
    }

    static func title(_ profile: ComponentJSON, language: AppLanguage) -> String {
        let chinese = profile.text("nameZh").trimmed
        return language.resolved == .simplifiedChinese && !chinese.isEmpty ? chinese : profile.fieldName
    }

    static func verifiedAuthorization(_ response: ComponentJSON, profile: ComponentJSON?,
                                      selected: ComponentJSON? = nil, mastodonEndpoint: String? = nil) throws -> URL {
        guard let url = URL(string:response.text("authorization"),encodingInvalidCharacters:false),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              url.fragment == nil else { throw Failure.invalidService }
        let host = url.host?.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))
        if host == "login.xero.com" || profile?.fieldID == "xero" || response.fieldID == "xero" {
            guard let profile, XeroSignIn.accepts(profile), response.flag("appLink")
            else { throw Failure.invalidService }
            _ = try XeroSignIn(url: url, selected: selected)
        } else if host == "auth.trakt.tv" || response["appLink"] != nil || profile?.fieldID == "trakt" {
            guard let profile, TraktSignIn.accepts(profile), response.flag("appLink")
            else { throw Failure.invalidService }
        }
        let mastodon = profile?.fieldID == "mastodon"
        if mastodon || mastodonEndpoint != nil || response.fieldID == "mastodon" || response["mastodon"] != nil {
            guard mastodon, let mastodonEndpoint, MastodonSignIn.accepts(mastodonEndpoint),
                  profile?.flag("mastodon") == true else { throw Failure.invalidService }
        }
        guard let profile else { return url } // Local pre-callback server.
        var endpoint = URLComponents(url:url,resolvingAgainstBaseURL:false)
        if let purpose = GoogleDrivePurpose(rawValue:profile.fieldID) {
            guard purpose.validProfile(profile), purpose.verifies(response,profile:profile,query:endpoint?.queryItems ?? [])
            else { throw Failure.invalidService }
        }
        if ReviewedAccountConsent.applies(profile) {
            guard let reviewed = ReviewedAccountConsent(profile),
                  reviewed.verifies(profile:profile,response:response,selected:selected,query:endpoint?.queryItems ?? [])
            else { throw Failure.invalidService }
        } else if profile.flag("standard") {
            let scopes = endpoint?.queryItems?.filter { $0.name == "scope" } ?? []
            guard let scope = externalScope(profile), scope == externalScope(response),
                  scopes.count == 1, scopes[0].value == scope else { throw Failure.invalidService }
        }
        if profile.fieldID == VercelAccess.entry,
           !VercelAccess.verifies(profile,query:endpoint?.queryItems ?? []) {
            throw Failure.invalidService
        }
        endpoint?.query = nil
        let destination = mastodonEndpoint.map { $0 + "/oauth/authorize" } ?? profile.text("authorizationURL")
        guard response["authorizationURL"] == .string(destination),
              endpoint?.string == destination,
              profile["callbackPath"] == response["callbackPath"],
              profile.text("callbackPath").wholeMatch(of: /\/oauth\/[a-z][a-z0-9-]{0,62}/) != nil,
              profile.flag("verifiesIdentity") == response.flag("verifiesIdentity"),
              profile["issuer"] == response["issuer"] else { throw Failure.invalidService }
        return url
    }
}
