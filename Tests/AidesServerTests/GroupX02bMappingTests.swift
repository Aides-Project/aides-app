import Foundation
import Testing
@testable import AidesServer

struct GroupX02bMappingTests {
    @Test func onlyExplicitLightAndSensorPairs() throws {
        for domain in ["light", "sensor", "switch", "climate", "cover", "fan", "lock",
                       "scene", "script", "preset", "alarm_control_panel", "binary_sensor"] {
            for capability in ["power", "dim", "temperature", "humidity", "level", "illuminance", "group", ""] {
                if domain == "light" && ["power", "dim"].contains(capability) ||
                    domain == "sensor" && ["temperature", "humidity"].contains(capability) {
                    try SmartThingsMapping.validate(domain: domain, capability: capability)
                } else {
                    #expect(throws: ComponentAdapterError.denied) {
                        try SmartThingsMapping.validate(domain: domain, capability: capability)
                    }
                    #expect(!SmartThingsMapping.accepts(["domain": domain, "state": "unknown"], capability: capability))
                }
            }
        }
    }

    @Test func sensorPrecisionUnitsAndGaps() {
        func accepts(_ kind: String, _ unit: String?, _ state: String, as mode: String? = nil) -> Bool {
            var row = ["domain": "sensor", "state": state, "attr.device_class": kind]
            row["attr.unit_of_measurement"] = unit
            return SmartThingsMapping.accepts(row, capability: mode ?? kind)
        }
        for (unit, value) in [("°C", "-2.8"), ("°C", "-273.15"), ("°F", "-459.67"), ("K", "0")] {
            #expect(accepts("temperature", unit, value))
        }
        for (unit, value) in [("°C", "-273.16"), ("°F", "-459.68"), ("K", "-1"), ("C", "20"), ("%", "54")] {
            #expect(!accepts("temperature", unit, value))
        }
        for value in ["0", "0.5", "47.25", "100.00"] { #expect(accepts("humidity", "%", value)) }
        for value in ["-1", "100.000000000000001", "nan", "inf", "0x1", ".5", "3e2", "2\n", "no data"] {
            #expect(!accepts("humidity", "%", value))
        }
        #expect(!accepts("humidity", nil, "42"))
        #expect(!accepts("temperature", "°C", "42", as: "humidity"))
        for gap in ["unknown", "unavailable"] {
            #expect(accepts("humidity", nil, gap))
            #expect(!accepts("humidity", "°C", gap))
            #expect(!accepts("humidity", "%", gap, as: "temperature"))
        }
    }

    @Test func assistBrightnessUsesBothScales() {
        func accepts(_ percent: String?, raw: String? = nil, state: String = "on") -> Bool {
            var row = ["domain": "light", "state": state]
            row["attr.brightness_pct"] = percent
            row["attr.brightness"] = raw
            return SmartThingsMapping.accepts(row, capability: "dim")
        }
        for byte in 1...255 {
            let percent = max(1, (byte * 100 + 127) / 255)
            #expect(accepts(String(percent), raw: String(byte)))
            #expect(!accepts(String(percent - 1), raw: String(byte)))
        }
        #expect(accepts(nil, raw: "null", state: "off"))
        #expect(accepts("0", raw: "0", state: "off"))
        #expect(accepts(nil))
        #expect(!accepts("0"))
        #expect(!accepts("40", raw: "256"))
        #expect(!accepts("40", state: "open"))
        #expect(!accepts(nil, raw: "125"))
        for percent in ["-1", "+1", "040", "40%", "40.5", "101"] { #expect(!accepts(percent)) }
        #expect(!SmartThingsMapping.accepts(["domain": "light", "state": "on", "attr.device_class": "outlet"],
                                            capability: "power"))
    }
}
