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
        guard result["isError"] == nil || result["isError"] == .bool(false),
              let blocks = result["content"]?.arrayValue, blocks.count == 1, blocks[0]["type"] == .string("text"),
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

    /// Every control requires the read operation for both checks. A preset
    /// cannot bypass a separately disabled light operation.
    static func enabled(_ operation: String, in operations: Set<String>) -> Bool {
        switch operation {
        case "devices": operations.contains("devices")
        case "light": operations.isSuperset(of: ["devices", "light"])
        case "scene": operations.isSuperset(of: ["devices", "light", "scene"])
        default: false
        }
    }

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
        var basis: [CJ] = [.string(lease), .string(resource), .array(pins), .string(text)]
        if !room.confirmedSingles.isEmpty {
            basis.append(.array(room.confirmedSingles.sorted().map(CJ.string)))
        }
        let version = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(.array(basis)))
        return (rows,version)
    }

    func result(_ rows:[CJ], status:String, version:String) -> CJ {
        let projected: [CJ] = rows.map { row in
            var object = row.objectValue ?? [:]
            let light = controls.contains("light") && HomeRoom.permits(row, dim: false)
            object["canLight"] = .bool(light)
            if row["integration"] != nil {
                object["canDim"] = .bool(light && HomeRoom.permits(row, dim: true))
            }
            let preset = controls.isSuperset(of: ["light", "scene"]) && row["kind"] == .string("preset") &&
                rows.contains { $0["id"] == row["state"] && HomeRoom.permits($0, dim: true) }
            object["canScene"] = .bool(preset)
            return .object(object)
        }
        return .object(["source":.string(instance),"room":.string(room.name),"resource":.string(resource),
                 "asOf":.string(Date.now.ISO8601Format()),"status":.string(status),
                 "version":.string(version),"items":.array(projected)])
    }

    /// A level can be rounded on the way through the device and HA. Bound
    /// that tolerance to one percentage point and reject the unchanged old
    /// value when it differs from the request (e.g. a delayed cloud event).
    private func confirms(_ row: CJ, previous: CJ, tool: HomeTool, level: Int?) -> Bool {
        guard ["id", "kind", "title", "integration", "capability"].allSatisfy({ row[$0] == previous[$0] }),
              HomeRoom.permits(row, dim: level != nil),
              row["state"] == .string(tool == .off ? "off" : "on") else { return false }
        guard let level else { return true }
        guard let raw = row["level"]?.stringValue, let percent = Int(raw),
              (1...100).contains(percent), abs(percent - level) <= 1 else { return false }
        return percent == level || row["level"] != previous["level"]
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
              HomeRoom.permits(observed, dim: level != nil),
              try await live(id:target).rows == [observed] else { throw ComponentAdapterError.conflict }
        var arguments: [String:CJ] = ["area":.string(room.name),"domain":.array([.string("light")]),"name":.string(target)]
        if let level { arguments["brightness"] = .number(Double(level)) }
        try Task.checkCancellation()
        let response = try await call(tool,arguments)
        // Require one matching entity AND observed state. A successful MCP
        // frame alone is not evidence of a lamp physically changing state.
        do {
            try Task.checkCancellation()
            let after = try await live(id:target)
            try Task.checkCancellation()
            guard response["response_type"] == .string("action_done"),
                  let data = response["data"], data.objectValue?.count == 2, data["failed"] == .array([]),
                  let successes = data["success"]?.arrayValue, (1...2).contains(successes.count),
                  successes.allSatisfy({ ($0["type"] == .string("area") && $0["name"] == .string(room.name)) ||
                                          ($0["type"] == .string("entity") && $0["id"] == .string(target)) }),
                  successes.filter({ $0["type"] == .string("entity") }).count == 1,
                  let row = after.rows.first, confirms(row, previous: observed, tool: tool, level: level)
            else { throw ComponentAdapterError.unknown }
            return result(after.rows,status:"verified",version:after.version)
        } catch { throw ComponentAdapterError.unknown }
    }
}
