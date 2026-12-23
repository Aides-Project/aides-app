import AidesCore
import CryptoKit
import Foundation

struct ContactSource: Sendable, Equatable {
    let identifier: String
    let name: String
    let kind: String

    static let operations = ["search", "get", "duplicates", "create", "update"]

    static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data("\(part.utf8.count):".utf8))
            hash.update(data: Data(part.utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    func reference(_ call: AppleInvocation, actions: [String]) -> String {
        let mask = Self.operations.map { actions.contains($0) ? "1" : "0" }.joined()
        let scope = [call.workspace, call.target, call.area, call.installation, call.binding, call.generation]
        return mask + "." + Self.digest(scope.map(\.uuidString) + [
            call.component, call.profile, mask, identifier, name, kind
        ])
    }

    func permits(_ call: AppleInvocation) -> Bool {
        let actions = zip(Self.operations, call.resource).compactMap { $1 == "1" ? $0 : nil }
        return actions.contains(call.operation) && reference(call, actions: actions) == call.resource
    }
}

enum ContactField: String, Sendable {
    case name, email, phone
}

struct ContactDraft: Sendable {
    var givenName: String?
    var familyName: String?
    var organization: String?
    var email: String?
    var phone: String?

    var values: [String] { [givenName, familyName, organization, email, phone].map { $0 ?? "" } }

    static func validEmail(_ value: String) -> Bool {
        // A single bare address only. No display names, headers, recipient lists or mailto URLs.
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard value.utf8.count <= 254, parts.count == 2, parts[0].utf8.count <= 64,
              !parts[0].contains(".."), !parts[0].hasPrefix("."), !parts[0].hasSuffix("."),
              parts[0].wholeMatch(of: /[a-zA-Z0-9.!#$%&'*+_=^~-]+/) != nil else { return false }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy {
            (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                && $0.wholeMatch(of: /[a-zA-Z0-9-]+/) != nil
        }
    }

    static func validPhone(_ value: String) -> Bool {
        value.utf8.count <= 64 && value.wholeMatch(of: /\+?[0-9 ()\-.]+/) != nil
            && value.filter(\.isNumber).count >= 3
    }
}

struct ContactPage: Sendable {
    let offset: Int
    let limit: Int

    func output(_ items: [ComponentJSON], more: Bool, extra: [String: ComponentJSON] = [:]) -> ComponentJSON {
        var result = extra
        result["items"] = .array(items)
        result["hasMore"] = .bool(more)
        result["next"] = .number(Double(offset + items.count))
        return .object(result)
    }
}

enum ContactOperation: Sendable {
    case search(String, ContactPage)
    case duplicates(ContactDraft, ContactPage)
    case get(String, ContactField, ContactPage)
    case create(ContactDraft, review: String, separate: Bool)
    case update(String, name: String, field: ContactField, revision: String, entry: String?,
                previous: String?, changes: ContactDraft)

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.contacts", !call.authorization,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.accepts(input: call.input),
              route.requiresApproval == call.mutation, !call.mutation || call.approver != nil,
              let input = call.input.objectValue else { throw AppleFailure.unauthorized }

        func only(_ allowed: Set<String>) throws {
            guard allowed.isSuperset(of: input.keys) else { throw AppleFailure.invalid }
        }
        func text(_ key: String, _ limit: Int = 128, optional: Bool = false) throws -> String {
            if optional && input[key] == nil { return "" }
            guard let value = input[key]?.stringValue, value.utf8.count <= limit,
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  (optional && value.isEmpty) || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw AppleFailure.invalid }
            return value
        }
        func optional(_ key: String, _ limit: Int) throws -> String? {
            let value = try text(key, limit, optional: true)
            return value.isEmpty ? nil : value
        }
        func page() throws -> ContactPage {
            guard let offset = (input["offset"] ?? .number(0)).intValue, (0...10_000).contains(offset),
                  let limit = (input["limit"] ?? .number(20)).intValue, (1...50).contains(limit)
            else { throw AppleFailure.invalid }
            return ContactPage(offset: offset, limit: limit)
        }
        func draft() throws -> ContactDraft {
            let item = try ContactDraft(givenName: optional("givenName", 128), familyName: optional("familyName", 128),
                                        organization: optional("organization", 256), email: optional("email", 254),
                                        phone: optional("phone", 64))
            guard item.givenName != nil || item.familyName != nil || item.organization != nil,
                  item.email.map(ContactDraft.validEmail) != false, item.phone.map(ContactDraft.validPhone) != false
            else { throw AppleFailure.invalid }
            return item
        }
        func field() throws -> ContactField {
            guard let field = try ContactField(rawValue: text("field")) else { throw AppleFailure.invalid }
            return field
        }

        let fields: Set<String> = ["givenName", "familyName", "organization"]
        switch call.operation {
        case "search":
            try only(["query", "offset", "limit"])
            self = try .search(text("query"), page())
        case "get":
            try only(["id", "field", "offset", "limit"])
            self = try .get(text("id"), field(), page())
        case "duplicates":
            try only(fields.union(["email", "phone", "offset", "limit"]))
            self = try .duplicates(draft(), page())
        case "create":
            try only(fields.union(["email", "phone", "review", "separate"]))
            guard let separate = (input["separate"] ?? .bool(false)).boolValue else { throw AppleFailure.invalid }
            self = try .create(draft(), review: text("review"), separate: separate)
        case "update":
            let base: Set<String> = ["id", "selectedName", "field", "revision"]
            let kind = try field()
            var entry: String?, previous: String?
            var changes = ContactDraft()
            switch kind {
            case .name:
                try only(base.union(fields))
                changes = try draft()
            case .email, .phone:
                try only(base.union(["entry", "previous", "value"]))
                if input["entry"] != nil || input["previous"] != nil {
                    entry = try text("entry")
                    previous = try text("previous", 512)
                }
                let value = try text("value", 254)
                if kind == .email, ContactDraft.validEmail(value) { changes.email = value }
                else if kind == .phone, ContactDraft.validPhone(value) { changes.phone = value }
                else { throw AppleFailure.invalid }
            }
            self = try .update(text("id"), name: text("selectedName", 1024), field: kind, revision: text("revision"),
                               entry: entry, previous: previous, changes: changes)
        default: throw AppleFailure.unsupported
        }
    }
}

/// The trusted handoff UI re-runs get for the original binding and page.
/// Callers must separately authorize the destination. Nothing here sends mail.
enum ContactHandoff {
    static func selectedEmail(from fresh: ComponentJSON, contact: String, revision: String,
                              entry: String, expected: String) throws -> String {
        guard !contact.isEmpty, !revision.isEmpty, !entry.isEmpty, fresh["field"] == .string("email"),
              fresh["contact"]?["id"] == .string(contact), fresh["revision"] == .string(revision),
              let matches = fresh["items"]?.arrayValue?.filter({ $0["id"] == .string(entry) }),
              matches.count == 1, matches[0]["value"] == .string(expected), ContactDraft.validEmail(expected)
        else { throw AppleFailure.conflict }
        return expected
    }
}
