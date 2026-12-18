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

// Model both generations of closed decoders. Unknown fields are ignored,
// but any unknown string in the fields these clients read breaks decoding.
private struct FirstAreaReader: Decodable {
    enum Icon: String, Decodable {
        case folder, briefcase, book, star, heart, house, leaf, sparkles, graduationcap, hammer, paintbrush, globe
    }
    let icon: Icon
}

private struct PreviousAreaReader: Decodable {
    enum Symbol: String, Decodable {
        case folder, briefcase, book, star, heart, house, leaf, sparkles, graduationcap, hammer, paintbrush, globe
        case calendar, clock, tray, bookmark, camera, film, headphones, bicycle, car, airplane
        case sun = "sun.max", mountain = "mountain.2", pencil = "pencil.and.ruler"
        case code = "chevron.left.forwardslash.chevron.right", chart = "chart.bar", wallet = "wallet.bifold"
        case people = "person.2", lightbulb, desktopcomputer, gamecontroller, map, building = "building.2"
        case message, flag
    }

    enum Tint: String, Decodable {
        case monochrome, red, orange, green, teal, blue, purple, pink
    }

    let icon: FirstAreaReader.Icon
    let symbol: Symbol?
    let color: Tint?
}

@Test func extendedAreaWritesAndSnapshotsDecodeOnBothPairedGenerations() throws {
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    let unknown = try #require(AreaIcon(rawValue: "future.unknown-symbol"))
    #expect(AreaIcon(rawValue: "folder,star") == nil)
    #expect(AreaIcon(rawValue: String(repeating: "a", count: 129)) == nil)
    #expect(AreaIcon.pairedSymbols.count == 36)
    #expect(AreaIcon.pairedSymbols.filter { $0.fallback == $0 }.count == 12)
    for icon in AreaIcon.pairedSymbols.union([unknown]) {
        for tint in AreaTint.allCases {
            let area = Area(name: "Test", icon: icon, sortOrder: 0, tint: tint)
            let details = AreaDetails(name: "Test", icon: icon, tint: tint)
            for bytes in try [encoder.encode(area), encoder.encode(details)] {
                let first = try decoder.decode(FirstAreaReader.self, from: bytes)
                #expect(first.icon.rawValue == icon.fallback.rawValue)
                let old = try decoder.decode(PreviousAreaReader.self, from: bytes)
                #expect((old.symbol?.rawValue ?? old.icon.rawValue) == icon.pairedSymbol.rawValue)
                #expect((old.color ?? .monochrome).rawValue == tint.pairedColor.rawValue)
            }
            let request = try decoder.decode(AreaDetails.self, from: encoder.encode(details))
            #expect(request.selectedIcon == icon && request.selectedTint == tint)
            #expect(request.needsExtendedAppearance == (icon == unknown || tint.pairedColor != tint))
            let current = try decoder.decode(Area.self, from: encoder.encode(area))
            #expect(current.icon == icon && current.tint == tint)
        }
    }
    // Absence of a capability (including an empty workspace) must fail closed.
    let oldState = try decoder.decode(AppState.self, from: encoder.encode(AppState()))
    #expect(!oldState.supportsExtendedAreaAppearance)
}

@Test func extendedAreaSurvivesLegacyEditsAndMovesUntilExplicitlyReset() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
    let service = try await AidesService(host: host)
    let desk = PairedDevice(name: "Desk"), peer = PairedDevice(name: "Peer")
    try await service.store.update { state in
        state.app.devices += [desk, peer]
        state.app.areas = [Area(name: "Existing", icon: .book, sortOrder: 0)]
    }
    let icon = try #require(AreaIcon(rawValue: "future.unknown.symbol"))
    let create = AreaDetails(name: " Second ", icon: icon, tint: .indigo)
    let state = try await service.createArea(create, deviceID: desk.id)
    let received = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
    #expect(received.supportsExtendedAreaAppearance)
    let second = try #require(received.areas.last)
    #expect(second.name == "Second" && second.icon == icon && second.tint == .indigo)

    func request(_ json: String) throws -> AreaDetails {
        try JSONDecoder().decode(AreaDetails.self, from: Data(json.utf8))
    }

    let earliest = try request(#"{"name":"Renamed","icon":"folder"}"#)
    _ = try await service.editArea(second.id, input: earliest, deviceID: peer.id)
    let previous = try request(#"{"name":"Again","icon":"folder","symbol":"folder","color":"blue"}"#)
    _ = try await service.editArea(second.id, input: previous, deviceID: peer.id)
    _ = try await service.moveArea(AreaMove(in: received.areas, id: second.id, up: true), deviceID: peer.id)
    let reopened = try await AidesService(host: host)
    let restored = try #require(await reopened.store.snapshot().app.areas.first)
    #expect(restored.id == second.id && restored.name == "Again")
    #expect(restored.icon == icon && restored.tint == .indigo)

    let changeColor = try request(#"{"name":"Red","icon":"folder","symbol":"folder","color":"red"}"#)
    let changed = try await reopened.editArea(second.id, input: changeColor, deviceID: peer.id)
    #expect(changed.areas.first?.icon == icon && changed.areas.first?.tint == .red)
    _ = try await reopened.editArea(second.id, input: create, deviceID: desk.id)
    let reset = AreaDetails(name: "Reset", icon: .folder, tint: .blue)
    let result = try await reopened.editArea(second.id, input: reset, deviceID: desk.id)
    #expect(result.areas.first?.icon == .folder && result.areas.first?.tint == .blue)
}

@Test func areaRequestsKeepLegacyIconValidationAndAcceptFutureExtendedSymbols() throws {
    func decode(_ json: String) throws -> AreaDetails {
        try JSONDecoder().decode(AreaDetails.self, from: Data(json.utf8))
    }
    #expect(throws: DecodingError.self) {
        try decode(#"{"name":"Area","icon":"invalid"}"#)
    }
    #expect(throws: DecodingError.self) {
        try decode(#"{"name":"Area","icon":"folder","symbol":"invalid"}"#)
    }
    #expect(throws: DecodingError.self) {
        try decode(#"{"name":"Area","icon":"folder","extendedSymbol":"bad/name"}"#)
    }
    let current = try decode(#"{"name":"Area","icon":"folder","symbol":"folder","extendedSymbol":"future.icon"}"#)
    #expect(current.selectedIcon.rawValue == "future.icon")
    #expect(try decode(#"{"name":"Area","icon":"chart.bar"}"#).selectedIcon == .chart)
}
