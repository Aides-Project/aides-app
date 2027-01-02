import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class CenterAreaHost {
    let workspace = UUID()
    let area = UUID()
    let installation = UUID()
    let binding = UUID()
    let device = UUID()
    var generation = UUID()
    var revision = 3
    var enabled = true
    var joined = true
    var legacy = false
    var grants: [ComponentJSON] = []
    var fileTargets: ComponentJSON?
    var pending: [ComponentJSON] = []
    var requests: [String] = []
    var digest = "frozen"
    var policy = "manual"
    var removed = false
    var dropResponse = false
    var writes: [String] = []

    var session: ComponentUpdateHost {
        .init(workspace: workspace, device: device, address: "synthetic", reset: 4)
    }

    var package: ComponentJSON {
        .object(["id": .string(installation.uuidString), "generation": .string(generation.uuidString),
                 "digest": .string(digest), "manifest": .object(["id": .string("sample"), "version": .string("1.0.0")]),
                 "official": .bool(true), "source": .string("github"), "updatePolicy": .string(policy),
                 "areas": .array([.string(area.uuidString)]),
                 "memberAreas": .array(joined ? [.string(area.uuidString)] : [])])
    }

    var grant: ComponentJSON {
        .object(["id": .string(binding.uuidString), "version": .number(2), "area": .string(area.uuidString),
                 "kind": .string("connector"), "entry": .string("lookup"), "enabled": .bool(true),
                 "installation": .string(installation.uuidString), "operations": .array([.string("read")])])
    }

    func client(scoped: Bool = true) -> ComponentClient {
        ComponentClient(area: scoped ? area : nil) { [self] request in
            let action = request["action"]?.stringValue ?? ""
            requests.append(action)
            if scoped { #expect(request["area"] == .string(area.uuidString)) }
            else { #expect(request["area"] == nil) }
            if ["join", "leave", "policy", "uninstall"].contains(action) {
                try #require(request["revision"]?.intValue == revision)
                try #require(request["installation"] == package["id"])
                if scoped {
                    try #require(request["generation"] == package["generation"])
                    try #require(request["workspaceID"] == .string(workspace.uuidString))
                    try #require(action == "join" || action == "leave")
                    joined = action == "join"
                } else if action == "policy" {
                    policy = try #require(request["updatePolicy"]?.stringValue)
                } else {
                    try #require(action == "uninstall")
                    removed = true
                }
                writes.append(action)
                revision += 1
                if dropResponse { throw URLError(.networkConnectionLost) }
                return .object([:])
            }
            if action == "componentPending" {
                try #require(request["workspaceID"] == .string(workspace.uuidString))
                try #require(Set(request.keys) == ["action", "area", "workspaceID"])
                return .object(["items": .array(pending)])
            }
            #expect(action == "catalog")
            return ComponentJSON.object(["workspaceID": .string(workspace.uuidString), "memberships": .bool(!legacy),
                            "areaEnabled": .bool(enabled), "revision": .number(Double(revision)),
                            "bindings": .array(grants), "installations": .array(removed ? [] : [package])])
                .updating("fileTargets", fileTargets)
        }
    }
}

@MainActor
struct CenterManageTests {
    @Test func confirmedWritesRequireTheOriginalTargetAndDoNotReplayLostReceipts() async throws {
        let host = CenterAreaHost()
        host.enabled = false
        host.joined = false
        let inventory = host.client(scoped: false), area = host.client()
        func refresh() async throws -> CenterManagementScope {
            await inventory.refresh(force: true)
            await area.refresh(force: true)
            return try #require(CenterManagementScope(host.package, host: host.session, client: inventory))
        }
        let add = try await refresh()
        await #expect(throws: (any Error).self) {
            try await add.setMembership(true, area: UUID(), host: host.session, inventory: inventory, scoped: area)
        }
        await #expect(throws: (any Error).self) {
            _ = try await add.perform(.uninstall, host: nil, inventory: inventory)
        }
        #expect(host.writes.isEmpty)
        try await add.setMembership(true, area: host.area, host: host.session, inventory: inventory, scoped: area)
        #expect(host.joined && !host.enabled && host.grants.isEmpty)
        let leave = try await refresh()
        await #expect(throws: (any Error).self) {
            _ = try await add.perform(.uninstall, host: host.session, inventory: inventory)
        }
        host.dropResponse = true
        await #expect(throws: (any Error).self) {
            try await leave.setMembership(false, area: host.area, host: host.session, inventory: inventory, scoped: area)
        }
        #expect(!host.joined && !host.enabled && !host.removed)
        host.dropResponse = false
        let update = try await refresh()
        _ = try await update.perform(.policy("notify"), host: host.session, inventory: inventory)
        #expect(host.policy == "notify")
        let uninstall = try await refresh()
        _ = try await uninstall.perform(.uninstall, host: host.session, inventory: inventory)
        #expect(inventory.installations.isEmpty)
        await #expect(throws: (any Error).self) {
            _ = try await uninstall.perform(.uninstall, host: host.session, inventory: inventory)
        }
        #expect(host.writes == ["join", "leave", "policy", "uninstall"])
    }

    @Test func membershipIsNotOwnershipOrAccess() async {
        let host = CenterAreaHost(), client = host.client()
        host.joined = false
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .notAdded)
        host.joined = true
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .unconfigured)
        host.enabled = false
        host.grants = [host.grant]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .legacyRestriction)
        host.legacy = true
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .unknown)
        #expect(Set(host.requests) == ["catalog"])
    }

    @Test func grantsAndApprovalsUseExactAreaAndBindingVersion() async throws {
        let host = CenterAreaHost(), client = host.client()
        host.grants = [host.grant]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .available)
        let receipt: ComponentJSON = .object(["binding": .string(host.binding.uuidString), "version": .number(2),
                                              "area": .string(host.area.uuidString), "status": .string("waiting"),
                                              "expires": .number(Date.now.timeIntervalSince1970.rounded() + 300),
                                              "summary": .string("private"), "review": .string("private")])
        host.pending = [receipt]
        let pending = try await CenterAreaStatus.pending(client)
        #expect(pending.count == 1 && pending[0]["summary"] == nil && pending[0]["review"] == nil)
        #expect(CenterAreaStatus.resolve(host.package, client: client, pending: pending) == .pending)
        for other in [receipt.updating("area", .string(UUID().uuidString)), receipt.updating("version", .number(1)),
                      receipt.updating("status", .string("unknown")), receipt.updating("expires", .number(1))] {
            #expect(CenterAreaStatus.resolve(host.package, client: client, pending: [other]) != .pending)
        }
        #expect(host.requests == ["catalog", "componentPending"])
    }

    @Test func staleSessionsOrPackagesCannotAct() async throws {
        let host = CenterAreaHost(), client = host.client()
        let package = host.package
        await client.refresh(force: true)
        let scope = try #require(CenterManagementScope(package, host: host.session, client: client))
        #expect(scope.matches(host: host.session, client: client))
        #expect(!scope.matches(host: nil, client: client))
        #expect(!scope.matches(host: .init(workspace: host.workspace, device: UUID(), address: "synthetic", reset: 4),
                               client: client))
        #expect(!scope.matches(host: .init(workspace: host.workspace, device: host.device, address: "synthetic", reset: 5),
                               client: client))
        let foreign = ComponentUpdateHost(workspace: UUID(), device: host.device, address: "synthetic", reset: 4)
        #expect(CenterManagementScope(package, host: foreign, client: client) == nil)
        host.revision += 1
        await client.refresh(force: true)
        #expect(!scope.matches(host: host.session, client: client))
        host.revision -= 1
        host.digest = "replaced"
        await client.refresh(force: true)
        #expect(!scope.matches(host: host.session, client: client))
        host.digest = "frozen"
        host.generation = UUID()
        await client.refresh(force: true)
        #expect(!scope.matches(host: host.session, client: client))
        #expect(CenterAreaStatus.resolve(package, client: client) == .unknown)
    }

    @Test func stalePagesMissingSourcesAndDisabledGrantsDoNotClaimReadiness() async {
        let host = CenterAreaHost(), client = host.client()
        let page = host.grant.updating("id", .string(UUID().uuidString)).updating("kind", .string("view"))
            .updating("connector", .string(host.binding.uuidString)).updating("connectorVersion", .number(1))
        host.grants = [host.grant, page]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .review)
        host.grants = [host.grant.updating("connection", .string(UUID().uuidString))]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .account)
        host.grants = [host.grant.updating("dataset", .string(UUID().uuidString))]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .resource)
        host.grants = [host.grant.updating("configuredEnabled", .bool(false)).updating("enabled", .bool(false))]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .disabled)
    }

    @Test func actualAccessDoesNotExposeSelectorsOrSecrets() async {
        let host = CenterAreaHost(), client = host.client()
        let grant = host.grant.updating("resources", .array([.string("/private/synthetic")]))
            .updating("configuration", .object(["secret": .string("SECRET")]))
            .updating("directoryName", .string("/private/synthetic"))
            .updating("directoryTarget", .string(host.device.uuidString))
        host.grants = [grant]
        await client.refresh(force: true)
        let workspace = Workspace(preview: true)
        let label = CenterGrant.details(grant, package: host.package, client: client, workspace: workspace)
        #expect(label.contains("read"))
        #expect(!label.contains("/private") && !label.contains("SECRET") && !label.contains(host.device.uuidString))
        client.invalidate()
        #expect(CenterGrant.details(grant, package: host.package, client: client, workspace: workspace).isEmpty)
    }

    @Test func fileTargetIsReportedOnlyByTheAreaProjection() async {
        let host = CenterAreaHost(), client = host.client()
        let grant = host.grant.updating("fileSelections", .object(["source": .object([
            "name": .string("private-filename"), "actions": .array([.string("read")])])]))
        host.grants = [grant]
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .unknown)
        host.fileTargets = .object([:])
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .resource)
        host.fileTargets = .object([host.binding.uuidString: .object(["source": .string(host.device.uuidString)])])
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(host.package, client: client) == .available)
        let workspace = Workspace(preview: true)
        workspace.deviceID = host.device
        let detail = CenterGrant.details(grant, package: host.package, client: client, workspace: workspace)
        #expect(detail.contains(L10n.text("This Mac")))
        #expect(!detail.contains("private-filename") && !detail.contains(host.device.uuidString))
    }
}
