import AidesCore
import Foundation

/// A resource is an explicit, user-managed room inventory. Values never come
/// from free-text prompts or the server. A preset is one known light effect,
/// never a call to a mutable scene, script or arbitrary Home Assistant service.
struct HomeRoom: Sendable {
    struct Device: Sendable, Equatable {
        let id, title, domain: String
        var presetTarget: String?
        var presetLevel: Int?
    }
    let name: String
    let devices: [Device]

    static func label(_ value: String) -> Bool {
        (1...96).contains(value.utf8.count) &&
            value.trimmingCharacters(in:.whitespacesAndNewlines) == value &&
            value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || " -_().·".unicodeScalars.contains($0)
            }
    }

    init(_ resource: String) throws {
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
            guard Self.label(recipe[0]), titles.insert(domain + "." + recipe[0].lowercased()).inserted
            else { throw ComponentAdapterError.denied }
            var device = Device(id:fields[0],title:recipe[0],domain:domain)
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
        guard result.compactMap(\.presetTarget).allSatisfy(ids.contains) else { throw ComponentAdapterError.denied }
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
        let units = ["temperature":["°C","°F","K"], "humidity":["%"],
                     "energy":["Wh","kWh","MWh","GWh","J","kJ","MJ","GJ"],
                     "power":["W","kW","MW","mW"]]
        return units[kind]?.contains(unit) == true && state.utf8.count <= 32 &&
            Double(state)?.isFinite == true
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
            guard let match = candidates.first, match["names"]?.components(separatedBy:", ").first == device.title,
                  let value = match["state"] else { continue }
            var state = value, unit = "", level = ""
            switch device.domain {
            case "sensor":
                unit = match["attr.unit_of_measurement"] ?? ""
                if !Self.checkedSensor(value,unit:unit,kind:match["attr.device_class"] ?? "") {
                    guard ["unknown","unavailable"].contains(value) else { continue }
                    unit = ""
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
            output.append(.object(["id":.string(device.id),"title":.string(device.title),"kind":.string(device.domain),
                                  "state":.string(state),"unit":.string(unit),"level":.string(level)]))
        }
        if let exact {
            guard output.count == 1, output.first?["id"] == .string(exact) else { throw ComponentAdapterError.conflict }
        } else {
            for preset in devices {
                guard let target = preset.presetTarget, let level = preset.presetLevel,
                      output.contains(where:{ $0["id"] == .string(target) }) else { continue }
                output.append(.object(["id":.string(preset.id),"title":.string(preset.title),"kind":.string("preset"),
                                      "state":.string(target),"unit":.string("%"),"level":.string(String(level))]))
            }
        }
        return output
    }
}
