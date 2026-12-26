#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoHistoryTests {
    @Test func sameSecondHistorySurvivesSiblingDecisionsAndCutoff() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID(), sibling = UUID()
        let fixture = try await AppleHostFixture(root, projects: [project, sibling])
        let page = fixture.page, connector = fixture.binding
        let origin = fixture.origin.id, peer = fixture.host.id
        var state = await fixture.service.store.snapshot()

        func receipt(project: UUID, time: Int, reverse: Bool = false) -> CJ {
            .object([
                "area": .id(page.area), "project": .id(project), "page": .id(page.id),
                "pageGeneration": page.generation.map(CJ.id) ?? .null, "pageVersion": .int(page.version),
                "binding": .id(connector.id), "generation": connector.generation.map(CJ.id) ?? .null,
                "version": .int(connector.version), "operation": .string("create"),
                "device": .id(reverse ? peer : origin), "approver": .id(reverse ? origin : peer),
                "status": .string(reverse ? "denied" : "ok"), "timestamp": .int(time)
            ])
        }
        func recent(_ device: UUID, _ scope: UUID?) throws -> [CJ] {
            let feed = try state.projectedActivity(area: page.area, device: device, project: scope)
            return try #require(feed["recent"]?.arrayValue)
        }

        // Put the newest receipt last by ID and the oldest first. The middle
        // 100 tie, so the feed must pick the same 99 on every projection.
        let ids = (0..<102).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        for id in ids.reversed() {
            let time = id == ids.first ? 1 : (id == ids.last ? 3 : 2)
            state.components.receipts[id] = receipt(project: project, time: time)
        }
        let before = try recent(origin, project)
        let expected = [ids[101]] + ids[1...99]
        #expect(before.compactMap { $0["id"]?.uuid } == expected)
        let siblingID = UUID()
        state.components.receipts[siblingID] = receipt(project: sibling, time: 4, reverse: true)
        #expect(try recent(peer, sibling).compactMap { $0["id"]?.uuid } == [siblingID])
        for device in [origin, peer, fixture.executor.id] {
            #expect(try recent(device, project) == before)
            #expect(try recent(device, nil).isEmpty)
        }
        #expect(throws: (any Error).self) { try recent(UUID(), project) }
    }
}
#endif
