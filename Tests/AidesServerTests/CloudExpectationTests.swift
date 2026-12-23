import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

@Suite struct CloudExpectationTests {
    @Test func staleFormsDoNotSendNewKeysOrOverwriteNewerCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "server").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, key in
            if key == "stale" { Issue.record("Stale credential reached the provider.") }
            return [CloudModel(id: "fixture", name: "Fixture")]
        })
        let first = try await service.pair(code: host.createInvite(), name: "One").deviceID
        let second = try await service.pair(code: host.createInvite(), name: "Two").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "first", replace: false),
                                                   method: .openAIKey, deviceID: first)
        let id = try #require(saved.cloudConnections?.first?.id)
        let old = try CloudExpectation(id: id, revision: 1)
        let updated = try await service.saveCloudKey(.init(apiKey: "second", replace: true,
                                                           expectedID: id, expectedRevision: 1),
                                                     method: .openAIKey, deviceID: second)
        #expect(updated.cloudConnections?.first?.credentialRevision == 2)
        await #expect(throws: Abort.self) {
            try await service.saveCloudKey(.init(apiKey: "stale", replace: true, expectedID: id, expectedRevision: 1),
                                           method: .openAIKey, deviceID: first)
        }
        await #expect(throws: Abort.self) { try await service.enableCloudConnection(id, deviceID: first, expected: old) }
        await #expect(throws: Abort.self) { try await service.removeCloudConnection(id, deviceID: first, expected: old) }
        let current = try CloudExpectation(id: id, revision: 2)
        let enabled = try await service.enableCloudConnection(id, deviceID: first, expected: current)
        #expect(enabled.chatModels.count == 1)
        let cleared = try await service.removeCloudConnection(id, deviceID: second, expected: current)
        #expect(cleared.chatModels.isEmpty)
        #expect(throws: Abort.self) { try CloudExpectation(id: id) }
        #expect(throws: Abort.self) { try CloudExpectation(revision: 0) }
        #expect(throws: Abort.self) { try CloudExpectation(id: id, revision: -1) }
    }
}
