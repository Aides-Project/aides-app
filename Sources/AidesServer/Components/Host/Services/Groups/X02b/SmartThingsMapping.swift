import Foundation

/// Validates a user-selected SmartThings mapping against an exposed Home
/// Assistant entity. Neither a name nor a SmartThings switch capability is
/// evidence of a lamp. Room, entity and mapping aliases are bound by HomeRoom.
enum SmartThingsMapping {
    private static func supports(domain: String, capability: String) -> Bool {
        switch (domain, capability) {
        case ("sensor", "temperature"), ("sensor", "humidity"),
             ("light", "power"), ("light", "dim"): true
        default: false
        }
    }

    static func validate(domain: String, capability: String) throws {
        guard supports(domain: domain, capability: capability) else {
            throw ComponentAdapterError.denied
        }
    }

    static func accepts(_ match: [String: String], capability: String) -> Bool {
        guard let domain = match["domain"], supports(domain: domain, capability: capability),
              let state = match["state"] else { return false }
        let offline = state == "unknown" || state == "unavailable"
        if domain == "light" {
            guard match["attr.device_class"] == nil, match["attr.unit_of_measurement"] == nil else { return false }
            if offline { return true }
            guard state == "on" || state == "off" else { return false }
            return HomeLightReading.validBrightness(match, on: state == "on")
        }

        // Unavailable sensors may lose attributes. Never replace an outage
        // with a zero or silently relabel a reading after a unit/class change.
        let kind = match["attr.device_class"]
        let unit = match["attr.unit_of_measurement"]
        if let kind, kind != capability { return false }
        if let unit, !HomeRoom.checkedSensor("1", unit: unit, kind: capability) { return false }
        if offline { return true }
        guard kind == capability, let unit, state.utf8.count <= 32,
              state.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil,
              let value = Decimal(string: state, locale: Locale(identifier: "en_US_POSIX")) else { return false }
        switch unit {
        case "%": return (0...100).contains(value)
        case "°C": return value >= -273.15
        case "°F": return value >= -459.67
        case "K": return value >= 0
        default: return false
        }
    }
}

enum HomeLightReading {
    /// Assist may omit brightness for an off or power-only lamp. In that
    /// case HomeRoom.permits also withholds dimming until a level is observed.
    static func validBrightness(_ match: [String: String], on: Bool) -> Bool {
        let raw = match["attr.brightness"]
        guard let reported = match["attr.brightness_pct"] else {
            return raw == nil || raw == "null"
        }
        guard let percent = Int(reported), String(percent) == reported,
              (0...100).contains(percent), !on || percent > 0 else { return false }
        guard let raw else { return true }
        guard let byte = Int(raw), String(byte) == raw, (0...255).contains(byte) else { return false }
        // Home Assistant Core 2026.12.3, components/homeassistant/llm.py
        let rounded = Int((Double(byte) / 255 * 100).rounded())
        return percent == (byte > 0 ? max(1, rounded) : 0)
    }
}
