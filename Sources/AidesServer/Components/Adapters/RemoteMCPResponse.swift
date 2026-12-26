import AidesCore
import Foundation

/// Parse POST replies, not a general event subscription. No reconnect URLs,
/// event ids, retry instructions or server-initiated RPCs enter the client.
struct RemoteMCPResponse {
    static let limit = 1 << 20
    private var remaining = limit
    private var line = Data()
    private var payload = Data()
    private var previousCR = false
    private var reply: CJ?
    private var events = 0
    private let stream: Bool

    init(mime: String?) throws {
        guard mime == "text/event-stream" || mime == "application/json" else { throw ComponentAdapterError.invalid }
        stream = mime == "text/event-stream"
    }

    mutating func feed(_ bytes: Data) throws {
        guard bytes.count <= remaining else { throw ComponentAdapterError.limit }
        remaining -= bytes.count
        if !stream { payload.append(bytes); return }
        for byte in bytes {
            if byte == 10 && previousCR { previousCR = false; continue }
            previousCR = byte == 13
            if byte == 10 || previousCR {
                try consumeLine()
                line.removeAll(keepingCapacity:true)
            } else {
                line.append(byte)
            }
        }
    }

    private mutating func consumeLine() throws {
        guard let text = String(data:line,encoding:.utf8) else { throw ComponentAdapterError.invalid }
        if text.isEmpty {
            guard !payload.isEmpty else { return }
            events += 1
            guard events <= 64 else { throw ComponentAdapterError.limit }
            payload.removeLast() // final LF joining data lines
            if !payload.isEmpty { try accept(payload) }
            payload.removeAll(keepingCapacity:true)
        } else if text.hasPrefix("data:") {
            let body = text.dropFirst(5)
            payload.append(contentsOf:(body.first == " " ? body.dropFirst() : body).utf8)
            payload.append(10)
        } else if !text.hasPrefix(":") && !text.hasPrefix("id:") && !text.hasPrefix("retry:") && text != "event: message" && text != "event:message" {
            throw ComponentAdapterError.invalid
        }
    }

    private mutating func accept(_ bytes: Data) throws {
        guard reply == nil,
              let message = try? ComponentJSONDocument.decode(bytes,path:"mcp",maxDepth:24),
              message["jsonrpc"] == .string("2.0") else { throw ComponentAdapterError.invalid }
        if let method = message["method"] {
            // Never dispatch unsolicited server requests. Do not log even
            // innocuous notifications, as they may contain private tool data.
            guard stream, message["id"] == nil, message["error"] == nil, message["result"] == nil,
                  method == .string("notifications/message") else { throw ComponentAdapterError.denied }
            return
        }
        guard message["id"]?.intValue != nil, message["params"] == nil else { throw ComponentAdapterError.invalid }
        reply = message
    }

    mutating func finish() throws -> CJ {
        if !stream { try accept(payload) }
        guard let reply, !stream || (line.isEmpty && payload.isEmpty) else { throw ComponentAdapterError.invalid }
        return reply
    }

    static func decode(_ bytes: Data, mime: String?, excluding secrets: [String]) throws -> CJ {
        var parser = try Self(mime:mime)
        try parser.feed(bytes)
        let reply = try parser.finish()
        guard !secrets.contains(where:{ reply.containsCredential($0) }) else { throw ComponentAdapterError.denied }
        return reply
    }
}

