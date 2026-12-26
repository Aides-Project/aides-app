import AidesCore
import Foundation

extension ComponentAdapterHost {
    /// Each invocation negotiates a fresh session. No server-initiated requests
    /// (sampling, roots, elicitation) or replacement tools are accepted.
    func mcp(_ execution: ComponentJSON, input: ComponentJSON, effects: Set<String>) async throws -> ComponentJSON {
        let version = "2025-06-18"
        let program = execution["program"]?.stringValue
        guard let tool = execution["tool"]?.stringValue, let pin = execution["schemaDigest"]?.stringValue,
              resource["schemaDigest"] == .string(pin), !tool.isEmpty,
              (execution["url"] == nil) == (program != nil) else { throw ComponentAdapterError.denied }
        let args = try fields(execution.adapterStrings("arguments"), input)
        let write = !effects.isDisjoint(with: ["create","update","delete","send"])
        if !write { try Self.require(effects, ["read"]) }
        guard let program else {
            try Self.require(effects, ["outbound"])
            let url = try endpoint(execution,input)
            let client = RemoteMCPClient(exchange: { request, mutation in
                guard request.url == url else { throw ComponentAdapterError.denied }
                return try await deliver(request,write:mutation,mcp:true)
            }, check: { try await recheck(execution) })
            // Legacy tool pins do not include a host-authored retry policy.
            return try await client.call(url:url,tool:tool,schemaDigest:pin,arguments:args,write:write,retryReads:false)
        }
        let child: ComponentProcess
        var temporaryBinary: URL?
        defer { if let file = temporaryBinary { unlink(file.path); rmdir(file.deletingLastPathComponent().path) } }
        try Self.require(effects, ["execute"])
        guard resource["program"] == .string(program),
              let digest = resource["programDigest"]?.stringValue else { throw ComponentAdapterError.denied }
        guard let bytes = try? localMCPProgram(program), Self.digest(bytes) == digest else {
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
        defer { child.finish() }
        func rpc(_ id: Int?, _ method: String, _ params: ComponentJSON) async throws -> ComponentJSON {
            var body: [String:ComponentJSON] = ["jsonrpc":.string("2.0"),"method":.string(method),"params":params]
            if let id { body["id"] = .number(Double(id)) }
            let message: ComponentJSON = .object(body)
            try await recheck(message)
            _ = try withDirectory { _ in () }
            try await child.write(message)
            if id == nil { return .null }
            let data = try await child.receive(line:true)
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
        do {
            return try await rpc(3, "tools/call", .object(["name":.string(tool),"arguments":.object(args)]))
        } catch {
            if write { throw ComponentAdapterError.unknown }
            throw error
        }
    }
}

extension ComponentAdapterHost {
    /// Only a user-selected directory and a manifest-declared leaf can supply
    /// a local server. Reject scripts and quarantined downloads before copying.
    func localMCPProgram(_ name: String) throws -> Data {
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,127}/) != nil,
              (try? ChatAttachmentFiles.validate(name:name)) != nil else { throw ComponentAdapterError.denied }
        return try withDirectory { root in
            let fd = openat(root,name,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw ComponentAdapterError.denied }
            let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer { try? file.close() }
            var metadata = stat()
            guard fstat(fd,&metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_nlink == 1, metadata.st_size <= 32 << 20, metadata.st_mode & 0o111 != 0,
                  metadata.st_mode & 0o022 == 0,
                  fgetxattr(fd,"com.apple.quarantine",nil,0,0,0) == -1, errno == ENOATTR,
                  let bytes = try file.read(upToCount:(32 << 20) + 1), metadata.st_size == bytes.count,
                  bytes.starts(with:[0xcf,0xfa,0xed,0xfe]) || bytes.starts(with:[0xca,0xfe,0xba,0xbe])
            else { throw ComponentAdapterError.denied }
            return bytes
        }
    }
}
