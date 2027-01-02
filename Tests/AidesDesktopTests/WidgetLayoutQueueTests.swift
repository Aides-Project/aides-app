import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetLayoutQueueTests {
    /// Independent clients use separate catalogs and a shared synthetic host.
    /// Network failures can be injected on either side of the commit.
    @MainActor private final class Host {
        let area = UUID(), workspace = UUID(), generation = UUID()
        let ids = ["small","medium","small","medium"].map { UUID().uuidString + ":" + $0 }
        var columns = 4
        var rows: [ComponentJSON] = []
        var local = 1, global = 4, revision = 5
        var writes: [ComponentClient.Payload] = []
        var lookups: [ComponentClient.Payload] = []
        var receipt: ComponentJSON?
        var lostReply = false, rejectFirst = false, forgedReceipt = false
        var corruptReadback = false, legacy = false, revoke = false, cancel = false

        init() {
            rows = ids.enumerated().map { index, id in
                .object(["id": .string(id), "binding": .string(WidgetGridItem.bindingID(for: id)), "version": .number(3), "generation": .string(generation.uuidString),
                         "placeholder": .bool(index == 3), "size": .string(index.isMultiple(of: 2) ? "small" : "medium"), "name": .string(""),
                         "hidden": .bool(true), "order": .number(Double(index))])
            }
        }

        func open() async -> ComponentClient {
            let client = ComponentClient(area: area) { [self] in try respond($0) }
            await client.refresh(force: true)
            return client
        }

        private func respond(_ fields: ComponentClient.Payload) throws -> ComponentJSON {
            switch fields["action"]?.stringValue {
            case "catalog":
                let layout = ComponentJSON.object([
                    "version": .number(3), "areaRevision": .number(Double(local)),
                    "columns": .number(Double(columns)), "items": .array(rows)
                ])
                return ComponentJSON.object([
                    "workspaceID": .string(workspace.uuidString), "revision": .number(Double(revision)),
                    "widgetRevision": .number(Double(global)), "installations": .array([])
                ]).updating("widgetGrid", legacy ? nil : layout)
            case "widgetLayoutReceipt":
                lookups.append(fields)
                guard let receipt, receipt["requestID"] == fields["requestID"] else {
                    throw URLError(.resourceUnavailable)
                }
                return receipt
            case "widgetLayout":
                writes.append(fields)
                if cancel { throw CancellationError() }
                guard fields["areaRevision"]?.intValue == local, !(rejectFirst && writes.count == 1) else {
                    throw URLError(.badServerResponse)
                }
                columns = try #require(fields["columns"]?.intValue)
                let proposed = try #require(fields["items"]?.arrayValue)
                rows = proposed.enumerated().map { index, item in
                    item.updating("name", .string("")).updating("placeholder", .bool(item.fieldID == ids[3]))
                        .updating("order", .number(Double(index + 20)))
                }
                global += 2 // another Area also committed
                local = global
                let result = ComponentJSON.object([
                    "requestID": forgedReceipt ? .string(UUID().uuidString) : fields["requestID"] ?? .null,
                    "area": .string(area.uuidString),
                    "areaRevision": .number(Double(local)), "widgetRevision": .number(Double(local))
                ])
                receipt = result
                if corruptReadback { rows[0] = rows[0].updating("column", nil) }
                if revoke { rows.removeFirst() }
                if lostReply { throw URLError(.networkConnectionLost) }
                return result
            default: throw URLError(.unsupportedURL)
            }
        }
    }

    private func settled(_ layout: WidgetLayoutQueue) async throws {
        for _ in 0..<200 {
            if !layout.busy { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Queue did not drain")
    }

    @Test func sameGrantCanKeepAnUnsubmittedDragButCannotReuseAnOldWrite() async throws {
        let host = Host(), id = host.ids[0]
        let binding = WidgetGridItem.bindingID(for: id)
        let client = await host.open()
        let layout = client.widgetLayout
        #expect(layout.place(id, size: .small))
        try await settled(layout)
        func publish(_ grant: String) async {
            host.revision += 1
            let event = ComponentPublication(revision: host.revision, widgetRevision: host.global,
                sources: [binding: .init(access: grant, content: UUID().uuidString, calendar: false, shareable: true)])
            client.observe(event)
            await client.refresh(publication: event)
        }
        await publish("A")
        let initial = layout.token
        await publish("A")
        #expect(layout.token == initial && host.writes.count == 1)
        #expect(layout.move(id, to: .init(row: 3, column: 2), token: initial))
        try await settled(layout)
        #expect(host.writes.last?["revision"]?.intValue == host.revision)
        let active = layout.token
        await publish("B")
        #expect(layout.token != active && !layout.move(id, to: .init(row: 1, column: 1), token: active))
        #expect(host.writes.count == 2)
    }

    @Test func reservesThreeSlotsInOrderAndSendsOnlyAuthorizedLayoutFields() async throws {
        let host = Host()
        let client = await host.open()
        let layout = client.widgetLayout
        let ids = host.ids
        #expect(layout === client.widgetLayout)
        #expect(layout.place(ids[0], size: .small))
        #expect(layout.place(ids[1], size: .medium))
        #expect(layout.place(ids[2], size: .small))
        #expect(!layout.place(ids[2], size: .small))
        #expect(!layout.place(ids[2], size: .large))
        #expect(layout.isPlacing(ids[1]))
        #expect(layout.isPlaceholder(ids[3]) && !layout.place(ids[3], size: .medium))
        #expect(!layout.place(UUID().uuidString, size: .large))
        #expect(layout.grid?.visible.map(\.id) == Array(ids.prefix(3)))
        #expect(layout.grid?[ids[2]]?.position == WidgetGridPosition(row: 0, column: 3))
        #expect(layout.pending == Set(ids.prefix(3)))
        layout.setColumns(2)
        try await settled(layout)
        #expect(layout.pending.isEmpty && layout.message == nil)
        #expect(layout.grid?.columns == 2 && host.columns == 4)
        layout.setColumns(4)
        #expect(layout.grid?[ids[2]]?.position == WidgetGridPosition(row: 0, column: 3))
        #expect(host.writes.count == 3 && host.lookups.isEmpty)
        #expect(Set(host.writes.compactMap { $0["requestID"]?.stringValue }).count == 3)
        #expect(host.writes.compactMap { $0["areaRevision"]?.intValue } == [1, 6, 8])
        #expect(host.writes.compactMap { $0["widgetRevision"]?.intValue } == [4, 6, 8])
        for (index, fields) in host.writes.enumerated() {
            #expect(Set(fields.keys) == ["area", "workspaceID", "action", "revision", "widgetRevision",
                                         "areaRevision", "layoutVersion", "requestID", "columns", "items"])
            #expect(fields["revision"] == .number(5) && fields["layoutVersion"] == .number(3))
            #expect(fields["workspaceID"] == .string(host.workspace.uuidString))
            #expect(fields["area"] == .string(host.area.uuidString))
            let items = try #require(fields["items"]?.arrayValue)
            #expect(items.count == 4 && items.filter { !$0.flag("hidden") }.count == index + 1)
            for item in items {
                let keys = try #require(item.objectValue?.keys)
                let base: Set<String> = ["id", "version", "generation", "size", "binding", "hidden"]
                #expect(Set(keys) == (item.flag("hidden") ? base : base.union(["row", "column"])))
            }
        }
    }

    @Test func resolvesLostReplyOnceThenRestoresEveryDisplacedCard() async throws {
        let host = Host()
        let client = await host.open()
        let layout = client.widgetLayout
        let a = host.ids[0], b = host.ids[2]
        #expect(layout.place(a, size: .small))
        #expect(layout.place(b, size: .small))
        try await settled(layout)
        let original = try #require(layout.grid)
        let target = try #require(original[b]?.position)
        let token = layout.token
        layout.setColumns(2)
        layout.setColumns(4)
        #expect(!layout.move(a, to: target, token: token))
        #expect(!layout.move(b, to: target, token: layout.token))
        host.lostReply = true
        #expect(layout.move(a, to: target, token: layout.token))
        try await settled(layout)
        #expect(layout.grid?[a]?.position == target && layout.grid?[b]?.position == original[a]?.position)
        #expect(host.writes.count == 3 && host.lookups.count == 1)
        let lookup = try #require(host.lookups.first)
        #expect(Set(lookup.keys) == ["action", "area", "workspaceID", "requestID"])
        #expect(lookup["requestID"] == host.writes.last?["requestID"])
        host.global += 1
        await client.refresh(force: true)
        #expect(layout.move(a, to: .init(row: 0, column: 0), token: layout.token))
        try await settled(layout)
        #expect(layout.grid?[a]?.position == original[a]?.position && layout.grid?[b]?.position == target)
        #expect(host.writes.count == 4 && host.lookups.count == 2)
    }

    @Test func failedReservationReleasedAndRemainingEditsUseTheVacancy() async throws {
        let host = Host()
        host.rejectFirst = true
        let client = await host.open()
        let layout = client.widgetLayout
        let a = host.ids[0], b = host.ids[1]
        #expect(layout.place(a, size: .small))
        #expect(layout.place(b, size: .medium))
        try await settled(layout)
        #expect(layout.message != nil && host.lookups.count == 1 && host.writes.count == 2)
        #expect(layout.grid?[a]?.hidden == true)
        #expect(layout.grid?[b]?.position == WidgetGridPosition(row: 0, column: 0))
        #expect(layout.hide(b))
        try await settled(layout)
        #expect(layout.grid?[b]?.size == .medium && layout.grid?[b]?.hidden == true)
        #expect(layout.message == nil)
    }

    @Test func threeSizesShareOneReadScopeAndSurviveIndependentEdits() async throws {
        let host = Host()
        let client = await host.open()
        let layout = client.widgetLayout
        let binding = WidgetGridItem.bindingID(for: host.ids[0])
        let ids = WidgetGridSize.allCases.map { WidgetGridItem.instanceID(bindingID: binding, size: $0) }
        for (size, id) in zip(WidgetGridSize.allCases, ids) {
            #expect(layout.place(id, size: size))
            #expect(!layout.place(id, size: size))
        }
        #expect(!layout.isVisible(bindingID: binding))
        try await settled(layout)
        #expect(layout.message == nil)
        #expect(layout.isVisible(bindingID: binding))
        let remote = await host.open()
        #expect(remote.widgetLayout.grid == layout.grid)
        #expect(remote.widgetLayout.grid?.visible.count == 3)
        #expect(layout.move(ids[2], to: .init(row: 4, column: 2), token: layout.token))
        try await settled(layout)
        for (index, id) in ids.enumerated() {
            #expect(layout.hide(id))
            #expect(layout.isVisible(bindingID: binding) == (index < 2))
            try await settled(layout)
            await remote.refresh(force: true)
            #expect(remote.widgetLayout.grid == layout.grid)
            #expect(layout.grid?[ids[2]]?.position == .init(row: 4, column: 2))
        }
    }

    @Test func staleSecondClientCannotOverwriteAnotherDevicesMove() async throws {
        let host = Host()
        let first = await host.open()
        let second = await host.open()
        let a = host.ids[0], b = host.ids[1]
        #expect(first.widgetLayout.place(a, size: .small))
        try await settled(first.widgetLayout)
        #expect(second.widgetLayout.place(b, size: .medium))
        try await settled(second.widgetLayout)
        #expect(second.widgetLayout.message != nil)
        #expect(second.widgetLayout.grid?[a]?.hidden == false && second.widgetLayout.grid?[b]?.hidden == true)
        #expect(host.writes.count == 2)
        let layout = first.widgetLayout
        #expect(layout.move(a, to: .init(row: 2, column: 0), token: layout.token))
        try await settled(layout)
        await second.refresh(force: true)
        #expect(second.widgetLayout.hide(a))
        try await settled(second.widgetLayout)
        await first.refresh(force: true)
        #expect(layout.grid?[a]?.hidden == true)
        #expect(host.writes.count == 4)
    }

    @Test func receiptAndUnrepairedReadbackMustBothMatch() async throws {
        for mode in 0..<3 {
            let host = Host()
            host.forgedReceipt = mode == 0
            host.corruptReadback = mode == 1
            host.revoke = mode == 2
            let client = await host.open()
            let layout = client.widgetLayout
            #expect(layout.place(host.ids[0], size: .small))
            #expect(layout.place(host.ids[1], size: .medium))
            try await settled(layout)
            #expect(host.writes.count == 1)
            #expect(layout.message != nil && layout.pending.isEmpty)
            if mode == 2 { #expect(layout.grid?[host.ids[0]] == nil) }
        }
    }

    @Test func cancelledTransportDoesNotCarryPendingWritesAcrossLeases() async throws {
        let host = Host()
        let client = await host.open()
        let layout = client.widgetLayout
        host.cancel = true
        #expect(layout.place(host.ids[0], size: .small))
        #expect(layout.place(host.ids[1], size: .medium))
        try await settled(layout)
        #expect(layout.pending.isEmpty && layout.grid == nil && !layout.canEdit)
        #expect(host.writes.count == 1 && host.lookups.isEmpty)
        host.cancel = false
        await client.refresh(force: true)
        #expect(layout.canEdit && layout.grid?.visible.isEmpty == true)
        #expect(host.writes.count == 1)
    }

    @Test func invalidationClearsDraftAndLegacyHostsAreReadOnly() async throws {
        let host = Host()
        let client = await host.open()
        let layout = client.widgetLayout
        let id = host.ids[0]
        let binding = ComponentJSON.object(["id": .string(WidgetGridItem.bindingID(for:id)), "version": .number(3),
            "installation": .string("source"), "area": .string(host.area.uuidString)])
        let installation = ComponentJSON.object(["id": .string("source"), "generation": .string(host.generation.uuidString)])
        #expect(layout.matches(binding, installation: installation))
        #expect(!layout.matches(binding, installation: installation.updating("generation", .string(UUID().uuidString))))
        #expect(layout.place(id, size: .small))
        client.invalidate()
        #expect(!layout.busy && !layout.canEdit && layout.grid == nil && layout.pending.isEmpty)
        host.legacy = true
        await client.refresh(force: true)
        #expect(!layout.editable && !layout.place(id, size: .small))
        #expect(layout.message != nil && host.writes.isEmpty)
    }
}