enum RemoteMCPTool {
    /// Keep schemas within the checked subset. Never silently ignore a new
    /// constraint, resolve a remote reference, or execute a server regex.
    static func validate(_ schema: CJ, depth: Int = 0) throws {
        let invalid = ComponentAdapterError.invalid
        guard depth < 12, let members = schema.objectValue else { throw invalid }
        var allowed: Set<String> = ["title","description","default","$schema","examples"]
        if let union = schema["anyOf"] {
            guard depth > 0, let branches = union.arrayValue, (1...8).contains(branches.count),
                  allowed.union(["anyOf"]).isSuperset(of:members.keys) else { throw invalid }
            for branch in branches { try validate(branch,depth:depth + 1) }
            return
        }
        guard let type = schema["type"]?.stringValue, depth != 0 || type == "object" else { throw invalid }
        allowed.formUnion(["type","enum"])
        if let values = schema["enum"] { guard values.arrayValue?.isEmpty == false else { throw invalid } }
        switch type {
        case "object":
            allowed.formUnion(["properties","required","additionalProperties"])
            if let required = schema["required"] {
                guard let names = required.arrayValue, names.allSatisfy({ $0.stringValue != nil }) else { throw invalid }
            }
            if let additional = schema["additionalProperties"], additional.boolValue == nil { throw invalid }
            if let properties = schema["properties"] {
                guard let fields = properties.objectValue, fields.count <= 128 else { throw invalid }
                let required = Set(schema["required"]?.strings ?? [])
                for (name,field) in fields {
                    // Some device servers expose an unused optional field
                    // without a type. Keep it pinned but never send a value.
                    if field == .object([:]), !required.contains(name) { continue }
                    try validate(field,depth:depth + 1)
                }
            }
        case "array":
            allowed.formUnion(["items","minItems","maxItems"])
            guard let item = schema["items"] else { throw invalid }
            try validate(item,depth:depth + 1)
        case "string":
            allowed.formUnion(["minLength","maxLength","format"])
            if let format = schema["format"] {
                guard ["uuid","date","date-time"].contains(format.stringValue ?? "") else { throw invalid }
            }
        case "integer","number":
            allowed.formUnion(["minimum","maximum"])
            for key in ["minimum","maximum"] where schema[key] != nil {
                guard case .number = schema[key] else { throw invalid }
            }
        case "boolean","null": break
        default: throw invalid
        }
        for key in ["minLength","maxLength","minItems","maxItems"] where schema[key] != nil {
            guard let value = schema[key]?.intValue, value >= 0 else { throw invalid }
        }
        guard allowed.isSuperset(of:members.keys) else { throw invalid }
    }

    static func check(_ value: CJ, schema: CJ) throws {
        let invalid = ComponentAdapterError.invalid
        guard schema != .object([:]) else { throw invalid }
        if let branches = schema["anyOf"]?.arrayValue {
            guard branches.contains(where:{ (try? check(value,schema:$0)) != nil }) else { throw invalid }
            return
        }
        if let choices = schema["enum"]?.arrayValue, !choices.contains(value) { throw invalid }
        switch schema["type"] {
        case .string("object"):
            guard let object = value.objectValue, object.count <= 128,
                  Set(schema["required"]?.strings ?? []).isSubset(of:object.keys) else { throw invalid }
            for (key,member) in object {
                if let property = schema["properties"]?[key] { try check(member,schema:property) }
                else if schema["additionalProperties"] != .bool(true) { throw invalid }
            }
        case .string("array"):
            guard let values = value.arrayValue, let item = schema["items"],
                  values.count >= (schema["minItems"]?.intValue ?? 0),
                  values.count <= min(10000,schema["maxItems"]?.intValue ?? 10000) else { throw invalid }
            for member in values { try check(member,schema:item) }
        default:
            do { try ComponentSchema.check(value,schema) }
            catch { throw invalid }
        }
    }

    static func output(_ result: CJ, schema: CJ?) throws -> CJ {
        guard result["isError"] == nil || result["isError"] == .bool(false) else { throw ComponentAdapterError.failed }
        var output: [String:CJ] = [:]
        if let schema {
            guard let object = result["structuredContent"], object.objectValue != nil else { throw ComponentAdapterError.invalid }
            try check(object,schema:schema)
            output["structuredContent"] = object
        }
        // Unreviewed structuredContent and protocol metadata never leave
        // this boundary. Some servers send them alongside legacy text.
        if let content = result["content"] {
            guard let items = content.arrayValue, items.count <= 512 else { throw ComponentAdapterError.invalid }
            output["content"] = .array(try items.map { item in
                guard item["type"] == .string("text"), let text = item["text"]?.stringValue else {
                    throw ComponentAdapterError.invalid
                }
                return .object(["type":.string("text"),"text":.string(text)])
            })
        }
        guard !output.isEmpty else { throw ComponentAdapterError.invalid }
        return .object(output)
    }
}
