import AidesCore
import Foundation

/// These declarations belong to the Area resource, never to the model or
/// device name. Assist does not identify the bridge, group members or strips.
/// Only an explicitly identified single lamp can be a control candidate.
enum HueMapping {
    static func validate(domain: String, capability: String) throws {
        switch domain {
        case "light" where ["power", "dim", "group"].contains(capability): return
        case "sensor" where ["temperature", "illuminance"].contains(capability): return
        default: throw ComponentAdapterError.denied
        }
    }

    static func accepts(_ match: [String: String], capability: String) -> Bool {
        guard let domain = match["domain"], let state = match["state"],
              (try? validate(domain: domain, capability: capability)) != nil else { return false }
        let offline = ["unknown", "unavailable"].contains(state)
        if domain == "light" {
            guard match["attr.device_class"] == nil, match["attr.unit_of_measurement"] == nil else { return false }
            if offline { return true }
            return (state == "on" || state == "off") && HomeLightReading.validBrightness(match, on: state == "on")
        }
        let kind = match["attr.device_class"], unit = match["attr.unit_of_measurement"]
        let units = capability == "temperature" ? ["°C", "°F", "K"] : ["lx"]
        guard kind == nil || kind == capability, unit.map(units.contains) ?? true else { return false }
        if offline { return true }
        guard kind == capability, unit != nil, state.utf8.count <= 32,
              state.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil,
              let value = Decimal(string: state, locale: Locale(identifier: "en_US_POSIX")) else { return false }
        switch unit {
        case "°C": return value >= -273.15
        case "°F": return value >= -459.67
        default: return value >= 0
        }
    }
}
