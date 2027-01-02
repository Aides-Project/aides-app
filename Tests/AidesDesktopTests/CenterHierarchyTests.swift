import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CenterHierarchyTests {
    private typealias JSON = ComponentJSON

    @Test func groupingDoesNotOmitDistinctRecipientsOrUnknownTargets() {
        let operation = JSON.object([
            "effects": .array([.string("outbound"), .string("delete")]),
            "destination": .string("https://one.test"),
            "program": .string("local-program"),
            "resources": .array([.string("file")]),
            "connection": .string("account")
        ])
        let records = [operation, operation, operation.updating("destination", .string("https://two.test")),
                       operation.updating("destination", nil)]
        let rows = CenterDeclarationFacts(records).rows
        #expect(rows.map(\.id) == ["effects", "destination", "program", "resources", "connection"])
        let destinations = rows.first { $0.id == "destination" }?.value ?? ""
        #expect(destinations.components(separatedBy: "one.test").count == 2)
        #expect(destinations.contains("two.test"))
        #expect(destinations.contains(ccText("Check before sending.", "请在发送前核对。")))
        #expect(CenterDeclarationFacts(records, detailed: true).rows.last?.value == "account")
        #expect(!rows.contains { $0.value.contains(" · ") })
        #expect(CenterDeclarationFacts([]).rows.isEmpty)
    }

    @Test func permissionChangesRetainAllTargetsWithoutRepeatingDescriptions() throws {
        let operations: [JSON] = ["one", "two"].map { id in
            .object(["id": .string(id), "effects": .array([.string("read")]), "execution": .object([
                "adapter": .string("http"), "url": .string("https://old.test/private")
            ])])
        }
        let caps: [JSON] = operations.map { op in
            .object(["operation": .string(op.fieldID), "connector": .string("data"),
                     "adapter": .string("http"), "destination": .string("https://new.test"),
                     "effects": .array([.string("outbound")])])
        }
        let package = JSON.object(["connectors": .object(["data": .object(["operations": .array(operations)])])])
        let entry = JSON.object(["capabilities": .array(caps)])
        let change = try #require(CenterUpdateImpact.comparison(package: package, entry: entry))
        #expect(change.visible.count == 1 && change.details.count == 2)
        #expect(change.visible.allSatisfy { $0.contains("old.test") && $0.contains("new.test") })
        #expect(!(change.visible + change.details).contains { $0.contains("private") || $0.contains(" · ") })
        #expect(CenterUpdateImpact.comparison(package: package.updating("invalid", .bool(true)), entry: entry) == nil)
    }

    @Test func lastCheckTimeIsSeparateFromStatusAndFailure() {
        let summary = CenterCheckSummary(installations: [.object([:])], rows: [], pending: 0, supported: true,
                                         checkedAt: Date(), failure: "test failure", checking: false)
        #expect(summary.detail == "test failure")
        #expect(summary.timeLabel != nil)
        let checking = CenterCheckSummary(installations: [.object([:])], rows: [], pending: 0, supported: true,
                                          checkedAt: Date(), failure: nil, checking: true)
        #expect(checking.timeLabel == nil)
    }
}

@MainActor private final class CenterHierarchyHost {
    let device = UUID(), workspace = UUID(), area = UUID(), installation = UUID(), binding = UUID()
    var installed = true
    var pending = [ComponentJSON]()
    var rejectPending = false
    var pendingSupported = true
    var paused = false
    var alwaysOn = false
    var ungrantedPage = false
    var catalogEntry: ComponentJSON {
        .object(["id": .string("example"), "name": .string("Example"), "version": .string("1.1.0"),
                 "ownerID": .number(368857922), "repositoryID": .number(1234),
                 "repository": .string("Aides-Project/comp-example")])
    }
    let generation = UUID()
    var package: ComponentJSON {
        var manifest = catalogEntry.updating("version", .string("1.0.0"))
        if ungrantedPage { manifest = manifest.updating("views", .array([.object(["id": .string("unconfigured")])])) }
        return catalogEntry.updating("id", .string(installation.uuidString))
            .updating("manifest", manifest)
            .updating("pausedComponentAreas", .array(paused ? [.string(area.uuidString)] : []))
            .updating("memberAreas", .array([.string(area.uuidString)]))
            .updating("generation", .string(generation.uuidString))
            .updating("official", .bool(true)).updating("source", .string("github"))
    }

