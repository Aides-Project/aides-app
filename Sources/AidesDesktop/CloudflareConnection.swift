import AidesCore
import Foundation

/// The host keeps the account ID private after enrollment. A Cloudflare
/// account identifies a team, not a verified browser identity.
enum CloudflareConnection {
    static let entry = "cloudflare"
    static let origin = "https://api.cloudflare.com"
    static let authorization = "https://dash.cloudflare.com/oauth2/auth"
    static let permissions = ["zone.read","dns.read","account.read","settings.read","ssl.read",
                              "analytics.read","workers.read","pages.read","r2.read","dns.write","cache.purge"]
    static let required: Set<String> = ["account.read","zone.read"]
    static let readOnly = required.union(["dns.read"])

    static func matches(_ choices: [ComponentJSON]) -> Bool {
        choices.count == 1 && choices[0].fieldID == entry && choices[0].text("origin") == origin
    }

    static func validID(_ id: String) -> Bool { id.wholeMatch(of: /[0-9a-f]{32}/) != nil }

    static func validToken(_ value: String) -> Bool {
        (1...32768).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func allows(_ scopes: [String], method: String) -> Bool {
        let selected = Set(scopes)
        guard !selected.isEmpty, scopes.count == selected.count else { return false }
        switch method {
        case "token": return selected.isSubset(of:permissions)
        case "oauth": return required.isSubset(of:selected) && selected.isSubset(of:readOnly)
        default: return false
        }
    }

    static func account(_ row: ComponentJSON, installation: String, official: Bool) -> Bool {
        row.text("installation") == installation && !row.fieldID.isEmpty && row.text("entry") == entry &&
        row.text("origin") == origin && row.text("declaration") == entry &&
        (row.text("method") != "oauth" || official) && row.items("scopes").count == row.strings("scopes").count &&
        allows(row.strings("scopes"),method:row.text("method"))
    }

    static func accepts(_ draft: ComponentAccountDraft, choices: [ComponentJSON], replacing: ComponentJSON?,
                        installation: String, offered: [String]) -> Bool {
        guard matches(choices), draft.endpoint.isEmpty, !draft.privateNetwork,
              allows(draft.scopes,method:draft.method) else { return false }
        if let replacing {
            return draft.method == "token" && account(replacing,installation:installation,official:false)
        }
        guard draft.declaration == entry, validID(draft.subject.trimmed) else { return false }
        if draft.method == "oauth" {
            return allows(offered,method:"oauth") && Set(draft.scopes).isSubset(of:offered)
        }
        return true
    }

    private static func external(_ scopes: [String]) -> Set<String> {
        Set(scopes).subtracting(["account.read"]).union(["account-settings.read","offline_access"])
    }

    static func validProfile(_ profile: ComponentJSON) -> Bool {
        let scopes = profile.strings("scopes")
        return profile.fieldID == entry && profile.text("origin") == origin && profile.text("declaration") == entry &&
            profile.text("callbackPath") == "/oauth/cloudflare" && profile.text("authorizationURL") == authorization &&
            profile["verifiesIdentity"] == .bool(false) && profile["issuer"] == nil &&
            !profile.flag("standard") && !profile.flag("deviceFlow") &&
            profile.items("scopes").count == scopes.count && allows(scopes,method:"oauth") &&
            profile["externalScopes"] == .array(external(scopes).sorted().map(ComponentJSON.string))
    }

    /// Discovery lists the reviewed ceiling. The browser must receive only
    /// the subset the user actually chose for this connection.
    static func verify(url: URL, profile: ComponentJSON?, response: ComponentJSON,
                       fields: [String:ComponentJSON]) throws {
        guard fields["entry"] == .string(entry) || profile?.fieldID == entry else { return }
        let input = ComponentJSON.object(fields)
        let scopes = input.strings("scopes")
        let query = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
        // The loopback receiver independently pins the state, S256
        // challenge and callback to the listener on this Mac.
        let keys: Set<String> = ["client_id","response_type","scope","redirect_uri","state",
                                 "code_challenge","code_challenge_method"]
        guard query.count == keys.count, Set(query.map(\.name)) == keys else {
            throw ComponentAccountAccess.Failure.invalidService
        }
        let request = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        guard let profile, validProfile(profile), response["externalScopes"] == profile["externalScopes"],
              input.text("entry") == entry, input.text("declaration") == entry, input.text("origin") == origin,
              validID(input.text("subject")), input.items("scopes").count == scopes.count,
              allows(scopes,method:"oauth"), Set(scopes).isSubset(of:profile.strings("scopes")),
              let client = request["client_id"], validID(client), request["response_type"] == "code",
              request["code_challenge_method"] == "S256", let value = request["scope"],
              value.components(separatedBy:" ").sorted() == external(scopes).sorted()
        else { throw ComponentAccountAccess.Failure.invalidService }
    }

    static func testMessage(_ result: ComponentAccountReview.Result, account: ComponentJSON) -> String {
        guard account.text("origin") == origin, account.text("declaration") == entry,
              account.text("method") == "token" else { return result.message }
        let checksAccount = account.strings("scopes").contains("account.read")
        switch result {
        case .verified:
            return checksAccount
                ? L10n.text("Cloudflare confirmed access to this account. Zone and DNS access are checked separately.")
                : L10n.text("The API token is active. Account, zone and DNS access have not been verified.")
        case .rejected:
            return checksAccount
                ? L10n.text("Check the API token, Account ID and Account Settings Read permission.")
                : L10n.text("Cloudflare rejected the API token. Check its status and restrictions.")
        default: return result.message
        }
    }
}
