import AidesCore
import Foundation

/// The permissions displayed by the sheet, the receipt from the host and the
/// browser destination all have to describe the same grant. No package data
/// provides a destination or a translation between permission names.
struct ReviewedAccountConsent {
    let map: [String:String]
    let required: Set<String>
    let resource: String?
    let separator: String

    static func applies(_ profile: ComponentJSON) -> Bool {
        ["scopeMap", "minimumCapability", "mcp", "ecosystem", "mastodon"].contains { profile[$0] != nil }
    }

    static func scopes(_ value: ComponentJSON?) -> [String]? {
        guard let list = value?.arrayValue, list.count <= 128 else { return nil }
        let strings = list.compactMap(\.stringValue)
        guard strings.count == list.count, Set(strings).count == strings.count,
              strings.allSatisfy({ token in
                  (1...256).contains(token.utf8.count) &&
                      token.utf8.allSatisfy { (33...126).contains($0) && ![34,44,92].contains($0) }
              }) else { return nil }
        return strings
    }

    static func https(_ address: String) -> Bool {
        guard let url = URLComponents(string:address, encodingInvalidCharacters:false),
              url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, (1...65535).contains(url.port ?? 443),
              !address.contains("\\"), !address.contains("%"), url.url?.absoluteString == address
        else { return false }
        return true
    }

