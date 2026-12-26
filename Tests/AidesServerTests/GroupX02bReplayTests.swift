import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic HTTP exchange only. The real MCP codec, descriptor checks,
/// Assist text projection, preflight and readback run without a socket.
private actor SmartThingsReplay {
    static let url = URL(string: "https://ha.example/lab/api/mcp/assist")!
    static let resource = "Study|light.desk=Desk@smartthings.dim"
    static let header = "Live Context: An overview of the areas and the devices in this smart home:\n"
    static let lamp = """
    - names: Desk, aides.smartthings.dim, light.desk
      domain: light
      state: 'on'
      areas: Study
      attributes:
        brightness: '102'
        brightness_pct: '40'

    """
    static let off = """
    - names: Desk, aides.smartthings.dim, light.desk
      domain: light
      state: 'off'
      areas: Study
      attributes:
        brightness: null

    """
    static let sensors = """
    - names: Air, sensor.air, aides.smartthings.temperature
      domain: sensor
      state: '71.6'
      areas: Study
      attributes:
        device_class: temperature
        unit_of_measurement: °F
    - names: Humidity, sensor.hum, aides.smartthings.humidity
      domain: sensor
      state: '53.2'
      areas: Study
      attributes:
        device_class: humidity
        unit_of_measurement: '%'
    - names: Hall outlet, switch.strip
      domain: switch
      state: 'on'
      areas: Study

    """

    // Reduced test-only schemas. Production uses the complete pinned descriptors.
    static func descriptor(_ tool: HomeTool) -> CJ {
        let text = CJ.object(["type": .string("string")])
        var fields: [String: CJ] = [
            "area": text, "name": text,
            "domain": .object(["type": .string("array"), "items": text])
        ]
        if tool == .level { fields["brightness"] = .object(["type": .string("integer")]) }
        return .object(["name": .string(tool.rawValue),
                        "annotations": .object(["readOnlyHint": .bool(tool == .live)]),
                        "inputSchema": .object(["type": .string("object"), "properties": .object(fields)])])
    }

    enum Delivery { case normal, delayed, lost }
    var snapshot = lamp
    var delivery = Delivery.normal
    var writes = [HomeTool]()
    var granted = true
    func emit(_ value: String) { snapshot = value }
    func revoke() { granted = false }
    func setDelivery(_ value: Delivery) { delivery = value }
    func check() throws {
        guard granted else { throw ComponentAdapterError.denied }
    }

    nonisolated func adapter(_ resource: String = resource, lease: String = "lab-a") throws -> HomeAssist {
        let client = RemoteMCPClient(exchange: { try await self.exchange($0, write: $1) },
                                     check: { try await self.check() })
        return try HomeAssist(room: HomeRoom(resource), resource: resource, instance: "Lab",
                              lease: lease, controls: ["light", "scene"]) { tool, args in
            let pin = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(Self.descriptor(tool)))
            return try HomeTool.payload(await client.call(url: Self.url, tool: tool.rawValue,
                                                          schemaDigest: pin, arguments: args, write: tool != .live))
        }
    }

    func exchange(_ request: URLRequest, write: Bool) throws -> (Data, HTTPURLResponse) {
        #expect(request.url == Self.url)
        #expect(request.httpMethod == "POST")
        let rpc = try ComponentJSONDocument.decode(request.httpBody ?? Data(), path: "replay")
        func response(_ status: Int) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: Self.url, statusCode: status, httpVersion: nil,
                                         headerFields: ["Content-Type": "application/json"]))
        }
        let result: CJ
        switch rpc["method"] {
        case .string("initialize"):
            result = .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object(["tools": .object([:])])])
        case .string("notifications/initialized"), .string("notifications/cancelled"):
            return try (Data(), response(202))
        case .string("tools/list"):
            result = .object(["tools": .array(HomeTool.allCases.map(Self.descriptor))])
        case .string("tools/call"):
            let params = try #require(rpc["params"])
            let tool = try #require(HomeTool(rawValue: params["name"]?.stringValue ?? ""))
            let args = try #require(params["arguments"])
            #expect(args["area"] == .string("Study"))
            #expect(write == (tool != .live))
            let body: CJ
            if tool == .live {
                body = .object(["result": .string(Self.header + snapshot)])
            } else {
                #expect(args["name"] == .string("light.desk"))
                #expect(args["domain"] == .array([.string("light")]))
                writes.append(tool)
                if tool == .level { #expect(args["brightness"] == .number(70)) }
                if delivery != .delayed {
                    if tool == .level {
                        snapshot = Self.lamp.replacingOccurrences(of: "'102'", with: "'180'")
                            .replacingOccurrences(of: "'40'", with: "'71'")
                    } else { snapshot = tool == .off ? Self.off : Self.lamp }
                }
                if delivery == .lost { throw URLError(.timedOut) }
                let entity = CJ.object(["type": .string("entity"), "id": .string("light.desk")])
                body = .object(["response_type": .string("action_done"),
                                "data": .object(["success": .array([entity]), "failed": .array([])])])
            }
            let text = try String(decoding: JSONEncoder.sortedComponent(body), as: UTF8.self)
            result = .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])])])
        default: throw ComponentAdapterError.invalid
        }
        let packet = CJ.object(["jsonrpc": .string("2.0"), "result": result, "id": rpc["id"] ?? .null])
        return try (JSONEncoder.sortedComponent(packet), response(200))
    }
}

