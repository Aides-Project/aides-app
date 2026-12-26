import AidesCore
import Foundation

/// Flatten only selected scalar leaves. Paths below the same array element
/// share a row. Independent arrays never get joined by their numeric offsets.
struct ChatCardProjection {
    static let maxRows = 48
    static let maxBytes = 24 * 1024
    static let maxScalarBytes = 2048

    private(set) var rows = [[String:CJ]]()
    private(set) var records = [ChatCardRecord.Row?]()
    private(set) var partial: Bool
    let serviceStatus: String?

    /// An operation's validated route identifies service envelopes. Never infer
    /// one from a component field such as a timer's "paused" status.
    private static func hostStatus(_ result: CJ, execution: CJ?) -> String? {
        guard execution?["adapter"] == .string("host") else { return nil }
        switch execution?["capability"]?.stringValue {
        case "service", "account", "apple": return result["status"]?.stringValue
        default: return nil
        }
    }

    /// Never forward the provider's raw message or opaque page tokens.
    private static func notice(_ status: String?) -> String? {
        switch status {
        case "restricted", "rateLimited", "unavailable", "unsupported", "offline",
             "signInRequired", "expired", "paused", "disconnected", "credentialUnavailable",
             "noResources", "insufficientPermissions", "notConfigured", "notApproved":
            return status
        case "denied", "forbidden": return "restricted"
        case "unauthorized", "reauthorizationRequired": return "signInRequired"
        case "failed", "error", "timeout": return "unavailable"
        default: return nil
        }
    }

    private let gitPin: GitChatPin?
    private let dictionary: Bool
    private let documentSearch: Bool
    private var remaining = maxBytes
    private var groups = [String:Int]()
    private var visited = 0

    init(_ result: CJ, fields: [String], schema: CJ, collection: CJ? = nil, dictionary: Bool = false,
         gitPin: GitChatPin? = nil, documentSearch: Bool = false, execution: CJ? = nil) throws {
        self.documentSearch = documentSearch
        self.gitPin = gitPin
        self.dictionary = dictionary
        guard (1...12).contains(fields.count), fields.count == Set(fields).count else {
            throw ComponentAdapterError.invalid
        }
        let status = Self.hostStatus(result, execution: execution)
        serviceStatus = Self.notice(status)
        // Contacts returns its final numeric offset even on the last page.
        // Calendar and several other native adapters omit it on the last page.
        let cursor = result["next"]
        let nextPage = cursor?.stringValue?.isEmpty == false ||
            ((cursor?.intValue ?? 0) > 0 && result["hasMore"] != .bool(false) && result["more"] != .bool(false))
        partial = status == "partial" || serviceStatus != nil || nextPage
            || ["partial","truncated","hasMore","more","stale"].contains { result[$0] == .bool(true) }
            || (result["total"]?.intValue ?? 0) > (result["items"]?.arrayValue?.count ?? Int.max)
        var output = schema
        if let collection, var object = schema.objectValue, schema["type"] == .string("object"),
           schema["properties"]?["items"] == nil, schema["additionalProperties"] != .bool(false) {
            var properties = object["properties"]?.objectValue ?? [:]
            properties["items"] = .object(["type":.string("array"), "items":collection])
            object["properties"] = .object(properties)
            output = .object(object)
        }
        for field in fields {
            let path = field.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(path.count), path.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }) else {
                throw ComponentAdapterError.invalid
            }
            try collect(result, schema: output, path: path[...], field: field, group: "", row: nil, depth: 0)
        }
    }

    private mutating func collect(_ value: CJ, schema: CJ, path: ArraySlice<Substring>, field: String,
                                  group: String, row: ChatCardRecord.Row?, depth: Int) throws {
        guard depth <= 9 else { throw ComponentAdapterError.limit }
        visited += 1
        guard visited <= 4096, remaining > 0 else { partial = true; return }
        if schema["type"] == .string("array") {
            guard let array = value.arrayValue, let item = schema["items"] else { throw ComponentAdapterError.invalid }
            if array.count > Self.maxRows { partial = true }
            let prefix = field.split(separator: ".").dropLast(path.count).joined(separator: ".")
            for (index, element) in array.prefix(Self.maxRows).enumerated() {
                if visited >= 4096 || remaining <= 0 { partial = true; break }
                let identity = prefix == "items" && group.isEmpty ? ChatCardRecord.Row(element) : nil
                try collect(element, schema: item, path: path, field: field,
                            group: group + "/" + prefix + ":" + String(index), row: identity, depth: depth + 1)
            }
            return
        }
        if let next = path.first {
            let key = String(next)
            guard schema["type"] == .string("object"), value.objectValue != nil,
                  let property = schema["properties"]?[key] else { throw ComponentAdapterError.invalid }
            guard let child = value[key] else { return }
            // Credential-bearing keys are suppressed even for local inference.
            let probe = CJ.object([key:.bool(true)])
            if key == "path", path.count == 1, let gitPin {
                try gitPin.checkPath(child, field: field)
            } else {
                guard try AgentProjection.publicResult(probe) == probe else { throw ComponentAdapterError.denied }
            }
            try collect(child, schema: property, path: path.dropFirst(), field: field,
                        group: group, row: row, depth: depth + 1)
            return
        }
        let excluded: Set<String> = ["credential","resource","account","dataset","reference","attachment"]
        guard !excluded.contains(schema["format"]?.text ?? ""), value.objectValue == nil,
              value.arrayValue == nil else { throw ComponentAdapterError.denied }
        guard value != .null else { return }
        try ComponentSchema.check(value, schema)
        // Screen the entire value before shortening, including the omitted suffix.
        guard try AgentProjection.publicResult(value) == value else { partial = true; return }
        var display = value
        // The bounded system definition is a single verbatim field in an
        // origin-only card. Keep it within the same overall byte budget.
        let limitBytes = dictionary && field == "definition" ? Self.maxBytes - 1024 : Self.maxScalarBytes
        if let text = value.stringValue, text.utf8.count > limitBytes {
            partial = true
            // A document hit is display-only. Its copy identity does not
            // turn a clipped excerpt into an editable record snapshot.
            let excerpt = documentSearch && field == "items.text"
            guard row == nil || excerpt, schema["format"] == nil else { return }
            var prefix = ""
            let limit = limitBytes - "…".utf8.count
            for character in text {
                guard prefix.utf8.count + character.utf8.count <= limit else { break }
                prefix.append(character)
            }
            guard !prefix.isEmpty else { return }
            display = .string(prefix + "…")
        }
        let cost = try JSONEncoder.sortedComponent(display).count + field.utf8.count + 8
        guard cost <= remaining else { partial = true; return }
        let index = groups[group] ?? rows.count
        guard index < Self.maxRows else { partial = true; return }
        if index == rows.count {
            groups[group] = index
            rows.append([:])
            records.append(row)
        }
        remaining -= cost
        rows[index][field] = display
    }
}
