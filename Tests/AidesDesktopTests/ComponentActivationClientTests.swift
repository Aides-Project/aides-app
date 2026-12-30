import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentActivationClientTests {
    typealias JSON = ComponentJSON
    @MainActor private final class Host {
        let area = UUID()
        let workspace = UUID()
        let device = UUID()
        let installation = UUID()
        var generation = UUID()
        var revision = 37
        var version: JSON? = .number(1)
        var switches: JSON? = .number(1)
        var previewSwitches: JSON? = .number(1)
        var history = "first"
        var calls = [String]()
        var dropped = false
        var receiptOffline = false
        var membershipOnly = false
        var retired = false
        var areaEnabled = true
        var restrictions: JSON?
        var receiptGeneration: UUID?
        var duringPreview: (@MainActor () -> Void)?
        var duringWrite: (@MainActor () async throws -> Void)?
        var disconnected = false
        var mismatched = false
        var committed: JSON?
        var previewFields: JSON?
        var receipt: JSON?
        let binding = UUID()
        let dataset = UUID()

        var item: JSON {
            .object([
                "source": .string("github"), "official": .bool(true),
                "id": .string(installation.uuidString), "generation": .string(generation.uuidString),
                "memberAreas": .array(committed == nil ? [] : [.string(area.uuidString)]),
                "manifest": .object(["version": .string("1.3.0"), "name": .string("Calendar"),
                    "connectors": .array(membershipOnly ? [] : [.object(["id": .string("calendar")])])])
            ]).updating("pausedComponentAreas", restrictions)
                .updating("ownerID", retired ? .number(368857922) : nil)
                .updating("repositoryID", retired ? .number(1499018457) : nil)
        }
        var target: ComponentSetupTarget { ComponentSetupTarget(item, device: device, reset: 1)! }
        var connector: JSON {
            .object(["kind": .string("connector"), "entry": .string("calendar"), "version": .number(1),
                     "id": .string(binding.uuidString), "area": .string(area.uuidString), "enabled": .bool(true),
                     "installation": .string(installation.uuidString), "operations": .array([.string("list")]),
                     "slots": .object(["calendar": .object(["dataset": .string(dataset.uuidString),
                                                           "permissions": .array([.string("read")])])])])
        }

        func makeClient(project: UUID? = nil) -> ComponentClient {
            ComponentClient(area: area, project: project) { [self] fields in
                let input = JSON.object(fields)
                let action = input.text("action")
                calls.append(action)
                if disconnected { throw URLError(.notConnectedToInternet) }
                if action == "catalog" {
                    let data: JSON = .object(["id": .string(dataset.uuidString), "area": .string(area.uuidString)])
                    return JSON.object(["memberships": .bool(true), "areaEnabled": .bool(areaEnabled),
                        "workspaceID": .string(workspace.uuidString), "revision": .number(Double(revision)),
                        "installations": .array([item]), "bindings": .array(committed == nil || mismatched || membershipOnly ? [] : [connector]),
                        "datasets": .array(committed == nil || membershipOnly ? [] : [data])]).updating("activationVersion", version)
                        .updating("featureSwitchVersion", switches)
                }
                #expect(input["hostCapabilities"] == HostCapability.advertisement)
                #expect(!input.items("presentationVersions").isEmpty)
                let common = fields.filter {
                    ["workspaceID","area","generation","installation","activationVersion","revision","requestID"].contains($0.key)
                }
                switch action {
                case "activationPreview":
                    previewFields = input
                    duringPreview?()
                    let resource: JSON = .object(["create": .bool(true), "key": .string("calendar"),
                                                  "permissions": .array([.string("read")])])
                    let source = connector.updating("status", .string("ready")).updating("resources", .array([resource]))
                    return JSON.object(common).updating("entries", .array(membershipOnly ? [] : [source.updating("history", .string(history))]))
                        .updating("featureSwitchVersion", previewSwitches)
                        .updating("digest", .string(String(repeating: "a", count: 64)))
                case "activate":
                    try await duringWrite?()
                    #expect(input["intent"] == previewFields?["intent"])
                    #expect(input["revision"] == .number(Double(revision)))
                    committed = input
                    revision += 1
                    let saved = connector.updating("change", .string("created"))
                    let result = JSON.object(common).updating("bindings", .array(membershipOnly ? [] : [saved]))
                        .updating("datasets", .array(membershipOnly ? [] : [.string(dataset.uuidString)]))
                        .updating("pending", .array([]))
                        .updating("revision", .number(Double(revision)))
                    receipt = result
                    if dropped { throw URLError(.timedOut) }
                    if let receiptGeneration { return result.updating("generation", .string(receiptGeneration.uuidString)) }
                    return result
                case "activationReceipt":
                    if receiptOffline { throw URLError(.notConnectedToInternet) }
                    guard let receipt, input["requestID"] == receipt["requestID"] else { throw ServerError.invalidResponse }
                    return receipt
                default: throw ServerError.invalidResponse
                }
            }
        }
    }

    #if DEBUG
    private func joining(_ host: Host) -> (Workspace, Area) {
        let area = Area(id: host.area, name: "Work", icon: .book, sortOrder: 0)
        let workspace = Workspace(preview: true)
        workspace.deviceID = host.device
        workspace.state.areas = [area]
        return (workspace, area)
    }

    @Test func areaJoinRequiresAValidMemberProjectionAndNeverFallsBackToJoin() async throws {
        let host = Host()
        let client = host.makeClient()
        let (workspace, area) = joining(host)
        await client.refresh()
        let review = try await AreaComponentActivation.add(workspace: workspace, area: area, client: client, item: host.item)
        #expect(!review) // Calendar needs connector and data review.
        #expect(host.calls == ["catalog"])
        let id = JSON.string(host.area.uuidString)
        for malformed: JSON? in [nil, .number(1), .array([id, id]), .array([.string("invalid")])] {
            #expect(!AreaComponentActivation.validMembers(host.item.updating("memberAreas", malformed)))
        }

        host.membershipOnly = true
        host.switches = nil
        await client.refresh(force: true)
        let legacy = try await AreaComponentActivation.add(workspace: workspace, area: area, client: client, item: host.item)
        #expect(!legacy) // activation-v1 always needs a full first review.
        host.switches = .number(1)
        for state in 0...3 {
            host.areaEnabled = state != 0
            host.restrictions = state == 1 ? .array([id]) : nil
            host.version = state == 2 ? nil : .number(state == 3 ? 2 : 1)
            await client.refresh(force: true)
            #expect(!AreaComponentActivation.canAdd(client: client, item: host.item))
            await #expect(throws: ComponentActivationError.self) {
                try await AreaComponentActivation.add(workspace: workspace, area: area, client: client, item: host.item)
            }
        }
        #expect(host.calls.allSatisfy { $0 == "catalog" })
    }

    @Test func areaJoinCommitsOnceAndRejectsCompetingMembershipOrLeaseChanges() async throws {
        let host = Host()
        host.membershipOnly = true
        let (workspace, area) = joining(host)
        let first = host.makeClient(), second = host.makeClient()
        await first.refresh()
        await second.refresh()
        let other = try #require(AreaComponentActivation(workspace: workspace, area: area, client: second, item: host.item))
        host.duringPreview = { workspace.deviceID = UUID() }
        await #expect(throws: ComponentActivationError.self) {
            try await AreaComponentActivation.add(workspace: workspace, area: area, client: first, item: host.item)
        }
        #expect(host.committed == nil)
        host.duringPreview = nil
        workspace.deviceID = host.device
        let before = host.item
        let result = try await AreaComponentActivation.add(workspace: workspace, area: area, client: first, item: before)
        #expect(result && first.isMember(host.item))
        #expect(host.committed?["intent"] == .object(["timeZone": .string(TimeZone.current.identifier)]))
        await second.refresh(force: true)
        await #expect(throws: ComponentActivationError.self) { try await other.perform() }
        await #expect(throws: ComponentActivationError.self) {
            try await AreaComponentActivation.add(workspace: workspace, area: area, client: first, item: before)
        }
        #expect(host.calls.filter { $0 == "activate" } == ["activate"])
        #expect(!host.calls.contains("join"))
    }

    @Test func retiredReceiptReopensReadOnlyAndNeverRecreatesRevokedAccess() async throws {
        for revoked in [false, true] {
            let host = Host()
            host.retired = true
            let (workspace, area) = joining(host)
            // The older desktop already submitted this request. Nothing in
            // the current desktop is allowed to recreate or resubmit it.
            let fields: ComponentClient.Payload = [
                "workspaceID": .string(host.workspace.uuidString), "area": .string(host.area.uuidString),
                "installation": .string(host.installation.uuidString), "generation": .string(host.generation.uuidString),
                "version": .string("1.3.0"), "digest": .string(String(repeating: "d", count: 64)),
                "activationVersion": .number(1), "requestID": .string(UUID().uuidString), "revision": .number(36)
            ]
            host.committed = .object(fields)
            host.receipt = JSON.object(fields).updating("revision", .number(37))
                .updating("bindings", .array([host.connector.updating("change", .string("created"))]))
                .updating("datasets", .array([.string(host.dataset.uuidString)])).updating("pending", .array([]))
            let suite = "AidesRetiredReceipt." + UUID().uuidString
            let store = try #require(UserDefaults(suiteName: suite))
            defer { store.removePersistentDomain(forName: suite) }
            let initial = host.makeClient()
            await initial.refresh()
            let original = try #require(AreaComponentActivation(workspace: workspace, area: area, client: initial,
                                                               item: host.item, store: store))
            try original.journal.save(fields)
            initial.invalidate()
            if revoked {
                host.mismatched = true
                host.revision += 1
            }
            let client = host.makeClient()
            await client.refresh()
            #expect(!client.permitsActivation(host.item, intent: .object([:])))
            let action = try #require(AreaComponentActivation(workspace: workspace, area: area, client: client,
                                                            item: host.item, store: store))
            #expect(action.journal.hasPending && action.current != nil)
            if revoked {
                await #expect(throws: ComponentActivationError.self) { try await action.reconcile() }
                #expect(client.bindings.isEmpty)
            } else {
                let checked = try await action.reconcile()
                #expect(checked && client.bindings == [host.connector])
            }
            #expect(!action.journal.hasPending)
            let repeated = try await action.reconcile()
            #expect(!repeated)
            #expect(host.calls == ["catalog", "catalog", "activationReceipt", "catalog"])
        }
    }

    @Test func areaJoinRecoversOnlyTheOriginalReceiptEvenAfterCatalogShowsMembership() async throws {
        for mismatch in [true, false] {
            let host = Host()
            host.membershipOnly = true
            host.receiptGeneration = mismatch ? UUID() : nil
            host.dropped = !mismatch
            host.receiptOffline = !mismatch
            let (workspace, area) = joining(host)
            let client = host.makeClient()
            await client.refresh()
            let suite = "AidesAreaJoin." + UUID().uuidString
            let store = try #require(UserDefaults(suiteName: suite))
            defer { store.removePersistentDomain(forName: suite) }
            let action = try #require(AreaComponentActivation(workspace: workspace, area: area, client: client,
                                                              item: host.item, store: store))
            await #expect(throws: ComponentActivationError.self) { try await action.perform() }
            #expect(client.isMember(host.item) && action.journal.hasPending)
            let reopened = try #require(AreaComponentActivation(workspace: workspace, area: area, client: client,
                                                                item: host.item, store: store))
            host.receiptOffline = false
            let result = try await reopened.perform()
            #expect(result && !action.journal.hasPending)
            #expect(host.calls.suffix(2) == ["activationReceipt", "catalog"])
            #expect(host.calls.filter { $0 == "activate" || $0 == "join" } == ["activate"])
        }
    }
    #endif

    @Test func activationV1AloneAllowsOnlyTheFirstFullReview() async throws {
        let host = Host()
        host.switches = nil
        host.previewSwitches = nil
        let client = host.makeClient()
        await client.refresh()
        #expect(client.supportsActivation && !client.supportsFeatureSwitches)
        let target = host.target
        for key in ["enabled", "operations", "sources", "bindings", "configurations", "datasets", "repair"] {
            let intent = JSON.object([key: key == "repair" ? .bool(true) : .object([:])])
            await #expect(throws: ComponentActivationError.self) {
                try await ComponentActivationReview.preview(client, target: target, intent: intent)
            }
        }
        #expect(host.calls == ["catalog"])
        let first = JSON.object(["timeZone": .string("UTC")])
        for history in ["removed", "reviewed", "legacy", ""] {
            host.history = history
            await #expect(throws: ComponentActivationError.self) {
                try await ComponentActivationReview.preview(client, target: target, intent: first)
            }
        }
        host.history = "first"
        let review = try await ComponentActivationReview.preview(client, target: target, intent: first)
        #expect(review.supported(by: client))
        _ = try await review.commit(client, journal: .init(client: client, target: target, store: nil))
        #expect(client.isMember(host.item))
        let calls = host.calls
        await #expect(throws: ComponentActivationError.self) {
            try await ComponentActivationReview.preview(client, target: target, intent: first)
        }
        #expect(host.calls == calls)
        #if DEBUG
        let source = ComponentActivationSource(workspace: Workspace(preview: true), client: client, item: host.item, row: host.connector)
        #expect(source == nil)
        #endif
    }

    @Test func bothCatalogAndCurrentPreviewMustAuthorizeFeatureChanges() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        let target = host.target
        let intent = JSON.object(["repair": .bool(true), "operations": .object(["calendar": .array([.string("list")])])])
        for value: JSON? in [nil, .number(2), .bool(true), .string("1")] {
            host.previewSwitches = value
            await #expect(throws: ComponentActivationError.self) {
                try await ComponentActivationReview.preview(client, target: target, intent: intent)
            }
        }
        host.previewSwitches = .number(1)
        let review = try await ComponentActivationReview.preview(client, target: target, intent: intent)
        #expect(review.supported(by: client))
        #expect(review.fields["featureSwitchVersion"] == nil)
        let epoch = client.epoch
        host.switches = nil
        await client.refresh(force: true)
        #expect(client.epoch == epoch && !review.supported(by: client))
        await #expect(throws: ComponentActivationError.self) {
            try await review.commit(client, journal: .init(client: client, target: target, store: nil))
        }
        #expect(!host.calls.contains("activate"))
    }

    @Test func oneConfirmationEvenWhenAcknowledgementIsLost() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        host.dropped = true
        let review = try await ComponentActivationReview.preview(client, target: host.target, intent: .object([:]))
        let journal = ComponentActivationJournal(client: client, target: host.target, store: nil)
        #expect(host.calls == ["catalog", "activationPreview"])
        _ = try await review.commit(client, journal: journal)
        await #expect(throws: ComponentActivationError.self) { try await review.commit(client, journal: journal) }
        #expect(host.calls == ["catalog", "activationPreview", "activate", "activationReceipt", "catalog"])
        #expect(client.bindings.count == 1 && client.datasets.count == 1)
    }

    @Test func secondWindowCannotRecoverOrOverwriteAnInFlightRequest() async throws {
        let host = Host()
        let first = host.makeClient()
        let second = host.makeClient()
        await first.refresh()
        await second.refresh()
        let target = host.target
        let initial = try await ComponentActivationReview.preview(first, target: target, intent: .object([:]))
        let competing = try await ComponentActivationReview.preview(second, target: target, intent: .object([:]))
        let suite = "AidesActivationWindows." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let one = ComponentActivationJournal(client: first, target: target, store: store)
        let two = ComponentActivationJournal(client: second, target: target, store: store)
        host.duringWrite = {
            #expect(two.hasPending)
            await #expect(throws: ComponentActivationError.self) { try await two.recover(second, target: target) }
            await #expect(throws: ComponentActivationError.self) { try await competing.commit(second, journal: two) }
            #expect(two.hasPending)
        }
        defer { host.duringWrite = nil }
        _ = try await initial.commit(first, journal: one)
        #expect(!two.hasPending)
        #expect(host.calls.filter { $0 == "activate" || $0 == "activationReceipt" } == ["activate"])
    }

    @Test func restartUsesOnlyOpaqueIdentityAndDigest() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        let review = try await ComponentActivationReview.preview(client, target: host.target, intent: .object([
            "sources": .object(["calendar": .object(["appleTicket": .string("private-ticket")])]),
            "configurations": .object(["connector:calendar": .object(["name": .string("private-setting")])])
        ]))
        let suite = "AidesActivationTests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let journal = ComponentActivationJournal(client: client, target: host.target, store: store)
        try journal.save(review.fields)
        let record = try #require(store.persistentDomain(forName: suite)?.values.first as? Data)
        let raw = String(decoding: record, as: UTF8.self)
        for text in ["intent", "private-ticket", "private-setting", "appleTicket", "sources"] {
            #expect(!raw.contains(text))
        }
        _ = try await client.request("activate", review.fields)
        let restarted = host.makeClient()
        await restarted.refresh()
        let next = ComponentActivationJournal(client: restarted, target: host.target, store: store)
        #expect(next.hasPending)
        let result = try await next.recover(restarted, target: host.target)
        #expect(result == host.receipt && !next.hasPending)
        #expect(host.calls.suffix(2) == ["activationReceipt","catalog"])
        #expect(host.calls.filter { $0 == "activate" }.count == 1)
    }

    @Test func laterRevocationDoesNotReplayOrLockOutTheNextReview() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        let review = try await ComponentActivationReview.preview(client, target: host.target, intent: .object([:]))
        let suite = "AidesActivationRevoked." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let journal = ComponentActivationJournal(client: client, target: host.target, store: store)
        try journal.save(review.fields)
        _ = try await client.request("activate", review.fields)
        host.revision += 1
        host.mismatched = true
        await #expect(throws: ComponentActivationError.self) { try await journal.recover(client, target: host.target) }
        #expect(!journal.hasPending && client.bindings.isEmpty)
        _ = try await ComponentActivationReview.preview(client, target: host.target, intent: .object([:]))
        #expect(host.calls.filter { $0 == "activate" }.count == 1)
    }

    @Test func rejectsChangedLeaseWrongGenerationMissingReadbackAndLegacyServer() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        let original = host.target
        let journal = ComponentActivationJournal(client: client, target: original, store: nil)
        let review = try await ComponentActivationReview.preview(client, target: original, intent: .object([:]))
        host.generation = UUID()
        await client.refresh(force: true)
        await #expect(throws: ComponentActivationError.self) { try await review.commit(client, journal: journal) }
        #expect(!host.calls.contains("activate"))
        host.version = nil
        await client.refresh(force: true)
        #expect(!client.supportsActivation)
        await #expect(throws: ComponentActivationError.self) {
            try await ComponentActivationReview.preview(client, target: host.target, intent: .object([:]))
        }
        host.version = .number(1)
        let project = host.makeClient(project: UUID())
        await project.refresh()
        #expect(!project.supportsActivation)
        await client.refresh(force: true)
        host.mismatched = true
        let second = try await ComponentActivationReview.preview(client, target: host.target, intent: .object([:]))
        await #expect(throws: ComponentActivationError.self) { try await second.commit(client, journal: journal) }
        #expect(host.calls.filter { $0 == "activate" }.count == 1)
    }
}

