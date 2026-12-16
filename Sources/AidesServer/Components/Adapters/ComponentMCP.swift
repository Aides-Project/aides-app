import AidesCore
import Foundation

extension ComponentAdapterHost {
    /// Each invocation negotiates a fresh session. No server-initiated requests
    /// (sampling, roots, elicitation), auto-reconnects or replacement tool calls.
    func mcp(_ execution: ComponentJSON, input: ComponentJSON, effects: Set<String>) async throws -> ComponentJSON {
        let version = "2025-06-18"
        let program = execution["program"]?.stringValue
        guard let tool = execution["tool"]?.stringValue, let pin = execution["schemaDigest"]?.stringValue,
              resource["schemaDigest"] == .string(pin), !tool.isEmpty,
              (execution["url"] == nil) == (program != nil) else { throw ComponentAdapterError.denied }
        let url: URL?, child: ComponentProcess?
        var temporaryBinary: URL?
        defer { if let file = temporaryBinary { unlink(file.path); rmdir(file.deletingLastPathComponent().path) } }
        if let program {
            try Self.require(effects, ["execute"])
            guard resource["program"] == .string(program), program.hasPrefix("/"),
                  !program.contains("\0"), let digest = resource["programDigest"]?.stringValue else {
                throw ComponentAdapterError.denied
            }
            let binary = URL(fileURLWithPath: program)
            guard let bytes = try? ChatAttachmentFiles.read(binary.lastPathComponent, in: binary.deletingLastPathComponent(),
                                                           maximumBytes: 32 << 20), Self.digest(bytes) == digest else {
                throw ComponentAdapterError.conflict
            }
            // Execute only the measured bytes, even if the bound path changes.
            let work = URL(fileURLWithPath: "/private/tmp/aides-mcp-" + UUID().uuidString, isDirectory: true)
            guard mkdir(work.path, 0o700) == 0 else { throw ComponentAdapterError.unavailable }
            let executable = work.appendingPathComponent("tool")
            temporaryBinary = executable
            try bytes.write(to: executable, options: [.withoutOverwriting])
            guard chmod(executable.path, 0o500) == 0 else { throw ComponentAdapterError.unavailable }
            try await recheck(.object(["programDigest":.string(digest)]))
            child = try ComponentProcess(program: executable.path)
            url = nil
        } else {
            try Self.require(effects, ["outbound"])
            url = try endpoint(execution, input)
            child = nil
        }
        defer { child?.finish() }
        var session: String?
        func rpc(_ id: Int?, _ method: String, _ params: ComponentJSON, write: Bool = false) async throws -> ComponentJSON {
            var body: [String:ComponentJSON] = ["jsonrpc":.string("2.0"),"method":.string(method),"params":params]
            if let id { body["id"] = .number(Double(id)) }
            let message: ComponentJSON = .object(body)
            try await recheck(message)
            let data: Data
            if let child {
                try await child.write(message)
                if id == nil { return .null }
                data = try await child.receive(line: true)
            } else if let url {
                var request = URLRequest(url:url, timeoutInterval: 10)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField:"Content-Type")
                request.setValue("application/json, text/event-stream", forHTTPHeaderField:"Accept")
                request.setValue(version, forHTTPHeaderField:"MCP-Protocol-Version")
                request.setValue(session, forHTTPHeaderField:"Mcp-Session-Id")
                request.httpBody = try JSONEncoder().encode(message)
                let (bytes, response) = try await deliver(request, write: write, notification: id == nil)
                if id == nil {
                    guard bytes.isEmpty else { throw ComponentAdapterError.invalid }
                    return .null
                }
                if id == 1, let token = response.value(forHTTPHeaderField:"Mcp-Session-Id") {
                    guard !token.isEmpty, token.utf8.count < 512, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                        throw ComponentAdapterError.invalid
                    }
                    session = token
                }
                switch response.mimeType {
                case "application/json": data = bytes
                case "text/event-stream":
                    let replies = String(decoding:bytes, as:UTF8.self).split(whereSeparator: \.isNewline)
                        .filter { $0.hasPrefix("data:") }
                    guard replies.count == 1 else { throw ComponentAdapterError.invalid }
                    data = Data(replies[0].dropFirst(5).utf8)
                default: throw ComponentAdapterError.invalid
                }
                if let session, data.range(of: Data(session.utf8)) != nil { throw ComponentAdapterError.denied }
            } else { throw ComponentAdapterError.unavailable }
            guard let response = try? JSONDecoder().decode(ComponentJSON.self, from:data),
                  response["jsonrpc"] == .string("2.0"), response["id"]?.intValue == id,
                  let result = response["result"], result.objectValue != nil,
                  response["error"] == nil, result["isError"] != .bool(true) else { throw ComponentAdapterError.failed }
            try await recheck(message)
            return result
        }
        let handshake = try await rpc(1, "initialize", .object([
            "protocolVersion":.string(version), "capabilities":.object([:]),
            "clientInfo":.object(["name":.string("Aides"), "version":.string("1")])
        ]))
        guard handshake["protocolVersion"] == .string(version), handshake["capabilities"]?["tools"] != nil else {
            throw ComponentAdapterError.unavailable
        }
        _ = try await rpc(nil, "notifications/initialized", .object([:]))
        let discovery = try await rpc(2, "tools/list", .object([:]))
        guard discovery["nextCursor"] == nil, let tools = discovery["tools"]?.arrayValue,
              tools.filter({ $0["name"] == .string(tool) }).count == 1,
              let descriptor = tools.first(where: { $0["name"] == .string(tool) }),
              try Self.digest(JSONEncoder.sortedComponent(descriptor)) == pin else { throw ComponentAdapterError.conflict }
        let args = try fields(execution.adapterStrings("arguments"), input)
        let write = !effects.isDisjoint(with: ["create","update","delete"])
        if !write { try Self.require(effects, ["read"]) }
        do {
            return try await rpc(3, "tools/call", .object(["name":.string(tool),"arguments":.object(args)]), write:write)
        } catch {
            if write { throw ComponentAdapterError.unknown }
            throw error
        }
    }
}
