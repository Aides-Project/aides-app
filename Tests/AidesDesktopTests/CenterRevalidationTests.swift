import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class RevalidationHost {
    let workspace = Workspace(preview: true)
    let id = UUID(), device = UUID()
    var indexDevice: UUID?
    var calls = [String]()
    var stamp = Date()
    var expiry = Date().addingTimeInterval(3600)
    var unavailable = false
    var suspended = false
    var cached = false
    var manualInstallation = false

    init() { workspace.deviceID = device }

    func model() -> CenterModel {
        let client = ComponentClient(area: nil) { [self] request in
            let action = try #require(request["action"]?.stringValue)
            calls.append(action)
            var reply: ComponentClient.Payload = [
                "workspaceID": .string(id.uuidString), "revision": .number(7),
                "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(true)
            ]
            switch action {
            case "catalog":
                let item = ComponentJSON.object(["source": .string("github"), "official": .bool(true),
                                                 "id": .string(device.uuidString), "updatePolicy": .string("manual")])
                reply["installations"] = .array(manualInstallation ? [item] : [])
            case "revision": break
            case "updates":
                if request["cachedOnly"] == .bool(true) {
                    reply["updates"] = .array([])
                    break
                }
                #expect(request["fresh"] == .bool(true))
                throw URLError(.timedOut)
            case "index":
                reply["deviceID"] = .string((indexDevice ?? device).uuidString)
                reply["catalogRevision"] = .number(1)
                reply["centerVersion"] = .number(1)
                reply["entries"] = .array([])
                reply["cached"] = .bool(cached)
                reply["expiresAt"] = .string(expiry.ISO8601Format())
            case "center":
                #expect(request["kind"] == .string("index"))
                #expect(request["workspaceID"] == reply["workspaceID"])
                if unavailable { throw URLError(.resourceUnavailable) }
                if suspended { try await Task.sleep(for: .seconds(5)) }
                let locale = try #require(request["locale"])
                reply["content"] = .object(["schemaVersion": .number(1), "locale": locale, "entries": .array([])])
                reply["catalogRevision"] = .number(1)
                reply["cached"] = .bool(cached)
                reply["checkedAt"] = .string(stamp.ISO8601Format())
            default: throw ServerError.invalidResponse
            }
            return .object(reply)
        }
        return CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
    }
}

@MainActor struct CenterRevalidationTests {
    @Test func passiveReadRefreshesOnlyStaleMediaAndLeavesManualFailureVisible() async throws {
        let host = RevalidationHost(), model = host.model()
        // A manual scan is only offered with an eligible installed item.
        host.manualInstallation = true
        host.stamp = Date().addingTimeInterval(-301)
        await model.load()
        #expect(host.calls.filter { $0 != "updates" } == ["catalog", "index", "center"])
        #expect(host.calls.filter { $0 == "updates" }.count == 1)
        #expect(model.media.checkedAt == host.stamp.ISO8601Format())
        await model.checkUpdates()
        #expect(host.calls.suffix(2) == ["revision", "updates"])
        let failure = try #require(model.checkFailure)
        host.calls.removeAll()
        host.stamp = Date()
        var callbacks = 0
        await model.load(ifChanged: true) {
            #expect(!model.loading && host.calls == ["revision"])
            callbacks += 1
        }
        #expect(callbacks == 1 && host.calls == ["revision", "center"])
        #expect(model.media.checkedAt == host.stamp.ISO8601Format())
        #expect(model.checkFailure == failure && !model.checking)
        host.calls.removeAll()
        await model.load(ifChanged: true)
        #expect(host.calls == ["revision"] && model.checkFailure == failure)
    }

    @Test func passiveReadRetriesFirstFailureWithoutRebinding() async {
        let host = RevalidationHost(), model = host.model()
        host.unavailable = true
        await model.load()
        #expect(model.media.failed && model.media.index == nil)
        host.unavailable = false
        await model.load(ifChanged: true)
        #expect(host.calls == ["catalog", "index", "center", "revision", "center"])
        #expect(!model.media.failed && model.media.index != nil)
    }

    @Test func passiveReadRetriesCancelledFirstRequest() async throws {
        let host = RevalidationHost(), model = host.model()
        host.suspended = true
        let initial = Task { await model.load() }
        defer { initial.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while host.calls.last != "center", ContinuousClock.now < deadline { await Task.yield() }
        try #require(host.calls.last == "center")
        initial.cancel()
        await initial.value
        #expect(!model.media.failed && model.media.index == nil && !model.loading)
        host.suspended = false
        await model.load(ifChanged: true)
        #expect(host.calls == ["catalog", "index", "center", "revision", "center"])
        #expect(model.media.index != nil)
    }

    @Test func invalidatedLeaseRequiresNewValidatedCatalogEvenAtSameRevision() async {
        let host = RevalidationHost(), model = host.model()
        await model.load()
        #expect(model.media.index != nil)
        model.client.invalidate()
        host.indexDevice = UUID()
        host.calls.removeAll()
        await model.load(ifChanged: true)
        #expect(host.calls == ["catalog", "index"])
        #expect(model.catalog == nil && model.media.index == nil && model.failure != nil)
    }

    @Test func expiredCatalogMustBeRenewedBeforeIndexAndMetadataChangesKeepThrottle() async {
        let host = RevalidationHost(), model = host.model()
        host.expiry = Date().addingTimeInterval(-1)
        await model.load()
        #expect(host.calls == ["catalog", "index"] && model.media.index == nil)
        host.expiry = Date().addingTimeInterval(3600)
        host.calls.removeAll()
        await model.load(ifChanged: true)
        #expect(host.calls == ["revision", "index", "center"] && model.media.index != nil)
        host.cached = true
        host.calls.removeAll()
        await model.load()
        await model.load(ifChanged: true)
        #expect(host.calls == ["catalog", "index", "revision"])
    }
}
