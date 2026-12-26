import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX02aRoomTests {
    let header = "Live Context: An overview of the areas and the devices in this smart home:\n"
    let resource = "Study|light.desk=Desk@hue.dim|sensor.lux=Meter@hue.illuminance|preset.focus=Focus>light.desk@40"
    let lamp = "- names: Desk, light.desk, aides.hue.dim\n  domain: light\n  state: 'on'\n  areas: Study\n  attributes:\n    brightness: '102'\n    brightness_pct: '40'\n"
    let meter = "- names: Meter, sensor.lux, aides.hue.illuminance\n  domain: sensor\n  state: '75.2'\n  areas: Study\n  attributes:\n    unit_of_measurement: lx\n    device_class: illuminance\n"

    @Test func mappingAndTime() throws {
        let room = try HomeRoom(resource)
        let rows = try room.project(header + lamp + meter)
        #expect(rows.count == 3)
        #expect(rows[0]["integration"] == .string("hue"))
        #expect(rows[0]["capability"] == .string("dim"))
        #expect(HomeRoom.permits(rows[0], dim: true))
        #expect(rows[1]["state"] == .string("75.2"))
        #expect(rows[1]["unit"] == .string("lx"))
        #expect(rows[1]["sampledAt"] == .string(""))
        #expect(!HomeRoom.permits(rows[1], dim: false))
        #expect(rows[2]["state"] == .string("light.desk"))
        let dated = try room.project(header + meter + "    last_updated: '2026-12-24T08:01:02+08:00'\n")
        #expect(dated.first?["sampledAt"] == .string("2026-12-24T00:01:02Z"))
        #expect(throws: ComponentAdapterError.invalid) {
            try room.project(header + meter + "    last_updated: '08:01:02'\n")
        }
        let offline = try room.project(header + meter.replacingOccurrences(of: "75.2", with: "unknown"))
        #expect(offline.first?["unit"] == .string(""))
        #expect(offline.first?["state"] == .string("unknown"))
        #expect(try room.project(header + meter.replacingOccurrences(of: "lx", with: "lm")).isEmpty)
    }

    @Test func identityRequiresAreaIdAndOneDeclaration() throws {
        let room = try HomeRoom(resource)
        for (source, replacement) in [
            ("Study", "Garage"), ("light.desk", "light.other"), ("Desk", "Other"),
            (", aides.hue.dim", ""), ("hue.dim", "hue.power"),
            ("hue.dim", "hue.dim, aides.smartthings.dim"), ("'102'", "'255'")
        ] {
            let text = header + lamp.replacingOccurrences(of: source, with: replacement)
            #expect(try room.project(text).isEmpty)
            #expect(throws: ComponentAdapterError.conflict) { try room.project(text, exact: "light.desk") }
        }
        let collision = lamp.replacingOccurrences(of: "light.desk", with: "light.desk, light.bed")
        #expect(throws: ComponentAdapterError.conflict) { try room.project(header + collision) }
        let legacy = try HomeRoom("Study|light.desk=Desk")
        #expect(try legacy.project(header + lamp).isEmpty)
        let old = try legacy.project(header + lamp.replacingOccurrences(of: ", aides.hue.dim", with: ""))
        #expect(old.first?["capability"] == nil)
        #expect(old.first?["integration"] == nil)
    }

    @Test func groupsAndSegmentsNeverBecomeSingleLampControls() throws {
        let room = try HomeRoom(resource)
        for key in ["members", "entity_id", "group_id", "segments", "segment_id"] {
            let text = header + lamp + "    \(key): light.other\n"
            #expect(try room.project(text).isEmpty)
        }
        let group = try HomeRoom("Study|light.desk=Desk@hue.group")
        let row = try #require(group.project(header + lamp.replacingOccurrences(of: "hue.dim", with: "hue.group")).first)
        #expect(!HomeRoom.permits(row, dim: false))
        #expect(!HomeRoom.permits(row, dim: true))
        let segment = try HomeRoom("Study|light.strip_segment_1=Desk@hue.dim")
        #expect(try segment.project(header + lamp.replacingOccurrences(of: "light.desk", with: "light.strip_segment_1")).isEmpty)
        for name in ["hue.group", "hue.power", "hue.segment", "hue.dim@hue.power", "other.dim"] {
            #expect(throws: ComponentAdapterError.denied) {
                try HomeRoom(resource.replacingOccurrences(of: "hue.dim", with: name))
            }
        }
    }

    @Test func staleAndMissingBrightness() throws {
        let room = try HomeRoom(resource)
        for state in ["off", "on", "unavailable", "unknown"] {
            let live = lamp.components(separatedBy: "  attributes:")[0].replacingOccurrences(of: "'on'", with: state)
            let row = try #require(room.project(header + live).first)
            #expect(!HomeRoom.permits(row, dim: true))
            #expect(HomeRoom.permits(row, dim: false) == (state == "on" || state == "off"))
        }
    }
}
