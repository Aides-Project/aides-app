import AidesCore
import Foundation

/// The sole resource is the host-verified instance and account, never a
/// display name, package default, pasted URL or a value selected by a widget.
struct MastoNativeAccess: Equatable {
    static let fields: [String: Set<String>] = [
        "home": ["resource","author","query","page"],
        "bookmarks": ["resource","author","query","page"],
        "detail": ["resource","id"],
        "bookmark": ["resource","id","author","version"],
        "unbookmark": ["resource","id","author","version"],
        "preview": ["resource","body","visibility","language","warning","authorship"],
        "post": ["resource","body","visibility","language","warning","authorship","mentions","review"]
    ]
    static let scopes: [String: Set<String>] = [
        "home": ["timeline"], "bookmarks": ["bookmarks"], "detail": ["timeline"],
        "bookmark": ["timeline","save"], "unbookmark": ["timeline","save"],
        "preview": [], "post": ["publish"]
    ]
    static let writes: Set<String> = ["bookmark","unbookmark","post"]
    let resource, instance, account: String
    let allowed: Set<String>

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) {
        guard binding.text("entry") == "mastodon", binding.text("kind") == "view",
              client.areaEnabled, binding.text("area") == client.area?.uuidString,
              page.editor == nil, page.sources.isEmpty, page.content["presentationVersion"]?.intValue == 4,
              let grant = client.bindings.first(where:{ $0["id"] == binding["connector"] }),
              grant.flag("enabled"), grant.text("kind") == "connector", grant.text("entry") == "mastodon",
              grant["area"] == binding["area"], grant["installation"] == binding["installation"],
              grant["version"] == binding["connectorVersion"],
              let root = grant.strings("resources").first, grant["resources"] == .array([.string(root)]),
              binding["configuration"]?["resource"].map({ $0 == .string(root) }) ?? true,
              let match = root.wholeMatch(of: /mastodon\.(.+)\.([1-9][0-9]{0,19})/),
              MastodonSignIn.accepts("https://" + match.1),
              let actor = client.connections.first(where:{ $0["id"] == grant["connection"] }),
              UUID(uuidString:actor.fieldID) != nil, client.accountStatus(actor.fieldID) == .active,
              actor.text("entry") == "mastodon", actor.text("declaration") == "mastodon",
              actor.text("method") == "oauth", actor.text("origin") == MastodonSignIn.origin,
              actor["installation"] == binding["installation"], actor.strings("scopes").contains("profile"),
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] }),
              item["manifest"]?.fieldID == "mastodon", let connector = item["connectors"]?["mastodon"]
        else { return nil }
        resource = root
        instance = String(match.1)
        account = instance + ":" + match.2
        allowed = Set(Self.fields.compactMap { name, keys -> String? in
            let effect = name == "post" ? "create" : Self.writes.contains(name) ? "update" : "read"
            guard let action = page.action(name), ProjectNativeAction.matches(action,keys:keys),
                  let node = page.resultNode(for:name), node.text("itemsKey") == "items",
                  let scopes = Self.scopes[name], scopes.isSubset(of:actor.strings("scopes")),
                  actor.strings("serviceOperations").contains(name),
                  grant["availableOperations"] == nil || grant.strings("availableOperations").contains(name),
                  connector["purposeUses"]?.strings(name) == ["display"],
                  let op = client.nativeHostOperation(action,page:binding), op.text("connection") == "mastodon",
                  op.strings("resources") == ["resource"], op.strings("availability") == ["view"],
                  let execution = op["execution"], execution.text("capability") == "service",
                  execution["profile"]?.fieldID == "mastodon", execution.text("action") == effect else { return nil }
            return name
        })
        if allowed.isEmpty { return nil }
    }

    func matches(_ data: ComponentJSON) -> Bool {
        data.text("resource") == resource && data.text("instance") == instance && data.text("account") == account
    }
}

/// The host produces and consumes the single-use token. Never expose it as a
/// view result or editable field. Start the client clock before network I/O.
struct MastoNativePreview {
    private let input: ComponentJSON
    private let token: String
    private let started: Date
    let author, mentions, rules: String
    let count, limit: Int
    var expiry: Date { started.addingTimeInterval(300) }

    init?(input: ComponentJSON, row: ComponentJSON, instance: String, started: Date) {
        let who = row.text("author")
        guard row.fieldID == "preview", who.hasSuffix("@" + instance),
              who.dropLast(instance.count + 1).wholeMatch(of: /@[a-zA-Z0-9_]{1,64}/) != nil,
              let token = row["review"]?.stringValue, UUID(uuidString:token)?.uuidString == token,
              let rules = row["rules"]?.stringValue, rules.utf8.count <= 32_768,
              let limit = row["limit"]?.intValue, (1...1_000_000).contains(limit),
              let count = row["count"]?.intValue, (1...limit).contains(count),
              ["body","visibility","language","warning"].allSatisfy({ key in
                  guard let a = input[key]?.stringValue, let b = row[key]?.stringValue else { return false }
                  return a.utf8.elementsEqual(b.utf8)
              }), let mentions = Self.recipients(input.text("body")), row["mentions"] == .string(mentions),
              input.text("visibility") != "direct" || mentions != "none" else { return nil }
        self.input = input
        self.started = started
        self.token = token
        self.mentions = mentions
        self.rules = rules
        self.author = who
        self.limit = limit
        self.count = count
    }

    /// An @ in a canonical post path is not a recipient. Reject ambiguity,
    /// including extra, reordered or missing names in the preview response.
    static func recipients(_ body: String) -> String? {
        guard !body.contains("＠") else { return nil }
        for url in body.matches(of: #/https?://[^\s]+/#) where url.output.contains("@") {
            if url.output.wholeMatch(of: #/https://[A-Za-z0-9.-]+/@[A-Za-z0-9_]+/[1-9][0-9]{0,19}/#) == nil { return nil }
        }
        let text = body.replacing(#/https?://[^\s]+/#,with:" ")
        let pattern = /(?:^|[\s(（])(@[A-Za-z0-9_]{1,64}(?:@[A-Za-z0-9.-]+[A-Za-z0-9])?)(?=$|[\s,!?;:()，。！？；：（）]|\.(?:\s|$))/
        let names = text.matches(of:pattern).map { String($0.output.1) }
        guard names.count <= 32, names.joined().filter({ $0 == "@" }).count == text.filter({ $0 == "@" }).count else { return nil }
        return names.isEmpty ? "none" : names.joined(separator:" ")
    }

    func submission(_ draft: ComponentJSON, now: Date) -> ComponentJSON? {
        guard now >= started, now < expiry, draft == input,
              input.objectValue?.allSatisfy({ key, value in
                  guard let left = value.stringValue, let right = draft[key]?.stringValue else { return false }
                  return left.utf8.elementsEqual(right.utf8)
              }) == true else { return nil }
        return input.updating("mentions",.string(mentions)).updating("review",.string(token))
    }
}
