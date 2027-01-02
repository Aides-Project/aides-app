#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class WidgetRunnerBundle {}

struct WidgetPublicationTests {
    @Test func unrelatedJournalCommitsAndIdleWaitsHaveNoWidgetPayload() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let start = try await service.bootstrap(deviceID: fixture.peer)
        #expect(start.components?.sources.isEmpty == true)
        let idle = try await service.changes(after: start.cursor, deviceID: fixture.peer, timeout: .milliseconds(24))
        #expect(idle.components == nil && idle.commits.isEmpty)
        try await service.store.update { $0.revise() }
        let unrelated = try await service.changes(after: start.cursor, deviceID: fixture.peer, timeout: .zero)
        #expect(unrelated.components == nil && !unrelated.commits.isEmpty)
        try await service.store.update { $0.contextRevision = ($0.contextRevision ?? 0) + 1 }
        let published = try await service.changes(after: unrelated.cursor, deviceID: fixture.peer, timeout: .zero)
        #expect(published.components != nil && published.cursor.position == unrelated.cursor.position + 1)
        #expect(published.revision == unrelated.revision)
        let stranger = UUID()
        await #expect(throws: (any Error).self) { try await service.changes(after: start.cursor, deviceID: stranger, timeout: .zero) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
    func calendarPublishesCommittedContentToBothAuthorizedSessions() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let connector = try #require(w.connector)
        let widget = try #require(w.widget)
        let service = w.f.service
        let data = try await w.call("createDataset", ["area": .id(w.area), "name": .string("Synthetic"),
            "entry": .string("calendar"), "installation": .id(w.installation)]).identifier("dataset")
        let grant = CJ.object(["dataset": .id(data), "permissions": .array([.string("read"), .string("manage")])])
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("connector"),
            "entry": .string("calendar"), "id": .id(connector.id), "version": .int(connector.version),
            "operations": .array(["list", "commit", "agenda", "schedule"].map(CJ.string)),
            "slots": .object(["calendar": grant]), "timeZone": .string("UTC")
        ])])
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("widget"),
            "entry": .string("agenda"), "id": .id(widget.id), "version": .int(widget.version),
            "connector": .id(connector.id)
        ])])
        let current = await service.store.snapshot()
        let page = try current.activeBinding(widget.id)
        let name = page.id.uuidString
        let runner = Bundle(for: WidgetRunnerBundle.self).bundleURL.deletingLastPathComponent().appending(path: "AidesComponentRunner")
        func agenda(_ device: UUID) async throws -> CJ {
            let payload = CJ.object(["action": .string("invoke"), "area": .id(w.area),
                "binding": .id(page.id), "version": .int(page.version), "requestID": .id(UUID()),
                "operation": .string("agenda"), "source": .string("week"), "timeZone": .string("UTC"),
                "readOnly": .bool(true), "input": .object([:]), "presentationVersion": .int(4),
                "hostCapabilities": HostCapability.advertisement])
            let reply = try await service.invokePage(payload, device: device, delivery: .init(testRunnerURL: runner))
            return try #require(reply["data"])
        }
        let empty = try await agenda(w.f.owner)
        let today = try empty.field("from")
        #expect(empty["items"] == .array([]))
        let devices = [w.f.owner, w.f.peer]
        let unrelated = try await w.call("createDataset", ["area": .id(w.area), "name": .string("Other"),
            "entry": .string("calendar"), "installation": .id(w.installation)]).identifier("dataset")
        let start = try await service.bootstrap(deviceID: w.f.owner)
        let initial = try #require(start.components?.sources[name])
        #expect(initial.shareable && initial.calendar)
        try await service.store.update {
            $0.components.datasets[unrelated]?.revision += 1
            $0.revise()
        }
        let other = try await service.changes(after: start.cursor, deviceID: w.f.owner, timeout: .zero)
        #expect(other.components?.sources[name] == initial)
        let values: [String?] = ["Amber", "Indigo", nil]
        for (index, title) in values.enumerated() {
            let baseline = try await service.bootstrap(deviceID: w.f.owner)
            let outside = try await service.bootstrap(deviceID: w.f.peer)
            let snapshots = [baseline, outside]
            // Subscribe before writing. There is no timer telling the client
            // to inspect a version or read the calendar again.
            async let waiting = service.changes(after: baseline.cursor, deviceID: w.f.owner, timeout: .seconds(10))
            try await service.store.update {
                $0.components.datasets[data]?.records["events"] = title.map {
                    [.object(["id": .string("event"), "version": .int(index+1), "title": .string($0),
                              "date": .string(today), "time": .string("12:30"), "timeZone": .string("UTC")])]
                } ?? []
                $0.components.datasets[data]?.revision += 1
                $0.contextRevision = ($0.contextRevision ?? 0) + 1
                $0.revise()
            }
            let local = try await waiting
            // Missed wakeup on the peer still resolves the same publication.
            let peer = try await service.changes(after: outside.cursor, deviceID: w.f.peer, timeout: .zero)
            for (position, notice) in [local, peer].enumerated() {
                let before = try #require(snapshots[position].components?.sources[name])
                let next = try #require(notice.components?.sources[name])
                #expect(before.access == next.access && before.content != next.content)
                let restored = try await service.bootstrap(deviceID: devices[position])
                #expect(restored.components?.sources[name] == next)
                let wire = try AppJSON.encoder().encode(notice.components)
                #expect(!String(decoding: wire, as: UTF8.self).contains("Indigo"))
                let rows = try await agenda(devices[position])
                #expect(rows["items"]?.list.first?["title"]?.stringValue == title)
                #expect(rows["count"] == .int(title == nil ? 0 : 1))
                print("calendar session=\(position) mutation=\(index) answers=\(rows["items"]?.list.count ?? -1)")
            }
        }
        let snapshot = try await service.bootstrap(deviceID: w.f.peer)
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("widget"),
            "entry": .string("agenda"), "id": .id(page.id), "version": .int(page.version),
            "connector": .id(connector.id), "enabled": .bool(false)
        ])])
        let revoked = try await service.changes(after: snapshot.cursor, deviceID: w.f.peer, timeout: .zero)
        #expect(revoked.components != nil && revoked.components?.sources[name] == nil)
        await #expect(throws: (any Error).self) { try await agenda(w.f.peer) }
    }
}
#endif
