import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class WithdrawalHost {
    let fixture = MediaFixture()
    let workspace = Workspace(preview: true)
    var signedRevision = 1
    var receipt: ComponentJSON = .number(1)
    var otherWorkspace = false
    var advanceAgain = false
    var holdIndex = false
    var calls = [String]()

    func model() -> CenterModel {
        workspace.deviceID = UUID(uuidString: fixture.device)
        let client = ComponentClient(area: nil) { [self] request in
            let action = try #require(request["action"]?.stringValue)
            calls.append(action)
            var fields: ComponentClient.Payload = [
                "workspaceID": .string(fixture.workspace), "revision": .number(7)
            ]
            switch action {
            case "catalog": fields["installations"] = .array([])
            case "revision": break
            case "index":
                while holdIndex { try await Task.sleep(for: .milliseconds(5)) }
                if advanceAgain {
                    receipt = .number(Double(signedRevision + 1))
                }
                fields["deviceID"] = .string(fixture.device)
                fields["centerVersion"] = .number(1)
                fields["catalogRevision"] = .number(Double(signedRevision))
                fields["entries"] = .array(signedRevision == 1 ? [fixture.signed] : [])
                fields["cached"] = .bool(false)
                if advanceAgain { signedRevision += 1 }
            case "center":
                #expect(request["workspaceID"] == fields["workspaceID"])
                if otherWorkspace { fields["workspaceID"] = .string(UUID().uuidString) }
                fields["catalogRevision"] = receipt
                fields["cached"] = .bool(false)
                fields["checkedAt"] = .string(Date().addingTimeInterval(-301).ISO8601Format())
                if request["kind"] == .string("asset") {
                    fields["content"] = .string(fixture.png)
                } else {
                    #expect(request["kind"] == .string("index"))
                    // Stale display records cannot restore a withdrawn offer.
                    let locale = try #require(request["locale"])
                    fields["content"] = fixture.index.updating("locale", locale)
                }
            default: throw ServerError.invalidResponse
            }
            return .object(fields)
        }
        return CenterModel(workspace: workspace, client: client, media: fixture.media)
    }
}

@MainActor struct CenterWithdrawalTests {
    @Test func remoteWithdrawalRetiresPixelsBeforeSignedRereadAtSameInstallationRevision() async throws {
        let host = WithdrawalHost(), model = host.model()
        let f = host.fixture
        await model.load()
        f.media.resumeLayout()
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(file)?.width == 72)
        #expect(f.media.layout?.strings("daily") == ["calendar"])
        #expect(model.entries.count == 1 && model.client.revision == 7)
        host.calls.removeAll()
        host.signedRevision = 2
        host.receipt = .number(2)
        host.holdIndex = true
        let read = Task { await model.load(ifChanged: true) }
        defer { host.holdIndex = false; read.cancel() }
        try await f.waitFor { host.calls.last == "index" }
        #expect(model.catalog == nil && model.entries.isEmpty && model.readOnly)
        #expect(f.media.index == nil && f.media.layout == nil && !f.media.permits(file))
        #expect(f.media.pipeline.peek(file, from: f.media) == nil)
        host.holdIndex = false
        await read.value
        #expect(host.calls == ["revision", "center", "index", "center"])
        #expect(model.catalog?["catalogRevision"] == .number(2) && model.client.revision == 7)
        #expect(model.failure == nil && !model.loading && model.entries.isEmpty)
        #expect(f.media.index?.items("entries").isEmpty == true && !f.media.permits(file))
    }

    @Test func staleSignedRereadCannotReinstateCatalogAndRepeatedAdvanceIsBounded() async {
        let host = WithdrawalHost(), model = host.model()
        await model.load()
        host.calls.removeAll()
        host.receipt = .number(2)
        await model.load(ifChanged: true)
        #expect(host.calls == ["revision", "center", "index"])
        #expect(model.failure != nil && model.catalog == nil && model.media.index == nil)
        host.calls.removeAll()
        host.signedRevision = 2
        host.advanceAgain = true
        await model.load(ifChanged: true)
        #expect(host.calls == ["revision", "index", "center", "index", "center"])
        #expect(model.failure != nil && model.catalog == nil && !model.loading)
        host.advanceAgain = false
        await model.load(ifChanged: true)
        #expect(model.catalog?["catalogRevision"] == .number(4) && model.failure == nil)
    }

    @Test func assetAdvanceCannotFollowResetIntoAnotherSession() async throws {
        let host = WithdrawalHost(), model = host.model()
        await model.load()
        let f = host.fixture
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        host.holdIndex = true
        host.receipt = .number(2)
        host.signedRevision = 2
        #expect(await f.media.fetch(file) == nil)
        try await f.waitFor { host.calls.last == "index" }
        #expect(!f.media.permits(file) && model.catalog == nil)
        model.reset()
        host.holdIndex = false
        #expect(model.catalog == nil && model.media.index == nil && !model.loading)
    }

    @Test func unrelatedAndMalformedReceiptsCannotRetireCurrentScope() async throws {
        let host = WithdrawalHost(), model = host.model()
        await model.load()
        let f = host.fixture
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        host.calls.removeAll()
        host.receipt = .number(2)
        host.otherWorkspace = true
        await model.load(ifChanged: true)
        host.otherWorkspace = false
        host.receipt = .number(2.5)
        await model.load(ifChanged: true)
        #expect(host.calls == ["revision", "center", "revision", "center"])
        #expect(f.media.permits(file) && model.entries.count == 1)
    }
}
