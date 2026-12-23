import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CloudCredentialTargetTests {
    @Test func remoteCredentialTransportAndLocalization() throws {
        let local = try ServerEndpoint("http://127.0.0.1:8317")
        #expect(local.permitsModelCredentials(local: true))
        #expect(!local.permitsModelCredentials(local: false))
        #expect(try ServerEndpoint("https://workspace.example.test").permitsModelCredentials(local: false))
        #expect(throws: ServerError.self) { try ServerEndpoint("http://workspace.example.test") }
        for failure in [ChatGPTBrowserSignIn.Failure.unsupported, .denied, .expired, .cancelled, .changed,
                        .browser, .listener, .offline, .failed, .uncertain] {
            #expect(L10n.error(failure.rawValue, language: .simplifiedChinese) != failure.rawValue)
            #expect(L10n.error(failure.rawValue, language: .english) == failure.rawValue)
        }
    }

    @Test func newAndLegacyCredentialsUseDifferentIntents() throws {
        var input = " fixture "
        let add = CloudKeyForm(taking: &input, replacing: nil)
        #expect(input.isEmpty)
        #expect(add.apiKey == "fixture")
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(add)) as? [String: Any])
        #expect(Set(fields.keys) == ["apiKey", "replace"])
        #expect(!add.replace)

        let legacy = CloudConnection(method: .openAIKey)
        input = "replacement"
        let rotate = CloudKeyForm(taking: &input, replacing: legacy)
        #expect(input.isEmpty)
        #expect(rotate.replace && rotate.expectedID == legacy.id && rotate.expectedRevision == 0)
        let query = CloudCredentialTarget(legacy).query
        #expect(query.map(\.name) == ["expectedID", "expectedRevision"])
        #expect(query.map(\.value) == [legacy.id.uuidString, "0"])
        for status in [400, 401, 409, 422, 429, 500] {
            let error = ServerError.response(status: status, message: "raw-fixture")
            #expect(!CloudKeyForm.failure(error).contains("raw-fixture"))
        }
    }

    @Test func remoteRotationBlocksAnOldFormButUnrelatedUpdatesDoNot() throws {
        var state = AppState()
        var connection = CloudConnection(method: .xAIKey, credentialRevision: 4)
        let previous = connection
        connection.modelCount += 1
        state.cloudConnections = [connection]
        try CloudCredentialTarget.check(previous, for: .xAIKey, in: state)
        #expect(throws: StorageError.self) { try CloudCredentialTarget.check(nil, for: .xAIKey, in: state) }
        #expect(throws: StorageError.self) { try CloudCredentialTarget.check(previous, for: .qwenKey, in: state) }
        state.cloudConnections?[0].credentialRevision = 5
        #expect(throws: StorageError.self) { try CloudCredentialTarget.check(previous, for: .xAIKey, in: state) }
        state.cloudConnections = [CloudConnection(method: .xAIKey, credentialRevision: 4)]
        #expect(throws: StorageError.self) { try CloudCredentialTarget.check(previous, for: .xAIKey, in: state) }
        state.cloudConnections = []
        #expect(throws: StorageError.self) { try CloudCredentialTarget.check(previous, for: .xAIKey, in: state) }
    }

    @Test @MainActor func staleActionsAgainstAnotherDeviceReplacementAreRejected() async throws {
        let workspace = Workspace(preview: true)
        let previous = try #require(workspace.state.cloudConnections?.first { $0.method == .xAIKey })
        var input = "new-fixture"
        let form = CloudKeyForm(taking: &input, replacing: previous)
        CloudPreviewData.save(.xAIKey, to: &workspace.state)
        let snapshot = workspace.state.cloudConnections
        #expect(await workspace.saveCloudKey(method: .xAIKey, form: form) == false)
        #expect(await workspace.enableCloudConnection(previous) == false)
        #expect(await workspace.removeCloudConnection(previous) == false)
        #expect(workspace.state.cloudConnections == snapshot)
        let current = try #require(snapshot?.first { $0.id == previous.id })
        #expect(await workspace.enableCloudConnection(current))
        #expect(await workspace.removeCloudConnection(current))
        #expect(workspace.state.cloudConnections?.contains { $0.id == previous.id } == false)
        workspace.connectionError = "offline"
        input = "new-fixture"
        let add = CloudKeyForm(taking: &input, replacing: nil)
        #expect(await workspace.saveCloudKey(method: .xAIKey, form: add) == false)
    }
}
