import AidesCore
import Foundation

/// A resource is an explicit, user-managed room inventory. Values never come
/// from free-text prompts or the server. A preset is one known light effect,
/// never a call to a mutable scene, script or arbitrary Home Assistant service.
struct HomeRoom: Sendable {
    struct Device: Sendable, Equatable {
        let id, title, domain: String
        var mapping: String?
        var single = false
        var presetTarget: String?
        var presetLevel: Int?
    }
    let name: String
    let devices: [Device]
    let confirmedSingles: Set<String>

    static func label(_ value: String) -> Bool {
        (1...96).contains(value.utf8.count) &&
            value.trimmingCharacters(in:.whitespacesAndNewlines) == value &&
            value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || " -_().·".unicodeScalars.contains($0)
            }
    }

    init(_ resource: String, confirmedSingles: Set<String> = []) throws {
        let parts = resource.components(separatedBy:"|")
        guard resource.utf8.count <= 512, (2...17).contains(parts.count), Self.label(parts[0])
        else { throw ComponentAdapterError.denied }
        name = parts[0]
        var result = [Device](), ids = Set<String>(), titles = Set<String>()
        for pair in parts.dropFirst() {
            let fields = pair.components(separatedBy:"=")
            guard fields.count == 2, fields[0].wholeMatch(of: /[a-z]+\.[a-z0-9_]{1,80}/) != nil,
                  ids.insert(fields[0]).inserted else { throw ComponentAdapterError.denied }
            let domain = String(fields[0].prefix { $0 != "." })
            let recipe = fields[1].components(separatedBy:">")
            var declaration = recipe[0].components(separatedBy:"@")
            let single = declaration.count > 1 && declaration.last == "single.v1"
            if single { declaration.removeLast() }
            guard declaration.count <= 2, Self.label(declaration[0]),
                  titles.insert(domain + "." + declaration[0].lowercased()).inserted
            else { throw ComponentAdapterError.denied }
            var device = Device(id:fields[0],title:declaration[0],domain:domain)
            if declaration.count == 2 {
                let pair = declaration[1].components(separatedBy:".")
                guard pair.count == 2 else { throw ComponentAdapterError.denied }
                switch pair[0] {
                case "hue": try HueMapping.validate(domain: domain, capability: pair[1])
                case "smartthings": try SmartThingsMapping.validate(domain: domain, capability: pair[1])
                default: throw ComponentAdapterError.denied
                }
                device.mapping = declaration[1]
            }
            if single {
                guard domain == "light", device.mapping != "hue.group" else { throw ComponentAdapterError.denied }
                device.single = true
            }
            if domain == "preset", recipe.count == 2 {
                let effect = recipe[1].components(separatedBy:"@")
                guard effect.count == 2, effect[0].hasPrefix("light."),
                      let level = Int(effect[1]), String(level) == effect[1], (1...100).contains(level)
                else { throw ComponentAdapterError.denied }
                device.presetTarget = effect[0]
                device.presetLevel = level
            } else if !["light","sensor","scene"].contains(domain) || recipe.count != 1 {
                throw ComponentAdapterError.denied
            }
            result.append(device)
        }
        for target in result.compactMap(\.presetTarget) {
            guard let lamp = result.first(where: { $0.id == target }),
                  lamp.mapping == nil || lamp.mapping?.hasSuffix(".dim") == true
            else { throw ComponentAdapterError.denied }
        }
        guard confirmedSingles.isSubset(of: result.filter(\.single).map(\.id)) else { throw ComponentAdapterError.denied }
        self.confirmedSingles = confirmedSingles
        devices = result
    }

    /// Only the scalar subset emitted by Assist is accepted. No YAML tags,
    /// anchors, aliases, folded text or nested instructions are interpreted.
    static func records(_ text: String) throws -> [[String:String]] {
        let invalid = ComponentAdapterError.invalid
        let prefix = "Live Context: An overview of the areas and the devices in this smart home:\n"
        guard text.utf8.count <= 262_144, text.hasPrefix(prefix) else { throw invalid }
        let lines = text.dropFirst(prefix.count).split(separator:"\n")
        guard lines.count <= 4096 else { throw ComponentAdapterError.limit }
        var records = [[String:String]](), attributes = false
        for raw in lines {
            if raw.hasPrefix("- names: ") {
                guard records.count < 512 else { throw ComponentAdapterError.limit }
                records.append([:])
                attributes = false
            } else if raw == "  attributes:" {
                guard !attributes, !records.isEmpty else { throw invalid }
                attributes = true
                continue
            } else if !raw.hasPrefix(attributes ? "    " : "  ") { throw invalid }
            let line = raw.dropFirst(attributes ? 4 : 2)
            guard !records.isEmpty, let colon = line.firstIndex(of:":"),
                  line[colon...].hasPrefix(": ") else { throw invalid }
            let key = String(line[..<colon])
            guard key.wholeMatch(of: /[a-z_]{1,48}/) != nil,
                  attributes || ["names","domain","state","areas"].contains(key) else { throw invalid }
            var value = String(line[colon...].dropFirst(2))
            if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of:"''",with:"'")
            } else if value.hasPrefix("\"") {
                guard let decoded = try? JSONDecoder().decode(String.self,from:Data(value.utf8)) else { throw invalid }
                value = decoded
            } else if let first = value.first, "!&*|>{[".contains(first) { throw invalid }
            guard value.utf8.count <= 1024, value.rangeOfCharacter(from:.controlCharacters) == nil,
                  records[records.count-1].updateValue(value,forKey:attributes ? "attr."+key : key) == nil
            else { throw invalid }
        }
        return records
    }

    static func checkedSensor(_ state: String, unit: String, kind: String) -> Bool {
        let units = ["temperature":["°C","°F","K"], "humidity":["%"], "illuminance":["lx"],
                     "energy":["Wh","kWh","MWh","GWh","J","kJ","MJ","GJ"],
                     "power":["W","kW","MW","mW"]]
        return units[kind]?.contains(unit) == true && state.utf8.count <= 32 &&
            Double(state)?.isFinite == true && (kind != "illuminance" || (Double(state) ?? -1) >= 0)
    }

    /// A marked entity must never fall back through an unmarked room.
    /// Reject extra ID aliases, conflicting capability assertions and any
    /// indication of a grouped or segmented target, even in a legacy binding.
    private static func matches(_ device: Device, _ record: [String:String]) throws -> Bool {
        let names = record["names"]?.components(separatedBy: ", ") ?? []
        let ids = names.filter { $0.lowercased().hasPrefix(device.domain + ".") }
        guard ids == [device.id] else { throw ComponentAdapterError.conflict }
        guard names.first == device.title else { return false }
        let markers = names.filter { $0.lowercased().hasPrefix("aides.") }
        var required = device.mapping.map { ["aides." + $0] } ?? []
        if device.single { required.append("aides.single.v1") }
        guard markers.sorted() == required.sorted() else { return false }
        if device.domain == "light", device.mapping != "hue.group" {
            let compound = ["attr.entity_id", "attr.members", "attr.group", "attr.group_id",
                            "attr.segment", "attr.segment_id", "attr.segments", "attr.is_group"]
            guard !compound.contains(where: { record[$0] != nil }) else { return false }
        }
        guard let mapping = device.mapping else { return true }
        let parts = mapping.components(separatedBy: ".")
        switch parts[0] {
        case "hue": return HueMapping.accepts(record, capability: parts[1])
        case "smartthings": return SmartThingsMapping.accepts(record, capability: parts[1])
        default: return false
        }
    }

    static func permits(_ row: CJ, dim: Bool) -> Bool {
        guard row["kind"] == .string("light"), row["canLight"] == .bool(true),
              row["state"] == .string("on") || row["state"] == .string("off")
        else { return false }
        guard let capability = row["capability"] else { return row["integration"] == nil }
        guard capability == .string("dim") || capability == .string("power") else { return false }
        if !dim { return true }
        guard capability == .string("dim") else { return false }
        if row["integration"] == .string("homeassistant") { return true }
        guard row["state"] == .string("on"), let level = row["level"]?.stringValue.flatMap(Int.init)
        else { return false }
        return (1...100).contains(level)
    }

    private func row(_ device: Device, state: String, unit: String, level: String, sampledAt: String = "") -> CJ {
        var data: [String:CJ] = ["id":.string(device.id), "title":.string(device.title), "kind":.string(device.domain),
                                "state":.string(state), "unit":.string(unit), "level":.string(level)]
        // Only computed here from the binding and the validated Assist record.
        // HomeAssist further intersects this bit with the live operation grants.
        if device.domain == "light" { data["canLight"] = .bool(confirmedSingles.contains(device.id)) }
        // The 1.0.0 component has a closed response schema. Preserve its
        // exact shape on rooms without an explicit mapping.
        if devices.contains(where: { $0.mapping != nil }) {
            let parts = device.mapping?.components(separatedBy: ".")
            let fallback = device.domain == "light" ? "dim" : device.domain == "preset" ? "preset" : "read"
            data["integration"] = .string(parts?.first ?? "homeassistant")
            data["capability"] = .string(parts?.last ?? fallback)
            data["sampledAt"] = .string(sampledAt)
        }
        return .object(data)
    }

    func project(_ text: String, exact: String? = nil) throws -> [CJ] {
        let raw = try Self.records(text)
        if exact != nil && raw.count != 1 { throw ComponentAdapterError.conflict }
        var output = [CJ]()
        for device in devices where device.domain != "preset" && (exact == nil || device.id == exact) {
            // Assist omits entity_id and can perform substring matching.
            // Require an explicit voice alias equal to the exact approved ID.
            // Alias collisions must never resolve by order.
            let candidates = raw.filter {
                $0["domain"] == device.domain &&
                $0["areas"]?.components(separatedBy:", ").first == name &&
                $0["names"]?.components(separatedBy:", ").contains(device.id) == true
            }
            guard candidates.count <= 1 else { throw ComponentAdapterError.conflict }
            guard let match = candidates.first, try Self.matches(device, match),
                  let value = match["state"] else { continue }
            var state = value, unit = "", level = "", sampledAt = ""
            switch device.domain {
            case "sensor":
                unit = match["attr.unit_of_measurement"] ?? ""
                if !Self.checkedSensor(value,unit:unit,kind:match["attr.device_class"] ?? "") {
                    guard ["unknown","unavailable"].contains(value) else { continue }
                    unit = ""
                } else if let stamp = match["attr.last_updated"] {
                    // Core 2026.12.3 omits this. Never invent the sample time
                    // from the host observation time or an unrelated sensor.
                    sampledAt = try HomeHistory.date(.string(stamp)).ISO8601Format()
                }
            case "light":
                guard ["on","off","unknown","unavailable"].contains(value) else { throw ComponentAdapterError.invalid }
                if value == "on", let brightness = match["attr.brightness_pct"] {
                    guard let percent = Int(brightness), (0...100).contains(percent) else { throw ComponentAdapterError.invalid }
                    level = String(percent)
                }
            case "scene": state = "Home Assistant"
            default: throw ComponentAdapterError.denied
            }
            output.append(row(device, state: state, unit: unit, level: level, sampledAt: sampledAt))
        }
        if let exact {
            guard output.count == 1, output.first?["id"] == .string(exact) else { throw ComponentAdapterError.conflict }
        } else {
            for preset in devices {
                guard let target = preset.presetTarget, let level = preset.presetLevel,
                      output.contains(where:{ $0["id"] == .string(target) }) else { continue }
                output.append(row(preset, state: target, unit: "%", level: String(level)))
            }
        }
        return output
    }
}
