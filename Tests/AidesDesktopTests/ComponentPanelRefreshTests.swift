import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPanelRefreshTests {
    @Test func timerFollowsOnlyVisibleLayoutAndDropsRepliesAfterHide() async throws {
        let area = UUID()
        let original = ComponentJSON.object(["id": .string("balance"), "version": .number(6),
            "area": .string(area.uuidString), "kind": .string("widget"), "projects": .array([]),
            "installation": .string("local"), "enabled": .bool(true)])
        let resized = original.updating("widgetLayout", .object(["order": .number(1), "size": .string("large"),
            "name": .string("Spending"), "hidden": .bool(false)]))
        let hidden = resized.updating("widgetLayout", .object(["hidden": .bool(true)]))
        var current = original
        var requests = [ComponentClient.Payload]()
        var duringRead: (@MainActor () async -> Void)?
        let client = ComponentClient(area: area) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["revision": .number(1), "widgetRevision": .number(current == original ? 1 : 2),
                                "installations": .array([]), "bindings": .array([current])])
            }
            requests.append(payload)
            if payload["action"] == .string("invoke") {
                await duringRead?()
                return .string("late")
            }
            return .object([:])
        }
        await client.refresh()
        let epoch = client.epoch
        current = resized
        await client.refresh(force: true)
        #expect(client.epoch == epoch && requests.isEmpty)
        _ = try await client.pageRequest("page", binding: original)
        #expect(requests.count == 1)
        #expect(requests.first?["version"] == .number(6))
        #expect(requests.first?["binding"] == .string("balance"))
        await #expect(throws: CancellationError.self) {
            try await client.pageRequest("invoke", binding: original, fields: ["readOnly": .bool(false)])
        }
        duringRead = { [weak client] in
            current = hidden
            await client?.refresh(force: true)
        }
        let response = try? await client.pageRequest("invoke", binding: original, fields: ["readOnly": .bool(true)])
        #expect(response == nil && client.epoch == epoch)
        for changed in [hidden, resized.updating("version", .number(7)), resized.updating("enabled", .bool(false)),
                        resized.updating("installation", .string("fork")), resized.updating("connector", .string("other")),
                        resized.updating("projects", .array([.string("restricted")]))] {
            current = changed
            await client.refresh(force: true)
            await #expect(throws: CancellationError.self) { try await client.pageRequest("page", binding: original) }
        }
        #expect(requests.count == 2)
    }
}
