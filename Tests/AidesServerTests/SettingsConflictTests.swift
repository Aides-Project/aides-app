import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct SettingsConflictTests {
    @Test func preferenceAndModelsCompareTheClientsOriginalRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let first = try await server.pair(code: server.host.createInvite(), name: "A").deviceID
        let second = try await server.pair(code: server.host.createInvite(), name: "B").deviceID
        let variant = try #require(LocalModelCatalog.artifacts.keys.first)
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: variant, downloadAvailable: true)
        try await server.store.update { state in
            state.app.models = [model]
            state.app.settings = PreferenceSettings()
            state.revise()
        }
        let base = SettingsBaseline(await server.store.snapshot().app.settings)
        let peer = SettingsChange(defaultModelID: model.id, reviewModelID: model.id, clearReviewModel: false,
                                  preference: nil, expected: base)
        _ = try await server.updateSettings(peer, deviceID: first)
        // An independent preference edit succeeds despite the model change.
        let edit = SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: false,
                                  preference: "Short", expected: base)
        let accepted = try await server.updateSettings(edit, deviceID: second)
        #expect(accepted.settings.preference == "Short")
        for stale in [
            SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: false,
                           preference: "Long", expected: base),
            SettingsChange(defaultModelID: UUID(), reviewModelID: nil, clearReviewModel: false,
                           preference: nil, expected: base),
            SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: true,
                           preference: nil, expected: base)
        ] {
            do {
                _ = try await server.updateSettings(stale, deviceID: first)
                Issue.record("Stale edit accepted")
            } catch let error as Abort { #expect(error.status == .conflict) }
        }
        let final = await server.store.snapshot().app
        #expect(final.revision == accepted.revision)
        #expect(final.settings.reviewModelID == model.id && final.settings.defaultModelID == model.id)
        #expect(final.settings.preference == "Short")
    }

    @Test func areaDisjointUpdatesMergeAndConflictingUpdatesDoNotPartiallyWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let a = try await server.pair(code: server.host.createInvite(), name: "A").deviceID
        let b = try await server.pair(code: server.host.createInvite(), name: "B").deviceID
        let id = UUID()
        let created = try await server.createArea(.init(id: id, name: "Work", icon: .book, tint: .mint), deviceID: a)
        let base = try #require(created.areas.first { $0.id == id })
        func form(_ name: String, _ icon: AreaIcon, _ tint: AreaTint) throws -> AreaDetails {
            var input = AreaDetails(name: name, icon: icon, tint: tint)
            input.expected = base
            return try JSONDecoder().decode(AreaDetails.self, from: JSONEncoder().encode(input))
        }
        _ = try await server.editArea(id, input: form("工作", .book, .mint), deviceID: a)
        let merged = try await server.editArea(id, input: form("Work", .book, .indigo), deviceID: b)
        for edit in [try form("New", .heart, .mint), try form("Work", .heart, .red)] {
            do {
                _ = try await server.editArea(id, input: edit, deviceID: b)
                Issue.record("Conflicting Area edit accepted")
            } catch let error as Abort { #expect(error.status == .conflict) }
        }
        let final = await server.store.snapshot().app
        let saved = try #require(final.areas.first { $0.id == id })
        #expect(final.revision == merged.revision)
        #expect(saved.name == "工作" && saved.icon == .book && saved.tint == .indigo)
    }
}