    init?(_ profile: ComponentJSON) {
        let id = profile.fieldID
        guard profile.flag("verifiesIdentity"), id == profile.text("declaration"),
              profile.text("callbackPath") == "/oauth/" + id,
              id.wholeMatch(of: /[a-z][a-z0-9-]{0,62}/) != nil,
              Self.https(profile.text("authorizationURL")), Self.https(profile.text("origin")),
              profile["issuer"] == nil || Self.https(profile.text("issuer")),
              let keys = Self.scopes(profile["scopes"]), !keys.isEmpty,
              let declared = profile["scopeMap"]?.objectValue, Set(declared.keys) == Set(keys),
              let all = Self.scopes(profile["externalScopes"]) else { return nil }
        // These native services return code and state without an issuer.
        // Match both the reviewed API and the browser endpoint before binding.
        if id == "airtable" || id == "zoom" {
            let airtable = id == "airtable"
            guard profile.flag("native"), profile.flag("standard"), profile["issuer"] == nil,
                  profile.text("origin") == (airtable ? "https://api.airtable.com" : "https://api.zoom.us"),
                  profile.text("authorizationURL") == (airtable ? "https://airtable.com/oauth2/v1/authorize" :
                      "https://zoom.us/oauth/authorize") else { return nil }
        }
        if id == "trakt" {
            guard TraktSignIn.accepts(profile) else { return nil }
        } else if id == "xero" {
            guard XeroSignIn.accepts(profile) else { return nil }
        } else if profile["appLink"] != nil { return nil }
        let mapping = declared.compactMapValues(\.stringValue)
        guard mapping.count == keys.count, id == "mastodon" || profile["mastodon"] == nil,
              id != "hubspot" || profile.flag("mcp") && profile["standard"] == nil else { return nil }
        let separator = profile["scopeSeparator"]?.stringValue ?? " "
        if id == "mastodon" {
            guard MastodonSignIn.template(profile), mapping == MastodonSignIn.permissions else { return nil }
        } else if profile.flag("standard") {
            guard profile["minimumCapability"] == .number(2), profile["native"]?.boolValue != nil,
                  profile["mcp"] == nil, profile["ecosystem"] == nil,
                  separator == " " || (id == "linear" && separator == ",") else { return nil }
        } else {
            guard profile["minimumCapability"] == nil, profile["native"] == nil, separator == " " else { return nil }
            if profile.flag("mcp") {
                guard profile["ecosystem"] == nil, Self.https(profile.text("resource")),
                      profile["issuer"] != nil else { return nil }
                if id == "hubspot" {
                    let issuer = profile.text("issuer")
                    guard mapping == ["read":"read"], profile.text("resource") == "https://mcp.hubspot.com",
                          profile.text("origin") == profile.text("resource"),
                          issuer.wholeMatch(of: #/https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}/oauth/v1/(?:testing|production)/hubspot/[1-9][0-9]{0,18}/#) != nil,
                          let host = URLComponents(string:issuer)?.host, !host.hasSuffix(".hubspot.com"), host != "hubspot.com",
                          profile.text("authorizationURL") == issuer + "/authorize" else { return nil }
                } else if id == "homeassistant" {
                    let base = profile.text("issuer")
                    guard profile.text("authorizationURL") == base + "/auth/authorize",
                          profile.text("resource") == base + "/api/mcp/assist" else { return nil }
                }
            } else {
                let expected = Self.family(id)
                guard let expected, profile.text("ecosystem") == expected,
                      profile["requiredScopes"] != nil else { return nil }
            }
        }
        guard profile.flag("mcp") || profile["resource"] == nil,
              id == "mastodon" || profile["ecosystem"] != nil || profile["requiredScopes"] == nil,
              let extra = Self.scopes(profile["requiredScopes"] ?? .array([])),
              Set(mapping.values).union(extra) == Set(all) else { return nil }
        if GroupSourceConsent.google(id) != nil {
            guard GroupSourceConsent.acceptsGoogle(profile, map: mapping, required: Set(extra)) else { return nil }
        }
        if let product = ReviewedRelay.Product(rawValue: id) {
            guard profile.text("ecosystem") == "relay",
                  let relay = ReviewedRelay.installed.first(where: { $0.product == product }),
                  relay.current(), relay.product.origin == profile.text("origin"),
                  relay.clientID == profile.text("clientID"), relay.issuer == profile.text("issuer"),
                  relay.issuer + "/authorize" == profile.text("authorizationURL"),
                  relay.endpoint.map(ComponentJSON.string) == profile["endpoint"],
                  relay.scopeMap == mapping, relay.requiredScopes == Set(extra) else { return nil }
        }
        self.map = mapping
        self.separator = separator
        self.required = Set(extra)
        self.resource = profile["resource"]?.stringValue
    }

    static func family(_ id: String) -> String? {
        if GroupSourceConsent.google(id) != nil { return "google" }
        if ReviewedRelay.Product(rawValue: id) != nil { return "relay" }
        switch id {
        case "googlecalendar","googletasks","googledocs","googlesheets","googleslides","youtube","googlebookslibrary",
             "googlecalendaragent","googletasksagent","googledocsagent","googlesheetsagent","googleslidesagent":
            return "google"
        case "xero": return "xero"
        case "outlookcalendar","mstodo","onenote": return "microsoft"
        default: return nil
        }
    }

    func verifies(profile: ComponentJSON, response: ComponentJSON, selected: ComponentJSON?,
                  query: [URLQueryItem]) -> Bool {
        let pins = ["id","scopeMap","scopeSeparator","requiredScopes","minimumCapability","native",
                    "ecosystem","mcp","resource","appLink","mastodon"]
        guard pins.allSatisfy({ profile[$0] == response[$0] }),
              let selection = Self.scopes(selected), !selection.isEmpty, Set(selection).isSubset(of:map.keys),
              let receipt = Self.scopes(response["externalScopes"]) else { return false }
        if GroupSourceConsent.google(profile.fieldID) != nil, !GroupSourceConsent.googleQuery(query) { return false }
        if profile.fieldID == "mastodon" {
            guard selection.contains("profile"), !selection.contains("save") || selection.contains("timeline"),
                  MastodonSignIn.markers(response), MastodonSignIn.validQuery(query) else { return false }
        }
        if profile.fieldID == "xero" {
            guard selection.contains("invoices.read"), response["clientID"] == profile["clientID"],
                  XeroSignIn.excludesOverrides(response) else { return false }
        }
        if profile.text("ecosystem") == "relay" {
            let clients = query.filter { $0.name == "client_id" }
            guard let relay = ReviewedRelay.installed.first(where: { $0.product.rawValue == profile.fieldID }),
                  relay.permits(Set(selection)), relay.scopeMap == map,
                  clients.count == 1, clients.first?.value == profile.text("clientID"),
                  profile["clientID"] == response["clientID"], profile["endpoint"] == response["endpoint"] else { return false }
        }
        let expected = required.union(selection.compactMap { map[$0] })
        let scopes = query.filter { $0.name == "scope" }
        let resources = query.filter { $0.name == "resource" }
        if profile.fieldID == "trakt" {
            // Trakt reports its single grant on the token. Authorization has
            // no scope parameter. TraktSignIn checks the entire URL separately.
            return expected == ["public"] && Set(receipt) == expected && scopes.isEmpty && resources.isEmpty
        }
        guard Set(receipt) == expected, scopes.count == 1, let value = scopes[0].value,
              resources.count == (resource == nil ? 0 : 1), resources.first?.value == resource else { return false }
        let actual = value.components(separatedBy:separator)
        return actual.count == expected.count && Set(actual) == expected
    }
}