@Suite(.serialized)
struct GroupX02bReplayTests {
    private typealias Lab = SmartThingsReplay

    private func proposal(_ api: HomeAssist, _ command: String = "brightness") async throws -> CJ {
        let version = try await api.live().version
        var args: [String: CJ] = ["resource": .string(api.resource), "id": .string("light.desk"),
                                  "version": .string(version), "command": .string(command)]
        if command == "brightness" { args["brightness"] = .number(70) }
        return .object(args)
    }

    @Test func roomUsesOnlySelectedLightAndHumidityAndTemperature() async throws {
        let lab = Lab()
        let resource = Lab.resource + "|sensor.air=Air@smartthings.temperature|sensor.hum=Humidity@smartthings.humidity"
        let api = try lab.adapter(resource)
        await lab.emit(Lab.lamp + Lab.sensors)
        let result = try await api.perform(operation: "devices", input: .object([:]))
        let rows = try #require(result["items"]?.arrayValue)
        try #require(rows.count == 3)
        #expect(rows.allSatisfy { $0["integration"] == .string("smartthings") && $0["sampledAt"] == .string("") })
        #expect(rows[0]["canDim"] == .bool(true))
        #expect(rows[1]["state"] == .string("71.6") && rows[1]["unit"] == .string("°F"))
        #expect(rows[2]["state"] == .string("53.2") && rows[2]["unit"] == .string("%"))
        await lab.emit(Lab.sensors.replacingOccurrences(of: "53.2", with: "unknown"))
        let partial = try await api.perform(operation: "devices", input: .object([:]))
        #expect(partial["status"] == .string("partial"))
        #expect(partial["items"]?.arrayValue?.last?["state"] == .string("unknown"))
        await lab.emit(Lab.lamp.replacingOccurrences(of: "light.desk", with: "light.other"))
        #expect(try await api.perform(operation: "devices", input: .object([:]))["status"] == .string("empty"))
        #expect(await lab.writes.isEmpty)
    }

