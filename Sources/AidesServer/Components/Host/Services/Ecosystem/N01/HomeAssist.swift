import AidesCore
import Foundation

/// Home Assistant Core 2026.12.3, mcp_server/server.py::_format_tool,
/// probatio 0.13.0. SHA-256 of the sorted complete, reviewed descriptors,
/// including namespaced names, titles, descriptions, schemas and annotations.
/// Never trust a new digest just because an instance advertises it.
enum HomeTool: String, CaseIterable, Sendable {
    case live = "homeassistant__GetLiveContext"
    case on = "intent__HassTurnOn"
    case off = "intent__HassTurnOff"
    case level = "light__HassLightSet"

    var pin: String {
        switch self {
        case .live: "40746b931dca22d886c6556ffdab8d7ffc8760b814824806569d60b795a16a43"
        case .on: "8f9b455198499003bbc863437478f5b79a78e2e362a7d750f0413fbf7027d5c5"
        case .off: "84701dd641669a7e68ae2b4aef1d430bb9ef2533c14895f2a61febe1c7db624f"
        case .level: "59d5d5f08d22c51141ffd282a943555fe10388c99c491760f557cb9528d21dc0"
        }
    }

    static func payload(_ result: CJ) throws -> CJ {
        guard let blocks = result["content"]?.arrayValue, blocks.count == 1, blocks[0]["type"] == .string("text"),
              let json = blocks[0]["text"]?.stringValue, json.utf8.count <= 524_288,
              let content = try? ComponentJSONDocument.decode(Data(json.utf8),path:"assist",maxDepth:10),
              content.objectValue != nil, content["error"] == nil else { throw ComponentAdapterError.invalid }
        return content
    }
}

struct HomeAssist: Sendable {
    let room: HomeRoom
    let resource, instance, lease: String
    var controls: Set<String> = []
    let call: @Sendable (HomeTool,[String:CJ]) async throws -> CJ

    func live(id: String? = nil) async throws -> (rows:[CJ], version:String) {
        var domains = Set(room.devices.map(\.domain))
        domains.remove("preset")
        var arguments: [String:CJ] = ["area":.string(room.name),"domain":.array(domains.sorted().map(CJ.string))]
        if let id {
            arguments["name"] = .string(id)
            arguments["domain"] = .array([.string("light")])
        }
        let payload = try await call(.live,arguments)
        guard let text = payload["result"]?.stringValue else { throw ComponentAdapterError.invalid }
        let rows = try room.project(text,exact:id)
        // An exposure, binding, account generation, state or descriptor change
        // invalidates the proposal. Never return the underlying context.
        let pins = HomeTool.allCases.map { CJ.string($0.pin) }
        let version = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(.array([
            .string(lease),.string(resource),.array(pins),.string(text)
        ])))
        return (rows,version)
    }

    func result(_ rows:[CJ], status:String, version:String) -> CJ {
        let projected: [CJ] = rows.map { row in
            var object = row.objectValue ?? [:]
            object["canLight"] = .bool(controls.contains("light") && row["kind"] == .string("light") &&
                (row["state"] == .string("on") || row["state"] == .string("off")))
            object["canScene"] = .bool(controls.contains("scene") && row["kind"] == .string("preset"))
            return .object(object)
        }
        return .object(["source":.string(instance),"room":.string(room.name),"resource":.string(resource),
                 "asOf":.string(Date.now.ISO8601Format()),"status":.string(status),
                 "version":.string(version),"items":.array(projected)])
    }

    func perform(operation:String, input:CJ) async throws -> CJ {
        if operation == "devices" {
            let snapshot = try await live()
            let status = snapshot.rows.isEmpty ? "empty" : snapshot.rows.count == room.devices.count ? "ok" : "partial"
            return result(snapshot.rows,status:status,version:snapshot.version)
        }
        guard input["resource"] == .string(resource), let id = input["id"]?.stringValue,
              let selected = room.devices.first(where:{ $0.id == id }),
              let version = input["version"]?.stringValue, version.utf8.count == 64
        else { throw ComponentAdapterError.denied }

        let target: String, tool: HomeTool, level: Int?
        switch (operation,selected.domain) {
        case ("scene","preset"):
            guard let light = selected.presetTarget, let percent = selected.presetLevel,
                  input["target"] == .string(light), input["percent"] == .string(String(percent))
            else { throw ComponentAdapterError.denied }
            target = light
            level = percent
            tool = .level
        case ("light","light"):
            target = id
            switch input["command"]?.stringValue {
            case "on", "off":
                guard input["brightness"] == nil else { throw ComponentAdapterError.invalid }
                tool = input["command"] == .string("on") ? .on : .off
                level = nil
            case "brightness":
                guard let percent = input["brightness"]?.intValue, (1...100).contains(percent)
                else { throw ComponentAdapterError.invalid }
                tool = .level
                level = percent
            default: throw ComponentAdapterError.invalid
            }
        default: throw ComponentAdapterError.denied
        }
        let before = try await live()
        guard before.version == version, let observed = before.rows.first(where:{ $0["id"] == .string(target) }),
              observed["kind"] == .string("light"), [.string("on"),.string("off")].contains(observed["state"] ?? .null),
              try await live(id:target).rows == [observed] else { throw ComponentAdapterError.conflict }
        var arguments: [String:CJ] = ["area":.string(room.name),"domain":.array([.string("light")]),"name":.string(target)]
        if let level { arguments["brightness"] = .number(Double(level)) }
        try Task.checkCancellation()
        let response = try await call(tool,arguments)
        // Require one matching entity AND observed state. A successful MCP
        // frame alone is not evidence of a lamp physically changing state.
        do {
            let after = try await live(id:target)
            guard response["response_type"] == .string("action_done"),
                  let data = response["data"], data["failed"] == .array([]),
                  let successes = data["success"]?.arrayValue, (1...2).contains(successes.count),
                  successes.allSatisfy({ ($0["type"] == .string("area") && $0["name"] == .string(room.name)) ||
                                          ($0["type"] == .string("entity") && $0["id"] == .string(target)) }),
                  successes.filter({ $0["type"] == .string("entity") }).count == 1,
                  let row = after.rows.first, row["state"] == .string(tool == .off ? "off" : "on"),
                  level == nil || row["level"]?.stringValue == level.map(String.init)
            else { throw ComponentAdapterError.unknown }
            return result(after.rows,status:"verified",version:after.version)
        } catch { throw ComponentAdapterError.unknown }
    }
}
