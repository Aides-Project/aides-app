import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

#if DEBUG
@MainActor private final class NoticeHost {
    let workspace = Workspace(preview: true)
    let id = UUID(), device = UUID(), installation = UUID()
    var pauseHistory = false
    var failHistory = false
    var failManual = true
    var onManual: (() -> Void)?
    var historyReads = 0

    func model() -> CenterModel {
        workspace.deviceID = device
        let client = ComponentClient(area: nil) { [self] request in
            var reply: ComponentClient.Payload = [
                "workspaceID": .string(id.uuidString), "revision": .number(7), "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(true)
            ]
            switch request["action"]?.stringValue {
            case "catalog":
                reply["installations"] = .array([.object([
                    "id": .string(installation.uuidString), "source": .string("github"), "official": .bool(true)
                ])])
            case "index":
                reply["deviceID"] = .string(device.uuidString)
                reply["catalogRevision"] = .number(1)
                reply["entries"] = .array([])
                reply["cached"] = .bool(false)
            case "revision": break
            case "updates":
                if request["cachedOnly"] == .bool(true) {
                    historyReads += 1
                    if pauseHistory { try await Task.sleep(for: .seconds(10)) }
                    if failHistory { throw URLError(.timedOut) }
                } else {
                    try #require(request["fresh"] == .bool(true))
                    onManual?()
                    if failManual { throw URLError(.timedOut) }
                }
                reply["updates"] = .array([.object([
                    "installation": .string(installation.uuidString), "checkedAt": .string("2026-12-22T06:00:00Z")
                ])])
            default: throw ServerError.invalidResponse
            }
            return .object(reply)
        }
        return CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
    }
}

@MainActor struct CenterNoticeTests {
    @Test func manualFailureSurvivesFullReadAfterFirstHistoryRequestWasInterrupted() async throws {
        let host = NoticeHost(), model = host.model()
        host.pauseHistory = true
        let initial = Task { await model.load() }
        defer { initial.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (model.catalog == nil || host.historyReads == 0), ContinuousClock.now < deadline {
            await Task.yield()
        }
        try #require(model.catalog != nil && !model.loading && host.historyReads == 1)
        // WorkspaceComponents blocks componentRefresh while checking, so a
        // cancelled first load never records its completed generation.
        host.onManual = { initial.cancel() }
        await model.checkUpdates()
        host.onManual = nil
        try #require(initial.isCancelled)
        await initial.value
        let manual = try #require(model.checkFailure)
        #expect(model.checkedAt == nil && !model.checking)

        host.pauseHistory = false
        await model.load(ifChanged: false)
        #expect(host.historyReads == 2 && model.notices.count == 1)
        #expect(model.checkedAt?.ISO8601Format() == "2026-12-22T06:00:00Z")
        #expect(model.checkFailure == manual)

        host.failHistory = true
        await model.load(force: true)
        let both = try #require(model.checkFailure)
        #expect(both.contains(manual) && both.contains(ccText("Update history unavailable.", "无法读取更新检查记录。")))
        #expect(model.checkedAt == nil && model.notices.isEmpty)
        host.failHistory = false
        await model.load()
        #expect(model.checkFailure == manual && model.checkedAt != nil)

        host.failManual = false
        await model.checkUpdates()
        #expect(model.checkFailure == nil && model.notices.count == 1)
    }

    @Test func historyFailureClearsOnReadAndResetClearsBothFailures() async throws {
        let host = NoticeHost(), model = host.model()
        host.failHistory = true
        await model.load()
        let history = try #require(model.checkFailure)
        #expect(history == ccText("Update history unavailable.", "无法读取更新检查记录。"))
        host.failHistory = false
        await model.load()
        #expect(model.checkFailure == nil && model.checkedAt != nil)
        host.failHistory = true
        await model.load()
        await model.checkUpdates()
        let both = try #require(model.checkFailure)
        #expect(both.contains(history) && both != history)
        model.reset()
        #expect(model.checkFailure == nil && model.checkedAt == nil && model.notices.isEmpty)
    }
}
#endif
