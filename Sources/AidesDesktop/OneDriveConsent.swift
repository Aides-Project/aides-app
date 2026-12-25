import AidesCore
import Foundation

/// Microsoft authorizes a file tier. Aides also limits the operations,
/// folder, transfers and callers independently of the provider's tier.
struct OneDriveConsent {
    private static let drive = ComponentStorageProfile.onedrive
    private static let base: Set<String> = ["openid", "offline_access", "User.Read"]
    private static let tiers: Set<String> = ["Files.Read", "Files.ReadWrite"]
    private let ceiling: Set<String>
    private let local: Set<String>

    init?(_ profile: ComponentJSON?) {
        guard let profile, profile.fieldID == Self.drive.rawValue,
              profile.text("declaration") == profile.fieldID, profile.text("origin") == Self.drive.origin,
              !profile.flag("standard"), profile["issuer"] == nil,
              profile.text("authorizationURL") == "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
              profile.text("callbackPath") == "/oauth/onedrive",
              let scopes = Self.values(profile,"scopes"), scopes.contains(Self.drive.required)
        else { return nil }
        local = scopes.intersection(Self.drive.permissions)
        // Older hosts did not advertise the reviewed ceiling. Keep using
        // exact scope matching on the actual browser request in that case.
        if profile["externalScopes"] == nil {
            ceiling = Self.base.union(Self.tiers)
        } else {
            guard profile.flag("verifiesIdentity"), let grant = Self.values(profile,"externalScopes"),
                  grant.isSuperset(of:Self.base), grant.isSubset(of:Self.base.union(Self.tiers)),
                  !grant.isDisjoint(with:Self.tiers) else { return nil }
            ceiling = grant
        }
    }

    private static func values(_ row: ComponentJSON, _ name: String) -> Set<String>? {
        let values = Set(row.strings(name))
        guard !values.contains(""), row[name]?.arrayValue?.count == values.count else { return nil }
        return values
    }

    func offered(by connector: ComponentJSON?) -> [String] {
        guard Self.drive == ComponentStorageProfile.connector(entry:Self.drive.rawValue,
            choices:ComponentAccountDraft.declarations(connector)) else { return [] }
        var choices = Set<String>()
        for op in connector?.items("operations") ?? [] {
            guard op.text("connection") == Self.drive.rawValue,
                  let exec = op["execution"], exec.text("adapter") == "host", exec["version"]?.intValue == 1,
                  exec["profile"]?.fieldID == Self.drive.rawValue,
                  let callers = Self.values(op,"availability"), !callers.isEmpty else { continue }
            if exec.text("capability") == "sync", op.fieldID == "refresh", exec.text("action") == "refresh",
               callers == ["automation"] {
                choices.insert("drive.sync")
                continue
            }
            guard exec.text("capability") == "service" else { continue }
            switch (op.fieldID,exec.text("action")) {
            case ("browse","read"), ("details","read"), ("versions","read"), ("recent","read"):
                let allowed = op.fieldID == "recent" ? ["view","agent","widget"] : ["view","agent"]
                guard callers.isSubset(of:allowed) else { continue }
                choices.insert("drive.read")
            case ("mkdir","create"), ("rename","update"), ("move","update"):
                guard callers.isSubset(of:["view","agent"]) else { continue }
                choices.insert("drive.write")
            case ("preview","read"), ("download","create"):
                guard callers == ["view"] else { continue }
                choices.insert("drive.download")
            case ("upload","create"):
                guard callers == ["view"] else { continue }
                choices.formUnion(["drive.write","drive.upload"])
            default: continue
            }
            if callers.contains("agent") { choices.insert("drive.agent") }
        }
        choices.formIntersection(local)
        guard choices.contains(Self.drive.required) else { return [] }
        if !ceiling.contains("Files.ReadWrite") { choices.remove("drive.write") }
        if !choices.contains("drive.write") {
            guard ceiling.contains("Files.Read") else { return [] }
            choices.remove("drive.upload")
        }
        return Self.drive.permissions.filter(choices.contains)
    }

    static func requested(_ scopes: [String]) -> Set<String> {
        base.union([scopes.contains("drive.write") ? "Files.ReadWrite" : "Files.Read"])
    }

    func allows(_ scopes: [String]) -> Bool {
        Self.drive.allows(scopes) && local.isSuperset(of:scopes) && ceiling.isSuperset(of:Self.requested(scopes))
    }

    static func verifies(_ url: URL, profile: ComponentJSON, response: ComponentJSON, fields: ComponentJSON) -> Bool {
        let selected = fields.strings("scopes")
        guard let consent = Self(profile), fields.text("entry") == drive.rawValue,
              response["id"] == profile["id"], response["externalScopes"] == profile["externalScopes"],
              selected.count == fields["scopes"]?.arrayValue?.count, consent.allows(selected),
              let items = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
              Set(items.map(\.name)).count == items.count else { return false }
        let query = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
        guard let scopes = query["scope"]?.components(separatedBy:" "), scopes.count == Set(scopes).count,
              query["code_challenge_method"] == "S256", query["prompt"] == "select_account"
        else { return false }
        return Set(scopes) == requested(selected)
    }
}
