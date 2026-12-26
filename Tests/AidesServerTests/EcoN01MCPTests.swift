import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic HTTP boundary. Never opens a socket or requests credentials.
/// The intentionally smaller test descriptor does not replace a host pin.
private actor HomeMCPFixture {
    static let url = URL(string:"https://home.example/tenant/api/mcp/assist")!
    static let descriptor = CJ.object([
        "name":.string(HomeTool.live.rawValue),
        "annotations":.object(["readOnlyHint":.bool(true)]),
        "inputSchema":.object(["type":.string("object"),"properties":.object([
            "area":.object(["type":.string("string")]),
            "domain":.object(["anyOf":.array([.object(["type":.string("string")]),
                .object(["type":.string("array"),"items":.object(["type":.string("string")])])])])
        ])])
    ])
    let status: Int
    var calls = 0

    init(_ status: Int = 200) { self.status = status }

    func send(_ request: URLRequest, write: Bool) throws -> (Data,HTTPURLResponse) {
        #expect(request.url == Self.url)
        #expect(request.httpMethod == "POST")
        #expect(!write)
        let message = try ComponentJSONDocument.decode(request.httpBody ?? Data(),path:"fixture")
        func response(_ code: Int) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url:Self.url,statusCode:code,httpVersion:nil,
                                         headerFields:["Content-Type":"application/json"]))
        }
        if status != 200 { return try (Data(),response(status)) }
        let value: CJ
        switch message["method"] {
        case .string("initialize"):
            value = .object(["protocolVersion":.string("2025-11-25"),"capabilities":.object(["tools":.object([:])])])
        case .string("notifications/initialized"): return try (Data(),response(202))
        case .string("tools/list"): value = .object(["tools":.array([Self.descriptor])])
        case .string("tools/call"):
            calls += 1
            #expect(message["params"]?["name"] == .string(HomeTool.live.rawValue))
            #expect(message["params"]?["arguments"] == .object(["area":.string("Study"),"domain":.array([.string("light")])]))
            let payload = try JSONEncoder.sortedComponent(.object(["result":.string(EcoN01RoomTests.header + EcoN01RoomTests.lamp)]))
            value = .object(["content":.array([.object(["type":.string("text"),"text":.string(String(decoding:payload,as:UTF8.self))])])])
        default: throw ComponentAdapterError.invalid
        }
        let data = try JSONEncoder.sortedComponent(.object(["jsonrpc":.string("2.0"),"result":value,"id":message["id"] ?? .null]))
        return try (data,response(200))
    }

    nonisolated func adapter(pin:String) throws -> HomeAssist {
        let client = RemoteMCPClient(exchange:{ try await self.send($0,write:$1) },check:{})
        let resource = "Study|light.desk=Desk"
        return try HomeAssist(room:HomeRoom(resource),resource:resource,instance:"Home",lease:"test") { tool,args in
            try HomeTool.payload(await client.call(url:Self.url,tool:tool.rawValue,schemaDigest:pin,arguments:args,write:false))
        }
    }
}

struct EcoN01MCPTests {
    @Test func mcpHTTPAndDescriptorDrift() async throws {
        let server = HomeMCPFixture()
        let testPin = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(HomeMCPFixture.descriptor))
        let result = try await server.adapter(pin:testPin).perform(operation:"devices",input:.object([:]))
        #expect(result["items"]?.arrayValue?.first?["id"] == .string("light.desk"))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await server.adapter(pin:HomeTool.live.pin).perform(operation:"devices",input:.object([:]))
        }
        #expect(await server.calls == 1)
    }

    @Test func failedDiscoveryCannotDispatchATool() async throws {
        for (status,expected) in [(401,ComponentAdapterError.denied),(403,.denied),(429,.limit),(503,.unavailable)] {
            let server = HomeMCPFixture(status)
            await #expect(throws: expected) {
                try await server.adapter(pin:HomeTool.live.pin).perform(operation:"devices",input:.object([:]))
            }
            #expect(await server.calls == 0)
        }
    }
}
