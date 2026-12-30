import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor HomeSimulator {
    var calls = [HomeTool]()
    static let resource = EcoN01RoomTests.room.replacingOccurrences(of: "=Desk|", with: "=Desk@single.v1|")
    var state = EcoN01RoomTests.lamp.replacingOccurrences(of: "Desk, light.desk", with: "Desk, light.desk, aides.single.v1")
    var writes = 0
    let disconnect, ignored: Bool
    init(disconnect:Bool = false, ignored:Bool = false) {
        self.disconnect = disconnect
        self.ignored = ignored
    }

    func send(_ tool: HomeTool,_ args: [String:CJ]) throws -> CJ {
        calls.append(tool)
        #expect(args["area"] == .string("Study"))
        if tool == .live {
            if writes > 0 && disconnect { throw ComponentAdapterError.unavailable }
            return .object(["result":.string(EcoN01RoomTests.header + state)])
        }
        #expect(args["domain"] == .array([.string("light")]))
        #expect(args["name"] == .string("light.desk"))
        writes += 1
        if !ignored {
            switch tool {
            case .level:
                #expect(args["brightness"] == .number(70))
                state = state.replacingOccurrences(of:"'40'",with:"'70'")
            case .off: state = state.replacingOccurrences(of:"'on'",with:"'off'")
            case .on: state = state.replacingOccurrences(of:"'off'",with:"'on'")
            case .live: Issue.record("Unexpected mutation")
            }
        }
        return .object(["response_type":.string("action_done"),"data":.object([
            "success":.array([.object(["type":.string("entity"),"id":.string("light.desk")])]),"failed":.array([])
        ])])
    }

    nonisolated func adapter(confirmed: Bool = true) throws -> HomeAssist {
        let resource = Self.resource
        let room = try HomeRoom(resource, confirmedSingles: confirmed ? ["light.desk"] : [])
        return HomeAssist(room:room,resource:resource,instance:"Home",lease:"synthetic",controls:["light","scene"]) {
            try await self.send($0,$1)
        }
    }
}

struct EcoN01AssistTests {
    func input(_ version: String, scene:Bool = false) -> CJ {
        var body: [String:CJ] = ["resource":.string(HomeSimulator.resource),"version":.string(version)]
        if scene {
            body["id"] = .string("preset.focus")
            body["target"] = .string("light.desk")
            body["percent"] = .string("70")
        } else {
            body["id"] = .string("light.desk")
            body["command"] = .string("off")
        }
        return .object(body)
    }

    @Test func manualSelectionNeedsFreshConfirmationForLampAndPreset() async throws {
        let simulation = HomeSimulator()
        let unconfirmed = try simulation.adapter(confirmed: false)
        let confirmed = try simulation.adapter()
        let snapshot = try await unconfirmed.perform(operation: "devices", input: .object([:]))
        let rows = try #require(snapshot["items"]?.arrayValue)
        #expect(rows.first?["id"] == .string("light.desk") && rows.first?["level"] == .string("40"))
        #expect(rows.first?["canLight"] == .bool(false) && rows.last?["canScene"] == .bool(false))
        let version = try #require(snapshot["version"]?.stringValue)
        let active = try await confirmed.live().version
        #expect(version != active)
        for (op, scene) in [("light", false), ("scene", true)] {
            for (api, pin) in [(unconfirmed, version), (unconfirmed, active), (confirmed, version)] {
                await #expect(throws: ComponentAdapterError.conflict) {
                    try await api.perform(operation: op, input: input(pin, scene: scene))
                }
            }
        }
        #expect(await simulation.writes == 0)
    }

    @Test func preflightReadBackAndExpiry() async throws {
        let simulation = HomeSimulator()
        let api = try simulation.adapter()
        let version = try await api.live().version
        let response = try await api.perform(operation:"light",input:input(version))
        #expect(response["status"] == .string("verified"))
        #expect(await simulation.calls == [.live,.live,.live,.off,.live])
        await #expect(throws: ComponentAdapterError.conflict) {
            try await api.perform(operation:"light",input:input(version))
        }
        #expect(await simulation.writes == 1)
    }

    @Test func presetCannotBecomeServerScene() async throws {
        let simulation = HomeSimulator()
        let api = try simulation.adapter()
        let body = try await input(api.live().version,scene:true)
        var changed = try #require(body.objectValue)
        changed["id"] = .string("scene.read")
        let invalid = CJ.object(changed)
        await #expect(throws: ComponentAdapterError.denied) { try await api.perform(operation:"scene",input:invalid) }
        let result = try await api.perform(operation:"scene",input:body)
        #expect(result["items"]?.arrayValue?.first?["level"] == .string("70"))
        #expect(await simulation.writes == 1)
    }

    @Test func failedConfirmationIsNeverReplayed() async throws {
        for simulation in [HomeSimulator(disconnect:true),HomeSimulator(ignored:true)] {
            let api = try simulation.adapter()
            let request = try await input(api.live().version)
            await #expect(throws: ComponentAdapterError.unknown) { try await api.perform(operation:"light",input:request) }
            #expect(await simulation.writes == 1)
        }
    }
}
