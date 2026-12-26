import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor MCPPeer {
    enum Mode { case normal, drift, duplicate, reverse, truncated, changedSession, wrongID, invalidOutput,
                      unavailable, expired, loop, revoked, delayed, missing, unsupported, reflected, denied, limited }

    let mode: Mode
    let write: Bool
    var calls = 0
    var deletes = 0
    var initializations = 0
    var cancelled: Int?
    var revoked = false
    init(_ mode: Mode = .normal, write: Bool = false) {
        self.mode = mode
        self.write = write
    }

    nonisolated static let schema = #"{"name":"lookup","inputSchema":{"type":"object","properties":{"query":{"type":"string","minLength":1}},"required":["query"],"additionalProperties":false},"outputSchema":{"type":"object","properties":{"count":{"type":"integer"}},"required":["count"]}}"#
    nonisolated func invoke(_ arguments: [String:CJ] = ["query":.string("light.office")],
                            url: String = "https://hub.example/api/mcp/assist", retryReads: Bool = true) async throws -> CJ {
        let client = RemoteMCPClient(exchange: { try await self.respond($0, $1) }, check: {
            if await self.revoked { throw ComponentAdapterError.denied }
        })
        let descriptor = try ComponentJSONDocument.decode(Data(Self.schema.utf8),path:"test")
        let pin = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(descriptor))
        return try await client.call(url: #require(URL(string:url)), tool:"lookup", schemaDigest:pin,
                                     arguments:arguments, write:write, retryReads:retryReads)
    }

    func respond(_ request: URLRequest, _ mutating: Bool) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        func reply(_ body: String = "", _ status: Int = 200, stream: Bool = false,
                   session: String? = nil) throws -> (Data, HTTPURLResponse) {
            var headers = ["Content-Type":stream ? "text/event-stream; charset=utf-8" : "application/json"]
            headers["Mcp-Session-Id"] = session
            return (Data(body.utf8), try #require(HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:headers)))
        }
        let token = "fixture-session-\(initializations)"
        let actual = request.value(forHTTPHeaderField:"Mcp-Session-Id")
        if request.httpMethod == "DELETE" {
            #expect(actual == token && !mutating && request.httpBody == nil)
            deletes += 1
            return try reply("",204)
        }
        #expect(request.httpMethod == "POST")
        let rpc = try ComponentJSONDocument.decode(request.httpBody ?? Data(), path:"request")
        let method = rpc["method"]?.stringValue
        #expect(mutating == (method == "tools/call" && write))
        if method != "initialize" {
            #expect(actual == token)
            #expect(request.value(forHTTPHeaderField:"MCP-Protocol-Version") == "2025-06-18")
        }
        switch method {
        case "initialize":
            #expect(actual == nil && rpc["id"] == .number(1))
            initializations += 1
            let version = mode == .unsupported ? "2099-01-01" : "2025-06-18"
            return try reply(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"\#(version)","capabilities":{"tools":{}}}}"#,
                             session:"fixture-session-\(initializations)")
        case "notifications/initialized":
            #expect(rpc["id"] == nil)
            return try reply("",202)
        case "notifications/cancelled":
            cancelled = rpc["params"]?["requestId"]?.intValue
            return try reply("",202)
        case "tools/list":
            if rpc["id"] == .number(2) {
                return try reply(#"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"extra","inputSchema":{"type":"object"}}],"nextCursor":"opaque"}}"#)
            }
            #expect(rpc["params"]?["cursor"] == .string("opaque"))
            let cursor = mode == .loop ? #","nextCursor":"opaque""# : ""
            let tool = mode == .drift ? Self.schema.replacingOccurrences(of:"integer",with:"number") : Self.schema
            let tools = mode == .missing ? "" : tool
            return try reply(#"{"jsonrpc":"2.0","id":3,"result":{"tools":[\#(tools)]\#(cursor)}}"#)
        case "tools/call":
            #expect(rpc["id"] == .number(4))
            #expect(rpc["params"]?["name"] == .string("lookup"))
            #expect(rpc["params"]?["arguments"]?["query"] == .string("light.office"))
            calls += 1
            let valid = #"{"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"ok"}],"structuredContent":{"count":1}}}"#
            let event = "data: \(valid)\r\n\r\n"
            switch mode {
            case .changedSession: return try reply(valid,session:"changed")
            case .duplicate: return try reply(event + event,stream:true)
            case .truncated: return try reply(String(event.dropLast()),stream:true)
            case .reverse: return try reply("data: {\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"sampling/createMessage\"}\n\n"+event,stream:true)
            case .wrongID: return try reply(valid.replacingOccurrences(of:":4",with:":5"))
            case .invalidOutput: return try reply(valid.replacingOccurrences(of:":1",with:":1.2"))
            case .reflected: return try reply(valid.replacingOccurrences(of:"ok",with:#"fixture-\u0073ession-1"#))
            case .expired where initializations == 1: return try reply("",404)
            case .unavailable: throw URLError(.networkConnectionLost)
            case .denied: return try reply("",403)
            case .limited: return try reply("",429)
            case .delayed: try await Task.sleep(for:.seconds(3))
            case .revoked: revoked = true
            default: break
            }
            return try reply(": ping\r\n\r\nevent: message\r\n" + event,stream:true)
        default: throw ComponentAdapterError.invalid
        }
    }
}

struct RemoteMCPTests {
    @Test func negotiatedRead() async throws {
        for endpoint in ["https://read.example/mcp","https://hub.example/api/mcp/assist","https://meet.example/mcp/meetings"] {
            let peer = MCPPeer()
            let value = try await peer.invoke(url:endpoint)
            #expect(value["structuredContent"]?["count"] == .number(1))
            #expect(await peer.calls == 1)
            #expect(await peer.deletes == 1)
        }
    }

    @Test func noUnreviewedCalls() async throws {
        for mode in [MCPPeer.Mode.missing,.drift,.loop,.unsupported] {
            let peer = MCPPeer(mode)
            await #expect(throws:(any Error).self) { try await peer.invoke() }
            #expect(await peer.calls == 0)
        }
        for args: [String:CJ] in [[:],["query":.number(1)],["query":.string("")],
                                    ["query":.string("light.office"),"other":.bool(true)]] {
            let peer = MCPPeer()
            await #expect(throws:ComponentAdapterError.invalid) { try await peer.invoke(args) }
            #expect(await peer.calls == 0)
        }
        for url in ["http://hub.example/api/mcp/assist","https://gmailmcp.googleapis.com/mcp/v1",
                    "https://drivemcp.googleapis.com/mcp/v1","https://user@hub.example/mcp"] {
            let peer = MCPPeer()
            await #expect(throws:ComponentAdapterError.denied) { try await peer.invoke(url:url) }
            #expect(await peer.initializations == 0)
        }
    }

    @Test func malformedOrUnauthorized() async throws {
        await #expect(throws:ComponentAdapterError.denied) { try await MCPPeer(.denied).invoke() }
        await #expect(throws:ComponentAdapterError.limit) { try await MCPPeer(.limited).invoke() }
        for mode in [MCPPeer.Mode.reverse,.duplicate,.truncated,.wrongID,.changedSession,.invalidOutput,
                     .revoked,.reflected] {
            let peer = MCPPeer(mode)
            await #expect(throws:(any Error).self) { try await peer.invoke() }
            #expect(await peer.calls == 1)
        }
    }

    @Test func retryOnlyReads() async throws {
        let read = MCPPeer(.expired)
        _ = try await read.invoke()
        #expect(await read.initializations == 2)
        let legacy = MCPPeer(.expired)
        await #expect(throws:ComponentAdapterError.unavailable) { try await legacy.invoke(retryReads:false) }
        #expect(await legacy.calls == 1)
        for mode in [MCPPeer.Mode.expired,.unavailable,.revoked,.invalidOutput,.truncated] {
            let write = MCPPeer(mode,write:true)
            await #expect(throws:ComponentAdapterError.unknown) { try await write.invoke() }
            #expect(await write.calls == 1)
            #expect(await write.initializations == 1)
        }
    }

    @Test func cancellationClosesSession() async throws {
        let peer = MCPPeer(.delayed)
        let task = Task { try await peer.invoke() }
        for _ in 0..<100 where await peer.calls == 0 { try await Task.sleep(for:.milliseconds(10)) }
        task.cancel()
        await #expect(throws:CancellationError.self) { try await task.value }
        #expect(await peer.cancelled == 4)
        #expect(await peer.deletes == 1)
        #expect(await peer.calls == 1)
    }
}

extension RemoteMCPTests {
    @Test func assistSelectorUnion() throws {
        let raw = #"{"type":"object","properties":{"domain":{"anyOf":[{"type":"string"},{"type":"array","items":{"type":"string"}}]}}}"#
        let schema = try ComponentJSONDocument.decode(Data(raw.utf8),path:"assist")
        try RemoteMCPTool.validate(schema)
        try RemoteMCPTool.check(.object(["domain":.string("light")]),schema:schema)
        try RemoteMCPTool.check(.object(["domain":.array([.string("light")])]),schema:schema)
        for value in [CJ.object(["domain":.array([.number(1)])]), .object(["unselected":.string("x")])] {
            #expect(throws:ComponentAdapterError.invalid) { try RemoteMCPTool.check(value,schema:schema) }
        }
        #expect(throws:ComponentAdapterError.invalid) {
            try RemoteMCPTool.validate(.object(["type":.string("object"),"$ref":.string("https://untrusted.example")]))
        }
    }

    @Test func untypedDeviceFieldMustBeOmitted() throws {
        let raw = #"{"type":"object","properties":{"color":{},"brightness":{"type":"integer","minimum":0,"maximum":100}}}"#
        let input = try ComponentJSONDocument.decode(Data(raw.utf8),path:"device")
        try RemoteMCPTool.validate(input)
        try RemoteMCPTool.check(.object(["brightness":.number(70)]),schema:input)
        for fields: [String:CJ] in [["color":.string("red")],["brightness":.number(101)]] {
            #expect(throws:ComponentAdapterError.invalid) { try RemoteMCPTool.check(.object(fields),schema:input) }
        }
    }

    @Test func eventChunkBoundariesAndEnvelope() throws {
        let data = Data("id: 23\r\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":4,\"result\":{\"text\":\"测试\"}}\r\n\r\n".utf8)
        for index in 0...data.count {
            var parser = try RemoteMCPResponse(mime:"text/event-stream")
            try parser.feed(data.prefix(index))
            try parser.feed(data.dropFirst(index))
            let message = try parser.finish()
            #expect(message["result"]?["text"] == .string("测试"))
        }
        let reflected = "data: " + #"{"jsonrpc":"2.0","id":2,"result":{"text":"fixture-\u0073ecret"}}"# + "\n\n"
        #expect(throws:ComponentAdapterError.denied) {
            try RemoteMCPResponse.decode(Data(reflected.utf8),mime:"text/event-stream",excluding:["fixture-secret"])
        }
        let bad = #"{"jsonrpc":"2.0","id":4,"\u0069d":4,"result":{}}"#
        #expect(throws:ComponentAdapterError.invalid) {
            try RemoteMCPResponse.decode(Data(bad.utf8),mime:"application/json",excluding:[])
        }
        var parser = try RemoteMCPResponse(mime:"application/json")
        #expect(throws:ComponentAdapterError.limit) { try parser.feed(Data(count:(1 << 20) + 1)) }
    }
}