    func client(scoped: Bool = false, project: UUID? = nil) -> ComponentClient {
        ComponentClient(area: scoped ? area : nil, project: project) { [self] payload in
            var fields: ComponentClient.Payload = [
                "workspaceID": .string(workspace.uuidString), "revision": .number(installed ? 1 : 2)
            ]
            switch payload["action"]?.stringValue {
            case "catalog":
                fields[alwaysOn ? "componentsAlwaysOn" : "componentPause"] = .number(1)
                fields["installations"] = .array(installed ? [package] : [])
                fields["memberships"] = .bool(true)
                fields["areaEnabled"] = .bool(true)
                fields["bindings"] = .array([.object([
                    "id": .string(binding.uuidString), "installation": .string(installation.uuidString),
                    "area": .string(area.uuidString), "version": .number(4), "enabled": .bool(true),
                    "kind": .string("skill"), "entry": .string("example")
                ])])
            case "index":
                fields["entries"] = .array([catalogEntry])
                fields["deviceID"] = .string(device.uuidString)
                fields["cached"] = .bool(false)
                fields["catalogRevision"] = .number(2)
            case "componentPending":
                try #require(payload["workspaceID"] == .string(workspace.uuidString))
                try #require(payload["area"] == .string(area.uuidString))
                try #require(payload["project"] == project.map { .string($0.uuidString) })
                if rejectPending { throw URLError(.timedOut) }
                if !pendingSupported { throw ServerError.invalidResponse }
                return .object(["items": .array(pending)])
            default:
                Issue.record("Unexpected request")
                throw ServerError.invalidResponse
            }
            return .object(fields)
        }
    }
}

@MainActor struct CenterHierarchyFlowTests {
    @Test func removedInstallationRestoresSearchAndDoesNotResurrectInForwardHistory() async throws {
        let host = CenterHierarchyHost(), workspace = Workspace(preview: true)
        workspace.deviceID = host.device
        let model = CenterModel(workspace: workspace, client: host.client())
        await model.load()
        model.search("Example")
        model.offset = 120
        model.focus = "row"
        let item = try #require(model.results.first)
        let header = CenterHeader(item: item)
        #expect(header.versionLabels.count == 2)
        #expect(header.versionLabels.first?.contains("1.0.0") == true)
        #expect(header.versionLabels.last?.contains("1.1.0") == true)
        #expect(header.action == item.managementTitle)
        model.open(item, tab: .manage)
        #expect(model.current?.id == item.id)
        host.installed = false
        await model.load()
        #expect(model.current == nil && model.searchText == "Example")
        #expect(model.offset == 120 && model.focus == "row")
        #expect(model.results.first?.installation == nil)
        model.back()
        #expect(model.page == .discover)
        model.forward()
        #expect(model.page == .search("Example") && !model.canForward)
    }

    @Test func aWorkingSkillDoesNotClaimAnUnboundPageOrOverrideAPause() async {
        let host = CenterHierarchyHost(), client = host.client(scoped: true)
        host.ungrantedPage = true
        await client.refresh()
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: []) == .partial)
        host.paused = true
        await client.refresh(force: true)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: []) == .legacyRestriction)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: nil) == .legacyRestriction)
        #expect(CenterAreaStatus.legacyRestriction.label == ComponentClient.hostUpdateHint)
        host.paused = false
        host.alwaysOn = true
        await client.refresh(force: true)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: []) == .partial)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: nil) == .unknown)
    }

    @Test func activeModelWorkDoesNotRequestReviewAndForeignRowsFailClosed() async throws {
        let host = CenterHierarchyHost(), client = host.client(scoped: true)
        await client.refresh()
        let running = ComponentJSON.object([
            "area": .string(host.area.uuidString), "binding": .string(host.binding.uuidString),
            "status": .string("unknown"), "modelRunning": .bool(true), "version": .number(4)
        ])
        host.pending = [running]
        let progress = try await CenterAreaStatus.pending(client)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: progress) == .available)
        host.pending = [running.updating("modelRunning", .bool(false))]
        let uncertain = try await CenterAreaStatus.pending(client)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: uncertain) == .review)
        let project = UUID()
        host.pending = [running.updating("project", .string(project.uuidString))]
        let mismatch = try? await CenterAreaStatus.pending(client)
        #expect(mismatch == nil)
        let scoped = host.client(scoped: true, project: project)
        await scoped.refresh()
        let matched = try await CenterAreaStatus.pending(scoped)
        #expect(matched == host.pending)
        for invalid in [running, running.updating("project", .string(UUID().uuidString))] {
            host.pending = [invalid]
            let wrongProject = try? await CenterAreaStatus.pending(scoped)
            #expect(wrongProject == nil)
        }
        for invalid in [running.updating("modelRunning", nil), running.updating("status", .string("waiting")),
                        running.updating("area", .string(UUID().uuidString))] {
            host.pending = [invalid]
            let malformed = try? await CenterAreaStatus.pending(client)
            #expect(malformed == nil)
        }
    }

    @Test func unavailableStatusIsDifferentFromVerifiedNoPendingApproval() async throws {
        let host = CenterHierarchyHost(), client = host.client(scoped: true)
        await client.refresh()
        let read = try await CenterAreaStatus.pending(client)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: read) == .available)
        host.rejectPending = true
        let missing = try? await CenterAreaStatus.pending(client)
        #expect(missing == nil)
        #expect(CenterAreaStatus.verified(host.package, client: client, pending: missing) == .unknown)
        host.pendingSupported = false
        host.rejectPending = false
        await client.refresh(force: true)
        let unsupported = try? await CenterAreaStatus.pending(client)
        #expect(unsupported == nil)
        let disabled = try #require(client.bindings.first).updating("configuredEnabled", .bool(false))
        #expect(CenterAreaStatus.bindingStatus(disabled, package: host.package, client: client, pending: nil) == .disabled)
    }
}
