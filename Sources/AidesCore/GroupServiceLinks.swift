import Foundation

/// Only an approved host result can supply these rows. Keep the column and
/// the exact visible row together so a nested table cannot borrow a button
/// from a different record at the same offset.
package struct GroupServiceLinks: Sendable {
    typealias Value = ComponentJSON
    package let profile: String
    package let resource: String?
    struct Row: Sendable {
        let index: Int
        let item: Value
        let targets: [String: ComponentDestination]

        init?(_ index: Int, _ item: Value, _ expected: [String: String], redact: Bool = false) {
            guard expected.allSatisfy({ item[$0.key] == .string($0.value) }) else { return nil }
            targets = expected.compactMapValues(ComponentDestination.init)
            guard targets.count == expected.count else { return nil }
            self.index = index
            self.item = redact ? GroupServiceLinks.removingTargets(item) : item
        }
    }
    private let rows: [Row]
    var destinations: [ComponentDestination] {
        rows.flatMap { row in row.targets.keys.sorted().compactMap { row.targets[$0] } }
    }

    private static let privateReads: [String: (slot: String, operations: Set<String>)] = [
        "stripe": ("account", ["payments", "charges", "invoices", "allocations", "subscriptions"]),
        "shopify": ("shop", ["products", "variants", "locations", "levels", "orders"]),
        "hubspot": ("portal", ["deals", "contacts", "followup"]),
        "sentry": ("project", ["issues", "detail"])
    ]

    static func privateOutput(_ profile: String, _ id: String) -> Bool {
        privateReads[profile]?.operations.contains(id) == true
    }

    package static func removingTargets(_ item: ComponentJSON) -> ComponentJSON {
        guard let fields = item.objectValue else { return item }
        return .object(fields.filter { !["link", "url", "github", "vercel"].contains($0.key) })
    }

    package func destination(column: String, item: ComponentJSON, index: Int) -> ComponentDestination? {
        rows.first { $0.index == index && $0.item == item }?.targets[column]
    }

    init?(operation: Value, profile: String, id: String, result: Value, resources: [String]) {
        self.profile = profile
        if ["wikipedia", "wikidata", "met", "anilist"].contains(profile) {
            guard resources.isEmpty, operation["connection"] == nil, operation["resources"] == nil,
                  operation["availability"] == .array([.string("view")]),
                  let catalog = Self.knowledge(profile, id, result) else { return nil }
            resource = nil
            rows = catalog
            return
        }
        if let rule = Self.workReads[profile] {
            guard rule.operations.contains(id), operation["connection"] == .string(profile),
                  operation["resources"] == .array([.string(rule.slot)]),
                  let users = operation["availability"]?.arrayValue, users.contains(.string("view")),
                  users.allSatisfy({ $0 == .string("view") || $0 == .string("widget") }),
                  let selection = result["resource"]?.stringValue, resources.contains(selection),
                  let targets = Self.work(profile, id, result, selection) else { return nil }
            resource = selection
            rows = targets
            return
        }
        guard let records = result["items"]?.arrayValue, (1...64).contains(records.count),
              let status = result["status"]?.stringValue, ["ok", "partial"].contains(status),
              let rule = Self.privateReads[profile], rule.operations.contains(id),
              operation["availability"] == .array([.string("view")]),
              operation["connection"] == .string(profile),
              operation["resources"] == .array([.string(rule.slot)]) else { return nil }
        let selection: String
        if profile == "stripe" {
            guard resources.count == 1, let account = resources.first,
                  account.wholeMatch(of: /acct_[A-Za-z0-9]{1,128}/) != nil,
                  result["source"] == .string("stripe"), result["environment"] == .string("sandbox")
            else { return nil }
            selection = account
        } else {
            guard let value = result["resource"]?.stringValue, resources.contains(value) else { return nil }
            selection = value
        }
        var links = [Row]()
        for (index, item) in records.enumerated() {
            guard let key = item["id"]?.stringValue else { return nil }
            let expected: [String: String]
            switch profile {
            case "stripe":
                guard let path = Self.stripe(id, item, key) else { return nil }
                expected = ["link": "https://dashboard.stripe.com/" + selection + "/test/" + path]
            case "shopify":
                guard result["source"] == .string("Shopify"),
                      selection.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/) != nil,
                      let path = Self.shopify(id, item, key) else { return nil }
                expected = ["url": "https://" + selection + "/admin/" + path]
            case "hubspot":
                guard result["source"] == .string("HubSpot"),
                      [selection, key].allSatisfy({ $0.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil }) else { return nil }
                let kind = id == "contacts" ? "0-1" : "0-3"
                expected = ["url": "https://app.hubspot.com/contacts/" + selection + "/record/" + kind + "/" + key]
            case "sentry":
                guard let targets = Self.sentry(id, result, item, key, selection) else { return nil }
                expected = targets
            default: return nil
            }
            guard let row = Row(index, item, expected, redact: true) else { return nil }
            links.append(row)
        }
        resource = selection
        rows = links
    }

    /// Subject and endpoint never leave the server. The display grant checks
    /// their generation again just before consuming each one-shot digest.
    package func matches(subject: String, endpoint: String?) -> Bool {
        guard let resource else { return false }
        switch profile {
        case "stripe": return subject == resource && endpoint == nil
        case "sentry": return subject == resource.components(separatedBy: "/").first && endpoint == nil
        case "shopify", "hubspot":
            let pair = subject.components(separatedBy: ":")
            return pair.count == 2 && pair[0] == resource &&
                pair[1].wholeMatch(of: /[1-9][0-9]{0,18}/) != nil &&
                endpoint == (profile == "shopify" ? "https://" + resource : nil)
        default: return matchesWork(subject, endpoint, resource)
        }
    }

    private static func stripe(_ operation: String, _ item: Value, _ key: String) -> String? {
        switch operation {
        case "payments" where key.wholeMatch(of: /pi_[A-Za-z0-9]{1,128}/) != nil: return "payments/" + key
        case "invoices" where key.wholeMatch(of: /in_[A-Za-z0-9]{1,128}/) != nil: return "invoices/" + key
        case "subscriptions" where key.wholeMatch(of: /sub_[A-Za-z0-9]{1,128}/) != nil: return "subscriptions/" + key
        case "charges" where key.wholeMatch(of: /ch_[A-Za-z0-9]{1,128}/) != nil:
            guard let payment = item["payment"]?.stringValue,
                  payment.wholeMatch(of: /pi_[A-Za-z0-9]{1,128}/) != nil else { return nil }
            return "payments/" + payment
        case "allocations" where key.wholeMatch(of: /inpay_[A-Za-z0-9]{1,128}/) != nil:
            guard let invoice = item["invoice"]?.stringValue,
                  invoice.wholeMatch(of: /in_[A-Za-z0-9]{1,128}/) != nil else { return nil }
            return "invoices/" + invoice
        default: return nil
        }
    }

    private static func shopify(_ operation: String, _ item: Value, _ key: String) -> String? {
        func valid(_ id: String) -> Bool { id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil && UInt64(id) != nil }
        guard valid(key) else { return nil }
        switch operation {
        case "products", "orders": return operation + "/" + key
        case "variants":
            guard let product = item["product"]?.stringValue, valid(product) else { return nil }
            return "products/" + product + "/variants/" + key
        case "locations", "levels":
            guard item["location"] == .string(key) else { return nil }
            return "settings/locations/" + key
        default: return nil
        }
    }

    private static func sentry(_ operation: String, _ result: Value, _ item: Value,
                               _ key: String, _ resource: String) -> [String: String]? {
        let parts = resource.components(separatedBy: "/")
        guard [3, 5, 9].contains(parts.count), result["source"] == .string("sentry"),
              result["organization"] == .string(parts[0]), result["project"] == .string(parts[1]),
              result["environment"] == .string(parts[2]), parts[2] != "None",
              parts[2].wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil,
              [parts[0], parts[1], key].allSatisfy({ $0.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil })
        else { return nil }
        var targets = ["link": "https://sentry.io/organizations/" + parts[0] + "/issues/" + key + "/"]
        guard item["github"] != nil || item["vercel"] != nil else { return targets }
        guard operation == "detail", parts.count >= 5,
              parts[3].wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/) != nil,
              parts[4].wholeMatch(of: /[a-zA-Z0-9_.-]{1,100}/) != nil, ![".", ".."].contains(parts[4]),
              let release = item["release"]?.stringValue,
              let match = release.wholeMatch(of: /(?:[A-Za-z][A-Za-z0-9.-]{0,31}@)?([0-9a-f]{40})/),
              let sha = item["commit"]?.stringValue, match.1 == sha else { return nil }
        targets["github"] = "https://github.com/" + parts[3] + "/" + parts[4] + "/commit/" + sha
        if item["vercel"] != nil {
            guard item["association"] == .string("deployment"), parts.count == 9, parts[8] == sha,
                  parts[5...6].allSatisfy({ $0.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,99}/) != nil }),
                  parts[7].wholeMatch(of: /dpl_[a-zA-Z0-9]{1,96}/) != nil else { return nil }
            targets["vercel"] = "https://vercel.com/" + parts[5...7].joined(separator: "/")
        } else if item["association"] != .string("commit") { return nil }
        return targets
    }
}
