import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Test func legacyAreasRetainIdentityAndPairedEditsRespectTheLatestOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
    let service = try await AidesService(host: host)
    let desk = PairedDevice(name: "Desk"), peer = PairedDevice(name: "Peer")
    let id = UUID()
    let original = try JSONDecoder().decode(Area.self, from: Data("""
        {"name":"First","id":"\(id.uuidString)","icon":"book","sortOrder":0}
        """.utf8))
    #expect(original.tint == .monochrome && original.icon == .book && original.id == id)
    try await service.store.update { state in
        state.app.devices += [desk, peer]
        state.app.areas = [original]
    }
    let second = AreaDetails(name: "Second", icon: .chart, tint: .purple)
    let created = try await service.createArea(second, deviceID: desk.id)
    let new = try #require(created.areas.last)
    let wire = try CJ.encoding(new)
    #expect(wire["icon"] == .string("folder") && wire["symbol"] == .string("chart.bar"))
    let rename = try JSONDecoder().decode(AreaDetails.self, from: Data(#"{"name":"Renamed","icon":"folder"}"#.utf8))
    _ = try await service.editArea(new.id, input: rename, deviceID: peer.id)
    let move = AreaMove(in: created.areas, id: id, up: false)
    _ = try await service.moveArea(move, deviceID: peer.id)
    await #expect(throws: (any Error).self) { try await service.moveArea(move, deviceID: desk.id) }
    let reopened = try await AidesService(host: host)
    let areas = await reopened.store.snapshot().app.areas
    #expect(areas.map(\.id) == [new.id, id])
    #expect(areas.first?.tint == .purple && areas.first?.icon == .chart && areas.first?.name == "Renamed")
}
