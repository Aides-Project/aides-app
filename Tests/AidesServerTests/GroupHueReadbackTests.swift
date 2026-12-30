import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// No network. Feed Assist's text blocks into the production decoder and record
/// every tool invocation, including the exact preflight and the post-write read.
private actor RoomReplay {
    enum Fault { case lostReceipt, lostRead, extraSuccess, failed, wrongID, changedAlias, duplicate, withdrawn }
    enum Binding { case legacy, declared, confirmed }
    let binding: Binding
    let mapping: String
    let start, finish: Int
    let fault: Fault?
    var calls = [HomeTool]()

    init(_ binding: Binding, _ mapping: String = "", start: Int = 20, finish: Int = 40, fault: Fault? = nil) {
        self.binding = binding
        self.mapping = mapping
        self.start = start
        self.finish = finish
        self.fault = fault
    }

    nonisolated func adapter(lease: String = "A", controls: Set<String> = ["light", "scene"]) throws -> HomeAssist {
        let tag = mapping.isEmpty ? "" : "@" + mapping
        let preset = mapping.isEmpty || mapping.hasSuffix(".dim") ? "|preset.focus=Focus>light.desk@40" : ""
        let single = binding == .legacy ? "" : "@single.v1"
        let resource = "Study|light.desk=Desk" + tag + single + preset
        let room = try HomeRoom(resource, confirmedSingles: binding == .confirmed ? ["light.desk"] : [])
        return HomeAssist(room: room, resource: resource, instance: "Home", lease: lease,
                          controls: controls) { try await self.call($0, $1) }
    }

    /// Use test-only descriptor pins and the real transport parser. Never alter
    /// production pins or send these synthetic requests to URLSession.
    private static func descriptor(_ tool: HomeTool) -> CJ {
        let string = CJ.object(["type": .string("string")])
        var fields: [String: CJ] = ["area": string, "name": string,
                                    "domain": .object(["type": .string("array"), "items": string])]
        if tool == .level {
            fields["brightness"] = .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(100)])
        }
        return .object(["name": .string(tool.rawValue), "annotations": .object(["readOnlyHint": .bool(tool == .live)]),
                        "inputSchema": .object(["type": .string("object"), "properties": .object(fields)])])
    }

    nonisolated func wireAdapter() throws -> HomeAssist {
        let base = try adapter()
        let url = try #require(URL(string: "https://home.example/tenant/api/mcp/assist"))
        let client = RemoteMCPClient(exchange: { try await self.exchange($0, mutation: $1, url: url) }, check: {})
        return HomeAssist(room: base.room, resource: base.resource, instance: base.instance, lease: base.lease,
                          controls: base.controls) { tool, args in
            let pin = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(Self.descriptor(tool)))
            let frame = try await client.call(url: url, tool: tool.rawValue, schemaDigest: pin,
                                              arguments: args, write: tool != .live)
            return try HomeTool.payload(frame)
        }
    }

    private func exchange(_ request: URLRequest, mutation: Bool, url: URL) throws -> (Data, HTTPURLResponse) {
        #expect(request.httpMethod == "POST")
        #expect(request.url == url)
        let message = try ComponentJSONDocument.decode(request.httpBody ?? Data(), path: "replay")
        let method = message["method"]?.stringValue
        if method != "tools/call" { #expect(!mutation) }
        func http(_ code: Int) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                         headerFields: ["Content-Type": "application/json"]))
        }
        let result: CJ
        switch method {
        case "initialize":
            result = .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object(["tools": .object([:])])])
        case "notifications/initialized", "notifications/cancelled":
            return try (Data(), http(202))
        case "tools/list":
            result = .object(["tools": .array([Self.descriptor(.live), Self.descriptor(.level)])])
        case "tools/call":
            let tool = try #require(HomeTool(rawValue: message["params"]?["name"]?.stringValue ?? ""))
            #expect(mutation == (tool != .live))
            let args = try #require(message["params"]?["arguments"]?.objectValue)
            let value = try call(tool, args)
            if mutation && fault == .lostReceipt { throw URLError(.networkConnectionLost) }
            let json = String(decoding: try JSONEncoder.sortedComponent(value), as: UTF8.self)
            result = .object(["content": .array([.object(["type": .string("text"), "text": .string(json)])])])
        default: throw ComponentAdapterError.invalid
        }
        let data = try JSONEncoder.sortedComponent(.object(["jsonrpc": .string("2.0"), "result": result,
                                                           "id": message["id"] ?? .null]))
        return try (data, http(200))
    }

    func call(_ tool: HomeTool, _ args: [String: CJ]) throws -> CJ {
        let after = calls.contains { $0 != .live }
        calls.append(tool)
        #expect(args["area"] == .string("Study"))
        #expect(args["domain"] == .array([.string("light")]))
        let payload: CJ
        if tool == .live {
            if after && fault == .lostRead { throw ComponentAdapterError.unavailable }
            let vendor = mapping.isEmpty ? "" : ", aides." + mapping
            let tag = binding == .legacy ? vendor : vendor + ", aides.single.v1"
            let alias = after && fault == .changedAlias ? "light.other" : "light.desk"
            let value = after ? finish : start
            let state = value == -1 ? "unavailable" : value == 0 ? "off" : "on"
            var lamp = "- names: Desk, \(alias)\(tag)\n  domain: light\n  state: '\(state)'\n  areas: Study\n"
            if value > 0 { lamp += "  attributes:\n    brightness_pct: '\(value)'\n" }
            if args["name"] != nil {
                #expect(args["name"] == .string("light.desk"))
                if fault == .duplicate { lamp += lamp }
                if fault == .withdrawn { lamp = "" }
            }
            payload = .object(["result": .string(EcoN01RoomTests.header + lamp)])
        } else {
            #expect(!after)
            #expect(args["name"] == .string("light.desk"))
            if tool == .level { #expect(args["brightness"] == .number(40)) }
            else { #expect(args["brightness"] == nil) }
            let entity = CJ.object(["type": .string("entity"), "id": .string(fault == .wrongID ? "light.other" : "light.desk")])
            let area = CJ.object(["type": .string("area"), "name": .string("Study")])
            payload = .object(["response_type": .string("action_done"), "data": .object([
                "success": .array([entity, fault == .extraSuccess ? entity : area]),
                "failed": .array(fault == .failed ? [entity] : [])
            ])])
        }
        let text = String(decoding: try JSONEncoder.sortedComponent(payload), as: UTF8.self)
        return try HomeTool.payload(.object(["content": .array([.object(["type": .string("text"), "text": .string(text)])])]))
    }
}

struct GroupHueReadbackTests {
    private func change(_ api: HomeAssist, version: String, command: String = "brightness") async throws -> CJ {
        var input: [String: CJ] = ["resource": .string(api.resource), "version": .string(version)]
        if command == "preset" {
            input["id"] = .string("preset.focus")
            input["target"] = .string("light.desk")
            input["percent"] = .string("40")
            return try await api.perform(operation: "scene", input: .object(input))
        }
        input["command"] = .string(command)
        input["id"] = .string("light.desk")
        if command == "brightness" { input["brightness"] = .number(40) }
        return try await api.perform(operation: "light", input: .object(input))
    }

    @Test func observedPercentageSurvivesRounding() async throws {
        for value in [39, 40, 41] {
            let replay = RoomReplay(.confirmed, finish: value)
            let api = try replay.adapter()
            let result = try await change(api, version: api.live().version)
            #expect(result["status"] == .string("verified"))
            #expect(result["items"]?.arrayValue?.first?["level"] == .string(String(value)))
            #expect(await replay.calls == [.live, .live, .live, .level, .live])
        }
    }

    @Test func staleNearbyValueAndOutagesNeverConfirmOrRetry() async throws {
        for (start, finish) in [(39, 39), (41, 41), (20, 38), (20, 42), (20, -1), (20, 0)] {
            let replay = RoomReplay(.confirmed, start: start, finish: finish)
            let api = try replay.adapter()
            let version = try await api.live().version
            await #expect(throws: ComponentAdapterError.unknown) { try await change(api, version: version) }
            #expect(await replay.calls == [.live, .live, .live, .level, .live])
        }
    }

    @Test func ambiguousReceiptsAndLostReadsStayUnknown() async throws {
        for fault: RoomReplay.Fault in [.lostRead, .extraSuccess, .failed, .wrongID, .changedAlias] {
            let replay = RoomReplay(.confirmed, fault: fault)
            let api = try replay.adapter()
            let version = try await api.live().version
            await #expect(throws: ComponentAdapterError.unknown) { try await change(api, version: version) }
            #expect(await replay.calls == [.live, .live, .live, .level, .live])
        }
    }

    @Test func operationTogglesAreNotInterchangeable() {
        #expect(HomeAssist.enabled("devices", in: ["devices"]))
        #expect(!HomeAssist.enabled("light", in: ["light"]))
        #expect(!HomeAssist.enabled("scene", in: ["scene", "devices"]))
        #expect(!HomeAssist.enabled("scene", in: ["light", "devices"]))
        #expect(HomeAssist.enabled("scene", in: ["scene", "devices", "light"]))
        #expect(!HomeAssist.enabled("script", in: ["script", "devices", "light", "scene"]))
    }

    @Test func mappedDimmersAndPresetsConfirmActualLevel() async throws {
        for tag in ["hue.dim", "smartthings.dim"] {
            for command in ["brightness", "preset"] {
                let replay = RoomReplay(.confirmed, tag, finish: 41)
                let api = try replay.adapter()
                let room = try await api.perform(operation: "devices", input: .object([:]))
                let rows = try #require(room["items"]?.arrayValue)
                #expect(rows.first?["canLight"] == .bool(true))
                #expect(rows.first?["canDim"] == .bool(true))
                #expect(rows.last?["canScene"] == .bool(true))
                let version = try #require(room["version"]?.stringValue)
                let result = try await change(api, version: version, command: command)
                #expect(result["items"]?.arrayValue?.first?["level"] == .string("41"))
                #expect(result["items"]?.arrayValue?.first?["capability"] == .string("dim"))
                #expect(await replay.calls == [.live, .live, .live, .level, .live])
            }
        }
    }

    @Test func mappedPowerAndUnconfirmedChanges() async throws {
        for tag in ["hue.power", "smartthings.power"] {
            let replay = RoomReplay(.confirmed, tag, finish: 0)
            let api = try replay.adapter()
            let room = try await api.perform(operation: "devices", input: .object([:]))
            #expect(room["items"]?.arrayValue?.first?["canLight"] == .bool(true))
            #expect(room["items"]?.arrayValue?.first?["canDim"] == .bool(false))
            let version = try #require(room["version"]?.stringValue)
            await #expect(throws: ComponentAdapterError.conflict) { try await change(api, version: version) }
            let result = try await change(api, version: version, command: "off")
            #expect(result["items"]?.arrayValue?.first?["state"] == .string("off"))
            #expect(await replay.calls == [.live, .live, .live, .live, .off, .live])

            let delayed = RoomReplay(.confirmed, tag, start: 0, finish: 0)
            let cloud = try delayed.adapter()
            let lease = try await cloud.live().version
            await #expect(throws: ComponentAdapterError.unknown) {
                try await change(cloud, version: lease, command: "on")
            }
            #expect(await delayed.calls == [.live, .live, .live, .on, .live])
        }
    }

    @Test func oldAndUnconfirmedMappingsStayReadOnlyAndCannotReuseApproval() async throws {
        for tag in ["", "hue.dim", "smartthings.dim"] {
            let confirmed = RoomReplay(.confirmed, tag)
            let enabled = try confirmed.adapter()
            let approved = try await enabled.live().version
            for binding in [RoomReplay.Binding.legacy, .declared] {
                let replay = RoomReplay(binding, tag)
                let api = try replay.adapter()
                let room = try await api.perform(operation: "devices", input: .object([:]))
                let rows = try #require(room["items"]?.arrayValue)
                #expect(rows.first?["id"] == .string("light.desk"))
                #expect(rows.first?["canLight"] == .bool(false))
                #expect(rows.last?["canScene"] == .bool(false))
                let version = try #require(room["version"]?.stringValue)
                #expect(version != approved)
                for command in ["brightness", "preset"] {
                    await #expect(throws: ComponentAdapterError.conflict) {
                        try await change(api, version: version, command: command)
                    }
                    await #expect(throws: ComponentAdapterError.conflict) {
                        try await change(enabled, version: version, command: command)
                    }
                }
                #expect(await replay.calls.allSatisfy { $0 == .live })
            }
            #expect(await confirmed.calls.allSatisfy { $0 == .live })
        }
        #expect(throws: ComponentAdapterError.denied) { try RoomReplay(.confirmed, "hue.group").adapter() }
    }

    @Test func staleInstancesWithdrawalsDuplicateAliasesAndGroupsPreventDispatch() async throws {
        for tag in ["hue.dim", "smartthings.dim"] {
            for replay in [RoomReplay(.confirmed, tag, fault: .duplicate), RoomReplay(.confirmed, tag, fault: .withdrawn),
                           RoomReplay(.confirmed, tag, start: -1), RoomReplay(.confirmed, tag, start: 0)] {
                let api = try replay.adapter()
                let version = try await api.live().version
                for command in ["brightness", "preset"] {
                    await #expect(throws: ComponentAdapterError.conflict) {
                        try await change(api, version: version, command: command)
                    }
                }
                #expect(await replay.calls.allSatisfy { $0 == .live })
            }
            let replay = RoomReplay(.confirmed, tag)
            let version = try await replay.adapter().live().version
            let other = try replay.adapter(lease: "B")
            await #expect(throws: ComponentAdapterError.conflict) { try await change(other, version: version) }
            #expect(await replay.calls == [.live, .live])
        }
        let replay = RoomReplay(.legacy, "hue.group")
        let api = try replay.adapter()
        let room = try await api.perform(operation: "devices", input: .object([:]))
        #expect(room["items"]?.arrayValue?.first?["canLight"] == .bool(false))
        let version = try #require(room["version"]?.stringValue)
        await #expect(throws: ComponentAdapterError.conflict) { try await change(api, version: version, command: "off") }
        #expect(await replay.calls == [.live, .live])
    }

    @Test func readOnlyAndOfflineRoomsHideActions() async throws {
        for tag in ["hue.dim", "smartthings.dim"] {
            for api in [try RoomReplay(.confirmed, tag, start: -1).adapter(), try RoomReplay(.confirmed, tag).adapter(controls: [])] {
                let room = try await api.perform(operation: "devices", input: .object([:]))
                let rows = try #require(room["items"]?.arrayValue)
                #expect(rows.first?["canLight"] == .bool(false))
                #expect(rows.first?["canDim"] == .bool(false))
                #expect(rows.last?["canScene"] == .bool(false))
            }
        }
    }

    @Test func deviceControlFramesNeverReplayALostMutation() async throws {
        for tag in ["hue.dim", "smartthings.dim"] {
            let ok = RoomReplay(.confirmed, tag, finish: 39)
            let api = try ok.wireAdapter()
            let result = try await change(api, version: api.live().version)
            #expect(result["items"]?.arrayValue?.first?["level"] == .string("39"))
            #expect(await ok.calls == [.live, .live, .live, .level, .live])

            let lost = RoomReplay(.confirmed, tag, fault: .lostReceipt)
            let uncertain = try lost.wireAdapter()
            let version = try await uncertain.live().version
            await #expect(throws: ComponentAdapterError.unknown) {
                try await change(uncertain, version: version)
            }
            #expect(await lost.calls == [.live, .live, .live, .level])
        }
    }
}
