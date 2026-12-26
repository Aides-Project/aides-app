import AidesCore
import Foundation

/// Binding the project and environment up front avoids organization discovery,
/// listing every project and requesting project:releases (which permits writes).
struct SentryScope: Sendable {
    static let origin = "https://sentry.io"
    static let routes = [
        route("issues", ["version", "page"]),
        route("detail", ["version", "id"]),
        route("trend", [])
    ]

    private static func route(_ operation: String, _ fields: Set<String>) -> ServiceRoute {
        ServiceRoute(profile: "sentry", operation: operation, action: "read",
                     origin: origin, endpoint: .official(origin), methods: ["token"], scopes: ["event.read"],
                     callers: operation == "trend" ? ["view", "widget"] : ["view"],
                     inputs: fields.union(["resource", "days"]), uses: [.display])
    }

    let operation: String
    let resource: String
    let org: String
    let project: String
    let environment: String
    let days: Int
    let version: String?
    let page: Int
    let issue: String?
    private let mapping: [String]

    static func validID(_ text: String) -> Bool {
        text.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil
    }

    /// Large identifiers must stay decimal strings. Smaller numeric IDs are
    /// accepted only when their JSON token is an exact unsigned integer.
    static func matches(_ value: CJ?, _ expected: String) -> Bool {
        if let number = value?.intValue, (1...9_007_199_254_740_991).contains(number) {
            return String(number) == expected
        }
        return value == .string(expected)
    }

    /// Event responses may omit ownership fields. When supplied, every
    /// representation must agree with the approved scope independently.
    /// In particular, an explicit null or an object without id is not absent.
    func validateOwnership(_ row: CJ) throws {
        for (key, expected) in [("organization", org), ("project", project)] {
            if let object = row[key], !Self.matches(object["id"], expected) {
                throw ComponentAdapterError.denied
            }
            if let id = row[key + "ID"], !Self.matches(id, expected) {
                throw ComponentAdapterError.denied
            }
        }
    }

    /// Omit unrecognized releases rather than reflecting arbitrary event tags.
    static func release(_ text: String?) -> String? {
        guard let text, text.utf8.count <= 96,
              text.wholeMatch(of: /(?:[A-Za-z][A-Za-z0-9.-]{0,31}@)?(?:[0-9a-f]{40}|v?[0-9]{1,6}(?:\.[0-9]{1,6}){1,3}(?:-(?:alpha|beta|rc)(?:\.?[0-9]{1,5})?)?(?:\+[0-9]{1,10})?)/) != nil
        else { return nil }
        return text
    }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ,
         caller: String, scopes: Set<String>, subject: String) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), route.scopes == scopes,
              let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil && $0.text.utf8.count <= 512 }),
              let selector, input["resource"] == .string(selector),
              settings["resources"]?.strings.contains(selector) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[selector]?.strings.contains("display") == true
        else { throw ComponentAdapterError.denied }

        let parts = selector.components(separatedBy: "/")
        guard [3, 5, 9].contains(parts.count), parts[0] == subject, Self.validID(subject),
              Self.validID(parts[1]), parts[2].wholeMatch(of: /[a-zA-Z0-9_-]{1,64}/) != nil,
              parts[2] != "None" else { throw ComponentAdapterError.denied }
        if parts.count >= 5 {
            guard parts[3].wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/) != nil,
                  parts[4].wholeMatch(of: /[a-zA-Z0-9_.-]{1,100}/) != nil,
                  ![".", ".."].contains(parts[4]) else { throw ComponentAdapterError.denied }
        }
        if parts.count == 9 {
            guard parts[5...6].allSatisfy({ $0.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,99}/) != nil }),
                  parts[7].wholeMatch(of: /dpl_[a-zA-Z0-9]{1,96}/) != nil,
                  parts[8].wholeMatch(of: /[a-f0-9]{40}/) != nil else { throw ComponentAdapterError.denied }
        }
        self.operation = operation
        resource = selector
        org = subject
        project = parts[1]
        environment = parts[2]
        mapping = Array(parts.dropFirst(3))

        func option(_ key: String) -> String? {
            guard let value = fields[key]?.stringValue, !value.isEmpty else { return nil }
            return value
        }
        let dayString = option("days") ?? "7", pageString = option("page") ?? "1"
        guard let days = Int(dayString), [1, 7, 14, 30].contains(days), String(days) == dayString,
              let page = Int(pageString), (1...20).contains(page), String(page) == pageString,
              Self.release(option("version")) == option("version"),
              operation != "detail" || Self.validID(option("id") ?? "") else { throw ComponentAdapterError.invalid }
        self.days = days
        self.page = page
        version = option("version")
        issue = option("id")
    }

    /// The user pins these targets in the resource grant. Only the exact
    /// release SHA can activate a link. Browser access remains independent.
    func association(release: String?) -> [String: CJ] {
        var result: [String: CJ] = ["association": .string("none")]
        guard let sha = Self.release(release)?.split(separator: "@").last.map(String.init),
              sha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return result }
        result["commit"] = .string(sha)
        guard mapping.count >= 2 else { return result }
        result["github"] = .string("https://github.com/\(mapping[0])/\(mapping[1])/commit/\(sha)")
        result["association"] = .string("commit")
        if mapping.count == 6, mapping[5] == sha {
            result["vercel"] = .string("https://vercel.com/\(mapping[2])/\(mapping[3])/\(mapping[4])")
            result["association"] = .string("deployment")
        }
        return result
    }
}
