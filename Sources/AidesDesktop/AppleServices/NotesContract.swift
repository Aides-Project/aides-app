import AidesCore
import CryptoKit
import Foundation

struct NotesInput: Sendable {
    let call: AppleInvocation
    private let fields: [String: ComponentJSON]
    var offset: Int { fields["offset"]?.intValue ?? 0 }
    var limit: Int { fields["limit"]?.intValue ?? 10 }
    var query: String { fields["query"]?.stringValue ?? "" }
    var id: String { fields["id"]?.stringValue ?? "" }
    var revision: String { fields["revision"]?.stringValue ?? "" }
    var title: String { fields["currentTitle"]?.stringValue ?? "" }
    var text: String { NotesText.normalize(fields["text"]?.stringValue ?? "") }

    init(_ call: AppleInvocation) throws {
        guard !call.authorization, call.profile == "apple.notes", !call.resource.isEmpty,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), call.mutation == route.requiresApproval,
              !call.mutation || call.approver != nil, route.accepts(input: call.input),
              let fields = call.input.objectValue else { throw AppleFailure.unauthorized }
        self.call = call
        self.fields = fields
        let keys = Set(fields.keys)
        for (key, value) in fields {
            if ["offset", "limit"].contains(key) {
                guard value.intValue != nil else { throw AppleFailure.invalid }
            } else if value.stringValue == nil { throw AppleFailure.invalid }
        }
        switch call.operation {
        case "list", "search":
            let page = keys.subtracting(["limit", "offset"])
            guard page == (call.operation == "list" ? [] : ["query"]),
                  (0...1_000_000).contains(offset), (1...25).contains(limit),
                  query.utf8.count <= 256, !query.utf8.contains(0) else { throw AppleFailure.invalid }
        case "get": guard keys == ["id"] else { throw AppleFailure.invalid }
        case "open": guard keys == ["id", "currentTitle"] else { throw AppleFailure.invalid }
        case "create": guard keys == ["text"] else { throw AppleFailure.invalid }
        case "update", "append":
            guard keys == ["id", "currentTitle", "revision", "text"],
                  revision.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw AppleFailure.invalid }
        default: throw AppleFailure.unsupported
        }
        if keys.contains("id") {
            guard (1...1024).contains(id.utf8.count), title.utf8.count <= 1024 else { throw AppleFailure.invalid }
        }
        if keys.contains("text") {
            guard let raw = fields["text"]?.stringValue, raw.utf8.count <= NotesText.limit,
                  NotesText.accepts(text) else { throw AppleFailure.invalid }
        }
    }
}

/// No names, system identifiers, or parallel note index in the workspace.
/// Only this Mac can resolve a grant, and only under its original binding.
struct NotesScope: Codable, Equatable, Sendable {
    let account: String
    let folders: [String]
    let labelDigest: String
    let actions: Set<String>
    let project: UUID?
}

struct NotesHandles: Sendable {
    let key: SymmetricKey

    func resource(_ scope: NotesScope, for call: AppleInvocation) throws -> String {
        try seal(JSONEncoder().encode(scope), context: context(call))
    }

    func scope(_ call: AppleInvocation) throws -> NotesScope {
        let data = try open(call.resource, context: context(call))
        guard let value = try? JSONDecoder().decode(NotesScope.self, from: data),
              value.actions.contains(call.operation), !value.folders.isEmpty,
              value.project == nil || value.project == call.project else { throw AppleFailure.revoked }
        return value
    }

    func handle(_ id: String, for call: AppleInvocation) throws -> String {
        try seal(Data(id.utf8), context: Data(("note:" + call.resource).utf8))
    }

    func nativeID(_ input: NotesInput) throws -> String {
        let data = try open(input.id, context: Data(("note:" + input.call.resource).utf8))
        guard let id = String(data: data, encoding: .utf8), !id.isEmpty else { throw AppleFailure.revoked }
        return id
    }

