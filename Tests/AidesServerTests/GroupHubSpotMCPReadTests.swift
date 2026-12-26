import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor HubSpotReplay {
    enum Mode { case valid, drift, forbidden, throttled, revoked }
    let mode: Mode
    var calls = [String]()
    var revoked = false

    init(_ mode: Mode) { self.mode = mode }

    nonisolated func descriptor(_ name: String) -> CJ {
        .object(["name":.string(name),"annotations":.object(["readOnlyHint":.bool(true)]),
                 "inputSchema":.object(["type":.string("object"),"properties":.object([:]),
                                        "additionalProperties":.bool(false)])])
    }

    nonisolated func open() async throws -> HubSpotMCP {
        let client = RemoteMCPClient(exchange:{ try await self.respond($0,$1) },check:{
            if await self.revoked { throw ComponentAdapterError.denied }
        })
        return try await HubSpotMCP.verified(subject:"12:34", selector:"12") { name,args in
            let digest = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(self.descriptor(name)))
            return try await client.call(url:#require(URL(string:HubSpotReview.resource)),tool:name,
                                         schemaDigest:digest,arguments:args,write:false)
        }
    }

    func respond(_ frame: URLRequest, _ writing: Bool) throws -> (Data, HTTPURLResponse) {
        let url = try #require(frame.url)
        #expect(url.absoluteString == "https://mcp.hubspot.com")
        #expect(!writing && frame.httpMethod == "POST")
        let request = try ComponentJSONDocument.decode(frame.httpBody ?? Data(),path:"rpc")
        func response(_ body: CJ? = nil, status: Int = 200) throws -> (Data, HTTPURLResponse) {
            let data = try body.map { value in
                try JSONEncoder.sortedComponent(.object([
                    "jsonrpc":.string("2.0"), "id":request["id"] ?? .null, "result":value
                ]))
            } ?? Data()
            return (data,try #require(HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,
                                                       headerFields:["Content-Type":"application/json"])))
        }
        switch request["method"]?.stringValue {
        case "initialize":
            return try response(.object([
                "protocolVersion":.string("2025-11-25"), "capabilities":.object(["tools":.object([:])])
            ]))
        case "notifications/initialized": return try response(status:202)
        case "tools/list":
            let schema = mode == .drift ? CJ.object(["name":.string("discover_hubspot_schema")])
                                         : descriptor("discover_hubspot_schema")
            return try response(.object(["tools":.array([descriptor("get_user_details"),schema,descriptor("write")])]))
        case "tools/call":
            let name = try #require(request["params"]?["name"]?.stringValue)
            calls.append(name)
            let payload: String
            if name == "get_user_details" {
                payload = #"{"portalId":12,"userId":34}"#
            } else {
                #expect(name == "discover_hubspot_schema")
                if mode == .forbidden { return try response(status:403) }
                if mode == .throttled { return try response(status:429) }
                if mode == .revoked { revoked = true }
                payload = #"{"hubId":"12","objects":[]}"#
            }
            return try response(.object(["content":.array([.object(["type":.string("text"),"text":.string(payload)])])]))
        default: throw ComponentAdapterError.invalid
        }
    }
}

struct GroupHubSpotMCPReadTests {
    @Test func realProtocolRejectsChangedToolsExtraInputsAndRevocation() async throws {
        for mode in [HubSpotReplay.Mode.valid,.drift,.forbidden,.throttled,.revoked] {
            let peer = HubSpotReplay(mode), reader = try await peer.open()
            if mode == .valid {
                #expect(try await reader.read(.schema,arguments:[:])["objects"] == .array([]))
                await #expect(throws:(any Error).self) {
                    try await reader.read(.schema,arguments:["write":.bool(true)])
                }
            } else {
                let reason: ComponentAdapterError = mode == .drift ? .conflict : (mode == .throttled ? .limit : .denied)
                await #expect(throws:reason) { try await reader.read(.schema,arguments:[:]) }
            }
            let expected = mode == .drift ? ["get_user_details"] : ["get_user_details","discover_hubspot_schema"]
            #expect(await peer.calls == expected)
        }
    }

    @Test func verifySubjectAndPortalBeforeReading() async throws {
        for invalid in ["1","012","12/34","12%2f34","12 ",""] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await HubSpotMCP.verified(subject:"12:34",selector:invalid) { _,_ in
                    Issue.record("Unexpected remote call")
                    throw ComponentAdapterError.invalid
                }
            }
        }
        for changes: [String:CJ] in [
            ["portalId":.int(19)], ["hubId":.string("9")], ["userID":.string("35")],
            ["userId":.null], ["userId":.string("034")], ["userId":.number(34.1)]
        ] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await HubSpotMCP.verified(subject:"12:34",selector:"12") { _,_ in
                    let ids: [String:CJ] = ["portalId":.int(12),"userId":.int(34)]
                    return .object(["structuredContent":.object(ids.merging(changes) { _,new in new })])
                }
            }
        }
    }

    @Test func rejectNestedCrossPortalRowsAndMixedEnvelopes() async throws {
        let reader = try await HubSpotMCP.verified(subject:"12:34",selector:"12") { name,_ in
            switch name {
            case "get_user_details": return .object(["structuredContent":.object(["hub_id":.int(12),"user_id":.int(34)])])
            case "get_crm_objects": return .object(["structuredContent":.object([
                "rows":.array([.object(["portal_id":.int(13)])])
            ])])
            case "search_crm_objects": return .object(["content":.array([.object([:]),.object([:])])])
            default: Issue.record("Unexpected remote call"); throw ComponentAdapterError.invalid
            }
        }
        await #expect(throws:ComponentAdapterError.denied) { try await reader.read(.objects,arguments:[:]) }
        await #expect(throws:ComponentAdapterError.invalid) { try await reader.read(.search,arguments:[:]) }
        await #expect(throws:ComponentAdapterError.denied) { try await reader.read(.schema,arguments:["hubId":.int(99)]) }
    }
}
