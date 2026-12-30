import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX02aRoomTests {
    let header = "Live Context: An overview of the areas and the devices in this smart home:\n"
    let resource = "Study|light.desk=Desk@hue.dim@single.v1|sensor.lux=Meter@hue.illuminance|preset.focus=Focus>light.desk@40"
    let lamp = "- names: Desk, light.desk, aides.hue.dim, aides.single.v1\n  domain: light\n  state: 'on'\n  areas: Study\n  attributes:\n    brightness: '102'\n    brightness_pct: '40'\n"
    var legacyLamp: String { lamp.replacingOccurrences(of: ", aides.single.v1", with: "") }
    let meter = "- names: Meter, sensor.lux, aides.hue.illuminance\n  domain: sensor\n  state: '75.2'\n  areas: Study\n  attributes:\n    unit_of_measurement: lx\n    device_class: illuminance\n"

    @Test func mappingAndTime() throws {
        let room = try HomeRoom(resource, confirmedSingles: ["light.desk"])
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

    @Test func identityRequiresAreaIdAndOneOfEachDeclaredMarker() throws {
        let room = try HomeRoom(resource, confirmedSingles: ["light.desk"])
        for (source, replacement) in [
            ("Study", "Garage"), ("light.desk", "light.other"), ("Desk", "Other"),
            (", aides.hue.dim", ""), ("hue.dim", "hue.power"),
            ("hue.dim", "hue.dim, aides.smartthings.dim"), ("'102'", "'255'"),
            ("aides.hue.dim", "aides.hue.dim, aides.hue.dim"),
            (", aides.single.v1", ""), ("aides.single.v1", "aides.single.v2"),
            ("aides.single.v1", "aides.single.v1, aides.single.v1")
        ] {
            let text = header + lamp.replacingOccurrences(of: source, with: replacement)
            #expect(try room.project(text).isEmpty)
            #expect(throws: ComponentAdapterError.conflict) { try room.project(text, exact: "light.desk") }
        }
        let collision = lamp.replacingOccurrences(of: "light.desk", with: "light.desk, light.bed")
        #expect(throws: ComponentAdapterError.conflict) { try room.project(header + collision) }
        let legacy = try HomeRoom("Study|light.desk=Desk")
        #expect(try legacy.project(header + legacyLamp).isEmpty)
        let oldHue = try HomeRoom("Study|light.desk=Desk@hue.dim")
        #expect(try oldHue.project(header + lamp).isEmpty)
        #expect(throws: ComponentAdapterError.conflict) { try oldHue.project(header + lamp, exact: "light.desk") }
        let old = try #require(legacy.project(header + legacyLamp.replacingOccurrences(of: ", aides.hue.dim", with: "")).first)
        #expect(old["capability"] == nil)
        #expect(old["integration"] == nil)
        #expect(!HomeRoom.permits(old, dim: false))
        #expect(!HomeRoom.permits(old, dim: true))
    }

    @Test func aDeclarationCannotApproveItselfOrANeighbour() throws {
        let binding = resource + "|light.bed=Bed@hue.dim@single.v1"
        let bed = lamp.replacingOccurrences(of: "Desk, light.desk, aides.hue.dim, aides.single.v1",
                                           with: "Bed, aides.single.v1, light.bed, aides.hue.dim")
        let context = header + bed + lamp
        let selections: [Set<String>] = [[], ["light.desk"], ["light.bed"], ["light.desk", "light.bed"]]
        for selected in selections {
            let room = try HomeRoom(binding, confirmedSingles: selected)
            let rows = try room.project(context)
            for id in ["light.desk", "light.bed"] {
                let row = try #require(rows.first { $0["id"] == .string(id) })
                #expect(row["integration"] == .string("hue"))
                #expect(row["capability"] == .string("dim"))
                #expect(HomeRoom.permits(row, dim: false) == selected.contains(id))
                #expect(HomeRoom.permits(row, dim: true) == selected.contains(id))
            }
        }
        for id in ["light.missing", "sensor.lux", "preset.focus", "light.other"] {
            #expect(throws: ComponentAdapterError.denied) {
                try HomeRoom(binding + "|light.other=Other@hue.dim", confirmedSingles: ["light.desk", id])
            }
        }
    }

    @Test func legacyNamesDoNotDecideVisibilityOrControl() throws {
        for (id, title) in [("light.strip_segment_1", "Desk"), ("light.desk", "灯组"),
                            ("light.zone", "分段"), ("light.desk", "Desk")] {
            let room = try HomeRoom("Study|\(id)=\(title)@hue.dim")
            let record = legacyLamp.replacingOccurrences(of: "Desk, light.desk", with: "\(title), \(id)")
            let row = try #require(room.project(header + record, exact: id).first)
            #expect(row["title"] == .string(title))
            #expect(row["level"] == .string("40"))
            #expect(!HomeRoom.permits(row, dim: false))
            #expect(!HomeRoom.permits(row, dim: true))
            #expect(throws: ComponentAdapterError.denied) {
                try HomeRoom("Study|\(id)=\(title)@hue.dim", confirmedSingles: [id])
            }
        }
    }

    @Test func groupsAndSegmentsNeverBecomeSingleLampControls() throws {
        let room = try HomeRoom(resource, confirmedSingles: ["light.desk"])
        for key in ["members", "entity_id", "group", "group_id", "is_group", "segment", "segments", "segment_id"] {
            let text = header + lamp + "    \(key): light.other\n"
            #expect(try room.project(text).isEmpty)
            #expect(throws: ComponentAdapterError.conflict) { try room.project(text, exact: "light.desk") }
        }
        let group = try HomeRoom("Study|light.desk=Desk@hue.group")
        let groupLight = legacyLamp.replacingOccurrences(of: "hue.dim", with: "hue.group")
        for members in ["", "    members: light.other\n"] {
            let row = try #require(group.project(header + groupLight + members).first)
            #expect(!HomeRoom.permits(row, dim: false))
            #expect(!HomeRoom.permits(row, dim: true))
        }
        #expect(throws: ComponentAdapterError.denied) { try HomeRoom("Study|light.desk=Desk@hue.group@single.v1") }
        #expect(throws: ComponentAdapterError.denied) { try HomeRoom("Study|sensor.lux=Meter@hue.illuminance@single.v1") }
        for suffix in ["single.v2", "single.v1@single.v1"] {
            #expect(throws: ComponentAdapterError.denied) { try HomeRoom("Study|light.desk=Desk@hue.dim@\(suffix)") }
        }
        for binding in [resource, resource.replacingOccurrences(of: "@single.v1", with: "")] {
            for name in ["hue.group", "hue.power", "hue.segment", "hue.dim@hue.power", "other.dim"] {
                #expect(throws: ComponentAdapterError.denied) {
                    try HomeRoom(binding.replacingOccurrences(of: "hue.dim", with: name))
                }
            }
        }
    }

    @Test func staleAndMissingBrightness() throws {
        let room = try HomeRoom(resource, confirmedSingles: ["light.desk"])
        for state in ["off", "on", "unavailable", "unknown"] {
            let live = lamp.components(separatedBy: "  attributes:")[0].replacingOccurrences(of: "'on'", with: state)
            let row = try #require(room.project(header + live).first)
            #expect(!HomeRoom.permits(row, dim: true))
            #expect(HomeRoom.permits(row, dim: false) == (state == "on" || state == "off"))
        }
    }
}