extension ComponentActivationClientTests {
    @Test func enabledLegacyCalendarWithMissingDataDoesNotAdvertiseReady() async throws {
        let host = Host()
        let client = host.makeClient()
        await client.refresh()
        let read = JSON.object(["id": .string("list"), "execution": .object([
            "adapter": .string("storage"), "slot": .string("calendar"), "action": .string("list")
        ])])
        let item = host.item.updating("connectors", .object(["calendar": .object(["operations": .array([read])])]))
        let legacy = host.connector.updating("slots", nil)
        #expect(CenterAreaStatus.bindingStatus(legacy, package: item, client: client, pending: []) == .missingStorage)
        #expect(CenterAreaStatus.bindingStatus(legacy.updating("configuredEnabled", .bool(false)),
                                               package: item, client: client, pending: []) == .disabled)
        let empty = legacy.updating("operations", .array([]))
        #expect(CenterAreaStatus.bindingStatus(empty, package: item, client: client, pending: []) == .review)
    }

    #if DEBUG
    @MainActor private final class RepairCatalog {
        var grants: [JSON]
        var datasets = [JSON]()

        init(_ grants: [JSON]) { self.grants = grants }
    }

    @Test func calendarRepairIsDistinctFromRevokedResourcesAcrossAreaAndCenter() async throws {
        let host = Host()
        let read = JSON.object(["id": .string("list"), "execution": .object([
            "adapter": .string("storage"), "slot": .string("calendar"), "action": .string("list")
        ])])
        let definition = JSON.object(["operations": .array([read])])
        let item = host.item.updating("memberAreas", .array([.string(host.area.uuidString)]))
            .updating("connectors", .object(["calendar": definition]))
        let legacy = host.connector.updating("slots", nil)
        let widget = JSON.object([
            "id": .string(UUID().uuidString), "kind": .string("widget"), "entry": .string("agenda"),
            "connector": .string(host.binding.uuidString), "connectorVersion": .number(1),
            "area": .string(host.area.uuidString), "installation": .string(host.installation.uuidString),
            "version": .number(1), "enabled": .bool(true)
        ])
        let catalog = RepairCatalog([legacy, widget])
        let client = ComponentClient(area: host.area) { fields in
            #expect(fields["action"] == .string("catalog"))
            return .object(["workspaceID": .string(host.workspace.uuidString), "revision": .number(1),
                            "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([item]),
                            "bindings": .array(catalog.grants), "datasets": .array(catalog.datasets),
                            "fileTargets": .object([:])])
        }
        await client.refresh()
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let row = ComponentStatusRow(item: item, client: client)
        DesktopLocalization.$shared.withValue(local) {
            local.language = .simplifiedChinese
            #expect(row.summary == "工作区数据未绑定，请修复设置")
            #expect(CenterAreaStatus.resolve(item, client: client).label == row.summary)
            local.language = .english
            #expect(row.summary == "Workspace data not linked. Repair setup.")
            #expect(CenterAreaStatus.resolve(item, client: client).label == row.summary)
        }
        #expect(DashboardWidgetAccess.needsRepair(widget, in: client))
        let revoked = legacy.updating("slots", .object([:]))
        let account = legacy.updating("connection", .string(UUID().uuidString))
        let file = legacy.updating("fileSelections", .object(["source": .object([:])]))
        let cases: [([JSON], CenterAreaStatus)] = [
            ([revoked, widget], .resource), ([account], .account), ([file], .resource),
            ([host.connector, widget], .resource),
            ([legacy, widget, account.updating("id", .string(UUID().uuidString))], .account),
            ([legacy, widget, file.updating("id", .string(UUID().uuidString))], .resource)
        ]
        for (bindings, expected) in cases {
            catalog.grants = bindings
            await client.refresh(force: true)
            #expect(CenterAreaStatus.resolve(item, client: client) == expected)
            #expect(row.summary == expected.label)
        }
        catalog.grants = [host.connector, widget]
        catalog.datasets = [.object(["id": .string(host.dataset.uuidString), "area": .string(host.area.uuidString)])]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(item, client: client) == .available)
        #expect(row.summary == CenterAreaStatus.available.label)
        #expect(!DashboardWidgetAccess.needsRepair(widget, in: client))
    }
    #endif

    @Test func settingsProjectionRequiresOwnerScopeAndNeverClaimsAnotherManager() throws {
        let host = Host()
        let schema = JSON.object(["required": .array([.string("date")]), "properties": .object([
            "date": .object(["type": .string("string"), "format": .string("date")]),
            "private": .object(["type": .string("object")])
        ])])
        let spec = JSON.object(["collections": .array([.object(["id": .string("events"), "schema": schema])])])
        let data = JSON.object(["id": .string(host.dataset.uuidString), "manager": .string(host.installation.uuidString),
                                "area": .string(host.area.uuidString), "revision": .number(3), "definition": spec])
        func candidate(_ row: JSON) -> ComponentActivationData? {
            ComponentActivationData(row, area: host.area, item: host.item, spec: spec, documents: false)
        }
        let managed = try #require(candidate(data))
        #expect(managed.managed)
        #expect(managed.request["fields"] == nil)
        let projection = try #require(candidate(data.updating("manager", .string(UUID().uuidString))))
        #expect(!projection.managed)
        #expect(projection.request["fields"]?.strings("events") == ["date"])
        #expect(candidate(data.updating("area", .string(UUID().uuidString))) == nil)
        #expect(candidate(data.updating("quarantined", .bool(true))) == nil)
        #expect(candidate(data.updating("definition", .object([:]))) == nil)
        #expect(candidate(data.updating("documents", .bool(true))) == nil)
    }

    #if DEBUG
    @Test func disabledSourceNeedsAHostReviewedSelectionBeforeRequestingNewAccess() async throws {
        let host = Host()
        let item = host.item.updating("memberAreas", .array([.string(host.area.uuidString)]))
        let disabled = host.connector.updating("enabled", .bool(false))
        let catalog = RepairCatalog([disabled])
        let client = ComponentClient(area: host.area) { fields in
            #expect(fields["action"] == .string("catalog"))
            return .object(["workspaceID": .string(host.workspace.uuidString), "revision": .number(1),
                            "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([item]),
                            "activationVersion": .number(1), "featureSwitchVersion": .number(1),
                            "bindings": .array(catalog.grants)])
        }
        let workspace = Workspace(preview: true)
        await client.refresh()
        let row = disabled.updating("binding", disabled["id"]).updating("selected", .array([.string("read")]))
        func source(_ row: JSON) -> ComponentActivationSource? {
            ComponentActivationSource(workspace: workspace, client: client, item: item, row: row)
        }
        #expect(source(row) == nil)
        let restoring = row.updating("restoring", .bool(true))
        #expect(source(restoring.updating("selected", .array([]))) == nil)
        #expect(source(restoring.updating("version", .number(0))) == nil)
        let draft = try #require(source(restoring)?.draft.value)
        #expect(draft.flag("enabled") && draft.strings("operations") == ["read"])
        #expect(client.bindings == [disabled])
        catalog.grants = [disabled.updating("eligible", .bool(true))]
        await client.refresh(force: true)
        #expect(source(restoring) == nil)
    }

    #endif

    @Test func sourcePreviewsProjectOnlyExplicitSelectionsAndPreserveOtherChoices() throws {
        let host = Host()
        let binding = host.connector.updating("projects", .array([])).updating("appleTicket", .string("synthetic"))
            .updating("path", .string("private")).updating("eligible", .bool(false))
            .updating("configuration", .object(["name": .string("private")]))
        let initial = JSON.object(["operations": .object(["old": .array([])])])
        let intent = try ComponentActivationSource.selection(binding, in: initial)
        let source = try #require(intent["sources"]?["calendar"])
        #expect(intent["operations"]?["old"] == .array([]))
        #expect(intent["operations"]?["calendar"] == .array([.string("list")]))
        #expect(AppleSourceScope.project(source) == AppleSourceScope.project(binding))
        for key in ["path","configuration","slots","dataset","name","credential"] { #expect(source[key] == nil) }
        for invalid in [binding.updating("eligible", .bool(true)), binding.updating("appleCloud", .bool(true)),
                        binding.updating("enabled", .bool(false)), binding.updating("projects", .array([.string("other")]))] {
            #expect(throws: ComponentActivationError.self) { try ComponentActivationSource.selection(invalid, in: initial) }
        }
    }

    @Test func reviewCopyUsesAppLanguageAndSeparatesEntryKinds() throws {
        let suite = "AidesActivationCopy." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: store)
        DesktopLocalization.$shared.withValue(localization) {
            let entry = JSON.object(["id": .string("same"), "name": .string("Agenda")])
            let item = JSON.object(["manifest": .object(["skills": .array([entry]), "widgets": .array([entry])])])
            let row = JSON.object(["kind": .string("widget"), "entry": .string("same")])
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let skill = row.updating("kind", .string("skill"))
                #expect(skill.activationKey != row.activationKey)
                #expect(ComponentActivationCopy.title(row, item: item) != ComponentActivationCopy.title(skill, item: item))
                let restricted = row.updating("options", .array([
                    entry.updating("selected", .bool(true)).updating("available", .bool(false)),
                    entry.updating("selected", .bool(true)).updating("available", .bool(true)).updating("name", .string("Read"))
                ]))
                let unavailable = ComponentActivationCopy.unavailable(restricted, item: item)
                #expect(unavailable.hasSuffix("\nAgenda") && !unavailable.contains(" · ") && !unavailable.contains("Read"))
                let reason = ComponentActivationCopy.reason("directory")
                #expect(reason.contains(language == .english ? "working folder" : "工作目录"))
            }
        }
    }
}
