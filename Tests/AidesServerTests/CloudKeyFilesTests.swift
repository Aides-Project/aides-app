import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CloudKeyFilesTests {
    private func profile(_ connection: CloudConnection, credential: Bool = true) -> ModelProfile {
        ModelProfile(name: "Fixture", kind: connection.method.kind, endpoint: connection.method.endpoint,
                     model: "same-slug", hasCredential: credential, connectionID: connection.id)
    }

    @Test func legacyModelsKeepDistinctKeysEvenWithIdenticalSlugs() throws {
        let connection = CloudConnection(method: .openAIKey)
        let first = profile(connection)
        let second = profile(connection)
        let disabled = profile(connection, credential: false)
        let files = CloudKeyFiles(connection, ids: nil, models: [first, second, disabled])
        #expect(files.shared == nil)
        #expect(try files.id(for: first) == first.id)
        #expect(try files.id(for: second) == second.id)
        #expect(throws: ModelExecutionError.self) { try files.id(for: disabled) }
        #expect(throws: ModelExecutionError.self) { try files.id(for: profile(connection)) }
        #expect(files.all == [first.id, second.id, disabled.id])
    }

    @Test func connectionKeysNeverCrossBillingMethodsOrFallBackToModelFiles() throws {
        let plan = CloudConnection(method: .miniMaxMPlan)
        let api = CloudConnection(method: .miniMaxKey)
        let selected = profile(plan)
        let other = profile(api)
        let models = [selected, other]
        let planID = UUID()
        let apiID = UUID()
        let planKeys = CloudKeyFiles(plan, ids: [plan.id: planID, api.id: apiID], models: models)
        #expect(try planKeys.id(for: selected) == planID)
        #expect(planKeys.all == [planID] && planKeys.legacy.isEmpty)
        #expect(throws: ModelExecutionError.self) { try planKeys.id(for: other) }
        let apiKeys = CloudKeyFiles(api, ids: [plan.id: planID], models: models)
        #expect(apiKeys.all == [other.id])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        try host.saveAPIKey("unused-model-key", for: selected.id)
        #expect(throws: StorageError.self) { try host.apiKey(for: planKeys.id(for: selected)) }
    }

    @Test func chatGPTAccountNeverUsesAnAPIKeyFile() {
        let login = CloudConnection(method: .chatGPTSubscription)
        let model = profile(login)
        let files = CloudKeyFiles(login, ids: [login.id: UUID()], models: [model])
        #expect(files.all.isEmpty)
        #expect(throws: ModelExecutionError.self) { try files.id(for: model) }
    }
}
