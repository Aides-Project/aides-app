import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoQ02Tests {
    @Test func sameRoomOnAnotherConnectionCannotInheritSceneApproval() async throws {
        let legacyRoom = "Office|sensor.power=Meter|light.desk=Desk|scene.away=Away|preset.focus=Focus>light.desk@60"
        let room = legacyRoom.replacingOccurrences(of: "light.desk=Desk", with: "light.desk=Desk@single.v1")
        let legacyContext = """
        Live Context: An overview of the areas and the devices in this smart home:
        - names: Meter, sensor.power
          domain: sensor
          state: '43'
          areas: Office
          attributes:
            unit_of_measurement: W
            device_class: power
        - names: Desk, light.desk
          domain: light
          state: 'on'
          areas: Office
        - names: Away, scene.away
          domain: scene
          state: 'unknown'
          areas: Office
        - names: Door, lock.front
          domain: lock
          state: 'locked'
          areas: Office
        """
        let context = legacyContext.replacingOccurrences(of: "Desk, light.desk", with: "Desk, light.desk, aides.single.v1")
        func account(_ lease: String, legacy: Bool = false, confirmed: Bool = false,
                     controls: Set<String> = ["light", "scene"]) throws -> HomeAssist {
            let resource = legacy ? legacyRoom : room
            let mapping = try HomeRoom(resource, confirmedSingles: confirmed ? ["light.desk"] : [])
            return HomeAssist(room: mapping, resource: resource, instance: "Home", lease: lease,
                              controls: controls) { tool, _ in
                guard tool == .live else {
                    Issue.record("A read or invalid approval reached the mutation transport")
                    throw ComponentAdapterError.denied
                }
                return .object(["result": .string(legacy ? legacyContext : context)])
            }
        }
        func proposal(_ id: String, resource: String, version: CJ, percent: String = "60") -> CJ {
            .object(["id": .string(id), "resource": .string(resource), "version": version,
                     "target": .string("light.desk"), "percent": .string(percent)])
        }
        // Neither an old room nor matching declarations alone supply a user's confirmation.
        #expect(throws: ComponentAdapterError.denied) {
            try HomeRoom(legacyRoom, confirmedSingles: ["light.desk"])
        }
        for legacy in [true, false] {
            let unconfirmed = try account("host-A-1", legacy: legacy)
            let snapshot = try await unconfirmed.perform(operation: "devices", input: .object([:]))
            let items = try #require(snapshot["items"]?.arrayValue)
            try #require(items.count == 4)
            #expect(items[1]["canLight"] == .bool(false))
            #expect(items[3]["canScene"] == .bool(false))
            let request = proposal("preset.focus", resource: unconfirmed.resource, version: try #require(snapshot["version"]))
            await #expect(throws: ComponentAdapterError.conflict) {
                try await unconfirmed.perform(operation: "scene", input: request)
            }
        }
        let lightOnly = try account("host-A-1", confirmed: true, controls: ["light"])
        let limited = try await lightOnly.perform(operation: "devices", input: .object([:]))
        let lights = try #require(limited["items"]?.arrayValue)
        try #require(lights.count == 4)
        #expect(lights[1]["canLight"] == .bool(true))
        #expect(lights[3]["canScene"] == .bool(false))
        #expect(!HomeAssist.enabled("scene", in: ["devices", "light"]))

        let primary = try account("host-A-1", confirmed: true)
        let devices = try await primary.perform(operation: "devices", input: .object([:]))
        let rows = try #require(devices["items"]?.arrayValue)
        try #require(rows.count == 4)
        #expect(rows[0]["state"] == .string("43"))
        #expect(rows[0]["unit"] == .string("W"))
        #expect(rows[1]["canLight"] == .bool(true))
        #expect(rows[2]["id"] == .string("scene.away"))
        #expect(rows[2]["canScene"] == .bool(false))
        #expect(rows[3]["id"] == .string("preset.focus"))
        #expect(rows[3]["canScene"] == .bool(true))
        let version = try #require(devices["version"])
        await #expect(throws: ComponentAdapterError.denied) {
            try await primary.perform(operation: "scene", input: proposal("scene.away", resource: room, version: version))
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await primary.perform(operation: "scene", input: proposal("preset.focus", resource: room, version: version, percent: "61"))
        }
        let approved = proposal("preset.focus", resource: room, version: version)
        for lease in ["host-B-1", "host-A-2"] {
            let other = try account(lease, confirmed: true)
            let current = try await other.perform(operation: "devices", input: .object([:]))
            #expect(current["items"] == devices["items"])
            #expect(try #require(current["version"]) != version)
            await #expect(throws: ComponentAdapterError.conflict) {
                try await other.perform(operation: "scene", input: approved)
            }
        }
    }

    @Test func invoiceJobStaysOnItsOriginalConnectionAndTagAfterDisconnect() async throws {
        let job = "3bbdfba1-c48a-4f3c-864a-ca656a324fde"
        let start = PaperlessAPI(tag: 13, scope: "A.1", input: .object([:])) { command, path, _, _, _ in
            if case .get = command {
                #expect(path == ["api", "tags", "13"])
                return try EcoN18Tests.response(.object(["id": .int(13)]))
            }
            guard case .paperlessUpload(_, _, _, 13) = command else { throw ComponentAdapterError.invalid }
            #expect(path == ["api", "documents", "post_document"])
            return try EcoN18Tests.response(.string(job))
        }
        let ack = try await start.submit(name: "Invoice.pdf", mime: "application/pdf", bytes: Data("%PDF-1.7".utf8))
        #expect(ack["status"] == .string("processing"))
        let input = CJ.object(["reference": try #require(ack["reference"])])
        for (tag, scope) in [(12, "A.1"), (13, "B.1"), (13, "A.2")] {
            let foreign = PaperlessAPI(tag: tag, scope: scope, input: input) { _, _, _, _, _ in
                Issue.record("A foreign receipt reached the network")
                throw ComponentAdapterError.invalid
            }
            await #expect(throws: ComponentAdapterError.denied) { try await foreign.task() }
        }
        let offline = PaperlessAPI(tag: 13, scope: "A.1", input: input) { command, path, _, _, _ in
            guard case .get = command, path == ["api", "tasks"] else { throw ComponentAdapterError.invalid }
            throw ServiceTransportError.connection
        }
        await #expect(throws: ServiceTransportError.connection) { try await offline.task() }
        let resume = PaperlessAPI(tag: 13, scope: "A.1", input: input) { command, path, query, _, _ in
            guard case .get = command else { throw ComponentAdapterError.invalid }
            if path == ["api", "tasks"] {
                #expect(query == [URLQueryItem(name: "task_id", value: job)])
                return try EcoN18Tests.response(.array([.object(["task_id": .string(job),
                    "status": .string("SUCCESS"), "related_document": .int(19)])]))
            }
            #expect(path == ["api", "documents", "19"])
            return try EcoN18Tests.response(EcoN18Tests.doc(19, tag: 13))
        }
        let receipt = try await resume.task()
        #expect(receipt["status"] == .string("verified"))
        #expect(receipt["title"] == .string("Invoice"))
        #expect(receipt["id"] == .int(19))
    }
}
