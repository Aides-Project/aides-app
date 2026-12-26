import AidesCore
import Foundation
import os

/// One operation, one fixed endpoint and one reviewed descriptor. The host
/// supplies the authenticated exchange and the live grant check. Neither is
/// constructible by a component or by a discovery response.
struct RemoteMCPClient: Sendable {
    let exchange: @Sendable (URLRequest, Bool) async throws -> (Data,HTTPURLResponse)
    let check: @Sendable () async throws -> Void

    private static let inFlight = OSAllocatedUnfairLock(initialState:0)
    private static let versions = ["2025-11-25","2025-06-18","2025-03-26"]
    private enum Interruption: Error { case lost }

    func call(url: URL, tool: String, schemaDigest: String, arguments: [String:CJ], write: Bool,
              retryReads: Bool = true) async throws -> CJ {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.fragment == nil,
              let host = url.host?.lowercased(), !host.hasSuffix("."), !host.isEmpty,
              !GoogleDriveContract.reserves(url.absoluteString), host != "gmail.googleapis.com",
              !WorkspaceMCPClient.excludesGenericTransport(host:host),
              tool.wholeMatch(of: /[a-zA-Z0-9_\-.]{1,128}/) != nil,
              schemaDigest.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.denied }
        try Self.inFlight.withLock {
            guard $0 < 8 else { throw ComponentAdapterError.limit }
            $0 += 1
        }
        defer { Self.inFlight.withLock { $0 -= 1 } }
        let deadline = ContinuousClock.now + .seconds(30)
        for attempt in 0...1 {
            try Task.checkCancellation()
            do {
                return try await invoke(url:url,tool:tool,pin:schemaDigest,arguments:arguments,write:write,deadline:deadline)
            } catch Interruption.lost {
                guard retryReads, !write, attempt == 0 else { throw ComponentAdapterError.unavailable }
                try await check()
                try await Task.sleep(for:.milliseconds(100))
            }
        }
        throw ComponentAdapterError.unavailable
    }

    /// Bound the complete request, including slow event streams whose idle
    /// timeout would otherwise be reset by each incoming frame.
    private func send(_ request: URLRequest, mutation: Bool, deadline: ContinuousClock.Instant) async throws -> (Data,HTTPURLResponse) {
        let end = min(deadline,ContinuousClock.now + .seconds(request.timeoutInterval))
        return try await withThrowingTaskGroup(of:(Data,HTTPURLResponse).self) { group in
            group.addTask {
                try Task.checkCancellation()
                guard ContinuousClock.now < end else { throw ServiceTransportError.timeout }
                return try await exchange(request,mutation)
            }
            group.addTask {
                try await Task.sleep(until:end,clock:.continuous)
                throw ServiceTransportError.timeout
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    private struct Session {
        let url: URL
        var version: String?
        var token: String?
        var pending: Int?
        var dispatched = false
        var budget = 4 << 20

        func request(_ method: String?, id: Int? = nil, params: CJ = .object([:])) throws -> URLRequest {
            var request = URLRequest(url:url,timeoutInterval:method == nil || method == "notifications/cancelled" ? 2 : 10)
            request.setValue(version,forHTTPHeaderField:"MCP-Protocol-Version")
            request.setValue(token,forHTTPHeaderField:"Mcp-Session-Id")
            request.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
            guard let method else { request.httpMethod = "DELETE"; return request }
            var fields: [String:CJ] = ["jsonrpc":.string("2.0"),"method":.string(method),"params":params]
            if let id { fields["id"] = .number(Double(id)) }
            let body = try JSONEncoder.sortedComponent(.object(fields))
            guard body.count <= 256 << 10 else { throw ComponentAdapterError.limit }
            request.httpMethod = "POST"
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = body
            return request
        }
    }

    private func invoke(url: URL, tool: String, pin: String, arguments: [String:CJ], write: Bool,
                        deadline: ContinuousClock.Instant) async throws -> CJ {
        var session = Session(url:url)
        func rpc(_ id: Int?, _ method: String, _ params: CJ, mutation: Bool = false) async throws -> CJ {
            try Task.checkCancellation()
            try await check()
            guard ContinuousClock.now < deadline else { throw ComponentAdapterError.unavailable }
            let request = try session.request(method,id:id,params:params)
            try Task.checkCancellation()
            session.pending = id
            session.dispatched = mutation
            let data: Data, response: HTTPURLResponse
            do { (data,response) = try await send(request,mutation:mutation,deadline:deadline) }
            catch {
                try Task.checkCancellation()
                switch error {
                case URLError.networkConnectionLost, URLError.timedOut, ServiceTransportError.connection, ServiceTransportError.timeout:
                    throw Interruption.lost
                case let failure as ComponentAdapterError: throw failure
                case is CancellationError: throw CancellationError()
                default: throw ComponentAdapterError.failed
                }
            }
            try await check()
            try Task.checkCancellation()
            guard response.url == url, data.count <= RemoteMCPResponse.limit, data.count <= session.budget,
                  response.value(forHTTPHeaderField:"Content-Disposition") == nil else { throw ComponentAdapterError.invalid }
            session.budget -= data.count
            switch response.statusCode {
            case 401,403: throw ComponentAdapterError.denied
            case 404 where session.token != nil: throw Interruption.lost
            case 429: throw ComponentAdapterError.limit
            case 409,412: throw ComponentAdapterError.conflict
            case 500...599: throw ComponentAdapterError.unavailable
            case 200 where id != nil, 202 where id == nil && data.isEmpty: break
            default: throw ComponentAdapterError.failed
            }
            if let token = response.value(forHTTPHeaderField:"Mcp-Session-Id") {
                guard !token.isEmpty, token.utf8.count < 512, token.utf8.allSatisfy({ (33...126).contains($0) }),
                      id == 1 || session.token == token else { throw ComponentAdapterError.invalid }
                session.token = token
            }
            guard let id else { return .null }
            let message = try RemoteMCPResponse.decode(data,mime:response.mimeType,excluding:[session.token].compactMap { $0 })
            guard message["id"] == .number(Double(id)), message["error"] == nil,
                  let result = message["result"], result.objectValue != nil else { throw ComponentAdapterError.failed }
            session.pending = nil
            return result
        }

        let output: CJ
        do {
            let hello = try await rpc(1,"initialize",.object([
                "protocolVersion":.string(Self.versions[0]),"capabilities":.object([:]),
                "clientInfo":.object(["name":.string("Aides"),"version":.string("1")])
            ]))
            guard let negotiated = hello["protocolVersion"]?.stringValue, Self.versions.contains(negotiated),
                  hello["capabilities"]?["tools"]?.objectValue != nil else { throw ComponentAdapterError.unavailable }
            session.version = negotiated
            _ = try await rpc(nil,"notifications/initialized",.object([:]))
            var id = 2, cursor: String?, cursorSet = Set<String>(), names = Set<String>(), reviewed: CJ?
            repeat {
                let page = try await rpc(id,"tools/list",.object(cursor.map { ["cursor":.string($0)] } ?? [:]))
                id += 1
                guard let tools = page["tools"]?.arrayValue, tools.count <= 512 - names.count else { throw ComponentAdapterError.invalid }
                for descriptor in tools {
                    guard let name = descriptor["name"]?.stringValue, !name.isEmpty, names.insert(name).inserted else {
                        throw ComponentAdapterError.conflict
                    }
                    if name == tool {
                        guard try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(descriptor)) == pin else {
                            throw ComponentAdapterError.conflict
                        }
                        reviewed = descriptor
                    }
                }
                guard let next = page["nextCursor"] else { break }
                guard let value = next.stringValue, !value.isEmpty, value.utf8.count <= 2048,
                      cursorSet.count < 15, cursorSet.insert(value).inserted else { throw ComponentAdapterError.invalid }
                cursor = value
            } while true
            guard let descriptor = reviewed, let input = descriptor["inputSchema"] else { throw ComponentAdapterError.conflict }
            if !write, descriptor["annotations"]?["readOnlyHint"] == .bool(false) { throw ComponentAdapterError.denied }
            try RemoteMCPTool.validate(input)
            try RemoteMCPTool.check(.object(arguments),schema:input)
            if let schema = descriptor["outputSchema"] { try RemoteMCPTool.validate(schema) }
            let result = try await rpc(id,"tools/call",.object(["name":.string(tool),"arguments":.object(arguments)]),mutation:write)
            output = try RemoteMCPTool.output(result,schema:descriptor["outputSchema"])
        } catch {
            await close(session,cancel:Task.isCancelled || error is CancellationError || error is Interruption)
            if session.dispatched { throw ComponentAdapterError.unknown }
            throw error
        }
        await close(session,cancel:false)
        do {
            try Task.checkCancellation()
            try await check()
            return output
        } catch {
            if session.dispatched { throw ComponentAdapterError.unknown }
            throw error
        }
    }

    private func close(_ session: Session, cancel: Bool) async {
        // Structured child tasks inherit cancellation. A separate bounded task
        // is needed for best-effort cleanup, still using the same grant checks.
        await Task {
            if cancel, let id = session.pending, id > 1,
               let request = try? session.request("notifications/cancelled",params:.object(["requestId":.number(Double(id))])) {
                do { try await check(); _ = try await send(request,mutation:false,deadline:.now + .seconds(2)) } catch {}
            }
            if session.token != nil, let request = try? session.request(nil) {
                do { try await check(); _ = try await send(request,mutation:false,deadline:.now + .seconds(2)) } catch {}
            }
        }.value
    }
}