    private func context(_ call: AppleInvocation) throws -> Data {
        try JSONEncoder().encode([call.profile, call.workspace.uuidString, call.target.uuidString,
                                  call.area.uuidString, call.component, call.installation.uuidString,
                                  call.binding.uuidString, call.generation.uuidString])
    }

    private func seal(_ data: Data, context: Data) throws -> String {
        guard let bytes = try AES.GCM.seal(data, using: key, authenticating: context).combined,
              bytes.count <= 768 else { throw AppleFailure.tooLarge }
        return bytes.base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
    }

    private func open(_ handle: String, context: Data) throws -> Data {
        let base64 = handle.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        guard handle.utf8.count <= 1024, !handle.contains("/"), !handle.contains("+"),
              let bytes = Data(base64Encoded: base64), bytes.base64EncodedString() == base64,
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let value = try? AES.GCM.open(box, using: key, authenticating: context) else {
            throw AppleFailure.revoked
        }
        return value
    }

    static func digest(_ values: [String]) throws -> String {
        SHA256.hash(data: try JSONEncoder().encode(values)).map { String(format: "%02x", $0) }.joined()
    }
}

enum NotesText {
    static let limit = 65_536

    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func accepts(_ text: String) -> Bool {
        text.utf8.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        text.unicodeScalars.allSatisfy {
            $0 == "\n" || $0 == "\t" || ($0.properties.generalCategory != .control && $0.value != 0xfffc)
        }
    }

    static func prefix(_ value: String, bytes: Int) -> String {
        if value.utf8.count <= bytes { return value }
        var end = value.utf8.index(value.startIndex, offsetBy: bytes)
        while end.samePosition(in: value.unicodeScalars) == nil { end = value.utf8.index(before: end) }
        return String(value.unicodeScalars[..<end])
    }

    /// Emit text nodes only. No user-controlled attributes or markup.
    /// Match literal scalars even when a combining mark follows punctuation.
    static func html(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            let escaped = line.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
                .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
                .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
                .replacingOccurrences(of: "\t", with: "&#9;", options: .literal)
            return "<div>" + (line.isEmpty ? "<br>" : escaped) + "</div>"
        }.joined()
    }

    /// Permit only plain paragraphs or line breaks. Never import HTML into
    /// WebKit, NSAttributedString or an XML parser, even for a read-only view.
    static func simple(html: String, text: String) -> Bool {
        guard accepts(text), html.utf8.count <= 524_288 else { return false }
        var rest = html[...]
        var paragraph: String?
        var result = ""
        var newLine = false
        while !rest.isEmpty {
            if rest.first == "<" {
                guard let end = rest.firstIndex(of: ">") else { return false }
                let tag = rest[...end]
                rest = rest[rest.index(after: end)...]
                switch tag {
                case "<div>", "<p>":
                    guard paragraph == nil else { return false }
                    if newLine { result += "\n" }
                    newLine = false
                    paragraph = tag == "<div>" ? "</div>" : "</p>"
                case "</div>", "</p>":
                    guard String(tag) == paragraph else { return false }
                    paragraph = nil
                    newLine = true
                case "<br>", "<br/>", "<br />":
                    if paragraph == nil || !rest.hasPrefix(paragraph ?? "") { result += "\n" }
                default: return false
                }
            } else {
                let end = rest.firstIndex(of: "<") ?? rest.endIndex
                let chunk = String(rest[..<end])
                rest = rest[end...]
                if paragraph == nil && newLine && chunk.allSatisfy(\.isWhitespace) { continue }
                if newLine { result += "\n"; newLine = false }
                result += chunk.replacingOccurrences(of: "&lt;", with: "<", options: .literal)
                    .replacingOccurrences(of: "&gt;", with: ">", options: .literal)
                    .replacingOccurrences(of: "&quot;", with: "\"", options: .literal)
                    .replacingOccurrences(of: "&#39;", with: "'", options: .literal)
                    .replacingOccurrences(of: "&#9;", with: "\t", options: .literal)
                    .replacingOccurrences(of: "&amp;", with: "&", options: .literal)
            }
        }
        return paragraph == nil && (result == text || (newLine && result + "\n" == text))
    }
}