    @Test func switchesScenesAndUnobservedLevelsAreNotDimmable() async throws {
        for id in ["switch.strip", "lock.door", "alarm_control_panel.home", "script.run", "scene.night"] {
            #expect(throws: ComponentAdapterError.denied) { try HomeRoom("Study|" + id + "=Desk@smartthings.power") }
        }
        let lab = Lab()
        let power = try lab.adapter(Lab.resource.replacingOccurrences(of: ".dim", with: ".power"))
        await lab.emit(Lab.lamp.replacingOccurrences(of: ".dim", with: ".power"))
        let result = try await power.perform(operation: "devices", input: .object([:]))
        #expect(result["items"]?.arrayValue?.first?["canLight"] == .bool(true))
        #expect(result["items"]?.arrayValue?.first?["canDim"] == .bool(false))
        await #expect(throws: ComponentAdapterError.self) {
            try await power.perform(operation: "light", input: proposal(power))
        }
        let api = try lab.adapter()
        for state in ["unavailable", "unknown", "off", "on"] {
            await lab.emit(Lab.off.replacingOccurrences(of: "'off'", with: "'\(state)'"))
            let reply = try await api.perform(operation: "devices", input: .object([:]))
            let row = try #require(reply["items"]?.arrayValue?.first)
            #expect(row["canDim"] == .bool(false))
            #expect(row["canLight"] == .bool(state == "on" || state == "off"))
            await #expect(throws: ComponentAdapterError.self) {
                try await api.perform(operation: "light", input: proposal(api))
            }
        }
        #expect(await lab.writes.isEmpty)
    }

    @Test func presetCannotEscalateARestrictedLamp() async throws {
        let lab = Lab()
        let binding = Lab.resource + "|preset.focus=Focus>light.desk@70"
        #expect(throws: ComponentAdapterError.denied) {
            try HomeRoom(binding.replacingOccurrences(of: ".dim", with: ".power"))
        }
        let api = try lab.adapter(binding)
        for context in [Lab.off, Lab.lamp] {
            await lab.emit(context)
            let room = try await api.perform(operation: "devices", input: .object([:]))
            #expect(room["items"]?.arrayValue?.last?["canScene"] == .bool(context == Lab.lamp))
            let version = try #require(room["version"])
            let input = CJ.object(["resource": .string(binding), "id": .string("preset.focus"),
                                   "target": .string("light.desk"), "percent": .string("70"), "version": version])
            if context == Lab.off {
                await #expect(throws: ComponentAdapterError.conflict) { try await api.perform(operation: "scene", input: input) }
                #expect(await lab.writes.isEmpty)
            } else {
                let receipt = try await api.perform(operation: "scene", input: input)
                #expect(receipt["status"] == .string("verified"))
                #expect(await lab.writes == [.level])
            }
        }
    }

    @Test func powerAndQuantizedLevelObservedOnce() async throws {
        let lab = Lab()
        let api = try lab.adapter()
        for (command, state) in [("off", "off"), ("on", "on"), ("brightness", "on")] {
            let receipt = try await api.perform(operation: "light", input: proposal(api, command))
            #expect(receipt["status"] == .string("verified"))
            #expect(receipt["items"]?.arrayValue?.first?["state"] == .string(state))
            if command == "brightness" { #expect(receipt["items"]?.arrayValue?.first?["level"] == .string("71")) }
        }
        #expect(await lab.writes == [.off, .on, .level])
    }

    @Test func movedHiddenReboundOrRevokedStopsBeforeDispatch() async throws {
        let lab = Lab()
        let api = try lab.adapter()
        let approved = try await proposal(api)
        let other = try lab.adapter(lease: "lab-b")
        await #expect(throws: ComponentAdapterError.conflict) { try await other.perform(operation: "light", input: approved) }
        for changed in [Lab.lamp.replacingOccurrences(of: "Study", with: "Upstairs"),
                        Lab.lamp.replacingOccurrences(of: "domain: light", with: "domain: switch"),
                        Lab.lamp.replacingOccurrences(of: ".dim", with: ".power"),
                        Lab.lamp + Lab.lamp, ""] {
            await lab.emit(changed)
            await #expect(throws: ComponentAdapterError.self) { try await api.perform(operation: "light", input: approved) }
        }
        await lab.emit(Lab.lamp)
        await lab.revoke()
        await #expect(throws: ComponentAdapterError.denied) { try await api.perform(operation: "light", input: approved) }
        #expect(await lab.writes.isEmpty)
    }

    @Test func cloudDelayAndLostAcknowledgementNeverReplay() async throws {
        for delivery in [Lab.Delivery.delayed, .lost] {
            let lab = Lab()
            let api = try lab.adapter()
            await lab.setDelivery(delivery)
            let approved = try await proposal(api)
            await #expect(throws: ComponentAdapterError.unknown) { try await api.perform(operation: "light", input: approved) }
            let recovered = try await api.live()
            #expect(recovered.rows.first?["level"] == .string(delivery == .lost ? "71" : "40"))
            #expect(await lab.writes == [.level])
        }
    }
}
