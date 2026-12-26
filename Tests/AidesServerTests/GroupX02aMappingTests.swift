import AidesCore
import Testing
@testable import AidesServer

struct GroupX02aMappingTests {
    @Test func closedScopes() throws {
        for option in ["dim", "power", "group"] {
            try HueMapping.validate(domain: "light", capability: option)
            #expect(throws: ComponentAdapterError.denied) {
                try HueMapping.validate(domain: "switch", capability: option)
            }
        }
        for option in ["segment", "scene", "lock", "temperature", "brightness", ""] {
            #expect(throws: ComponentAdapterError.denied) {
                try HueMapping.validate(domain: "light", capability: option)
            }
        }
    }

    @Test func sensorClassesStayDistinct() {
        func accepts(_ type: String, _ state: String, _ unit: String, as capability: String? = nil) -> Bool {
            HueMapping.accepts(["domain":"sensor", "state":state, "attr.device_class":type,
                                "attr.unit_of_measurement":unit], capability: capability ?? type)
        }
        #expect(accepts("temperature", "-2.5", "°C"))
        #expect(accepts("temperature", "41", "°F"))
        #expect(accepts("illuminance", "0", "lx"))
        #expect(accepts("illuminance", "100.32", "lx"))
        #expect(accepts("illuminance", "unavailable", "lx"))
        #expect(!accepts("illuminance", "20", "lm"))
        #expect(!accepts("temperature", "20", "°C", as: "illuminance"))
        #expect(!accepts("humidity", "55", "%"))
        #expect(!accepts("temperature", "-12", "K"))
        for bad in ["-1", "nan", "0x1", "infinity", "1.2.3", "", "20 lx"] {
            #expect(!accepts("illuminance", bad, "lx"))
        }
    }
}
