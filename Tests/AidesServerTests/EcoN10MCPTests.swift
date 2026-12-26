import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic descriptor and in-memory Streamable HTTP frames. No application
/// secret, real user, product pin or network request is involved.
private actor CanvaMCPFrames {
    static let endpoint = URL(string:"https://api.canva.com/connect/v1/mcp")!
    static let tool: CJ = .object([
        "name":.string("generate-design"),
        "annotations":.object(["readOnlyHint":.bool(false)]),
        "inputSchema":.object(["type":.string("object"),
            "properties":.object(["query":.object(["type":.string("string")]),
                                  "design_type":.object(["type":.string("string")])]),
            "required":.array([.string("query"),.string("design_type")]),"additionalProperties":.bool(false)])
    ])
    let status: Int
    var dispatched = 0
    init(status: Int = 200) { self.status = status }

    func frame(_ request: URLRequest, writing: Bool) throws -> (Data,HTTPURLResponse) {
        #expect(request.url == Self.endpoint)
        #expect(request.httpMethod == "POST")
        let message = try ComponentJSONDocument.decode(request.httpBody ?? Data(),path:"frame")
        func reply(_ statusCode: Int, _ result: CJ? = nil) throws -> (Data,HTTPURLResponse) {
            let response = try #require(HTTPURLResponse(url:Self.endpoint,statusCode:statusCode,httpVersion:nil,
                                                         headerFields:["Content-Type":"application/json"]))
            guard let result else { return (Data(),response) }
            let body: CJ = .object(["jsonrpc":.string("2.0"),"id":message["id"] ?? .null,"result":result])
            return (try JSONEncoder.sortedComponent(body),response)
        }
        if status != 200 { return try reply(status) }
        switch message["method"] {
        case .string("initialize"):
            return try reply(200,.object(["protocolVersion":.string("2025-11-25"),
                                          "capabilities":.object(["tools":.object([:])])]))
        case .string("notifications/initialized"): return try reply(202)
        case .string("tools/list"): return try reply(200,.object(["tools":.array([Self.tool])]))
        case .string("tools/call"):
            dispatched += 1
            #expect(writing)
            #expect(message["params"]?["name"] == .string("generate-design"))
            #expect(message["params"]?["arguments"] == .object(["query":.string("Demo"),"design_type":.string("poster")]))
            let raw = #"{"job":{"id":"j1","status":"success","result":{"generated_designs":[{"candidate_id":"c1","url":"https://www.canva.com/d/example"}]}}}"#
            return try reply(200,.object(["content":.array([.object(["type":.string("text"),"text":.string(raw)])])]))
        default: throw ComponentAdapterError.invalid
        }
    }

    nonisolated func generate(drift: Bool = false) async throws -> CJ {
        let client = RemoteMCPClient(exchange:{ try await self.frame($0,writing:$1) },check:{})
        let reviewed = drift ? CJ.object(["name":.string("previous-tool")]) : Self.tool
        let pin = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(reviewed))
        let api = try CanvaAPI(scope:CanvaScope("team/root/none",subject:"team:user"),exchange:{ tool, parameters in
            let output = try await client.call(url:Self.endpoint,tool:tool.rawValue,schemaDigest:pin,
                                                arguments:parameters,write:!tool.readOnly)
            return try CanvaAPI.decode(output)
        },deliver:{ _,_ in throw ComponentAdapterError.denied })
        var work = CanvaWork()
        return try await work.run("generate",.object(["brief":.string("Demo")]),api)
    }
}

struct EcoN10MCPTests {
    @Test func pinnedCallAndChangedDescriptor() async throws {
        let frames = CanvaMCPFrames()
        let result = try await frames.generate()
        #expect(result["items"]?.list.first?["candidate"] == .string("c1"))
        await #expect(throws:ComponentAdapterError.conflict) { try await frames.generate(drift:true) }
        #expect(await frames.dispatched == 1)
    }

    @Test func discoveryFailuresBlockGeneration() async throws {
        for (status,expected) in [(401,ComponentAdapterError.denied),(403,.denied),(429,.limit),(503,.unavailable)] {
            let frames = CanvaMCPFrames(status:status)
            await #expect(throws:expected) { try await frames.generate() }
            #expect(await frames.dispatched == 0)
        }
    }
}
