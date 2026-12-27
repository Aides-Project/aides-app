import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class UninstallHost {
    let workspace = Workspace(preview: true)
    let member = Area(name: "Room A", icon: .book, sortOrder: 0)
    let manager = Area(name: "Archive B", icon: .book, sortOrder: 1)
    let id = UUID(), device = UUID(), installation = UUID()
    var generation = UUID()
    var revision = 7
    var installed = true
    var loseReceipt = false
    var reject = false
    var writes: [ComponentClient.Payload] = []

    var package: ComponentJSON {
        .object([
            "id": .string(installation.uuidString), "generation": .string(generation.uuidString),
            "manifest": .object(["id": .string("example"), "name": .string("Example"), "version": .string("4.2.1")]),
            "memberAreas": .array([.string(member.id.uuidString)]),
            "areas": .array([.string(manager.id.uuidString), .string(member.id.uuidString)]),
            "bindingCount": .number(3), "source": .string("local")
        ])
    }

    func open() async -> CenterModel {
        workspace.deviceID = device
        workspace.state.areas = [member, manager]
        workspace.error = nil
        #if DEBUG
        workspace.previewConnection(.init(mode: .remote("https://studio.example.test")))
        #endif
        let client = ComponentClient(area: nil) { [self] request in
            var reply: ComponentClient.Payload = ["workspaceID": .string(id.uuidString), "revision": .number(Double(revision))]
            switch request["action"]?.stringValue {
            case "catalog":
                reply["installations"] = .array(installed ? [package] : [])
                reply["memberships"] = .bool(true)
                reply["connections"] = .array([.object(["installation": .string(installation.uuidString),
                                                        "name": .string("private-account")])])
            case "updates": reply["updates"] = .array([])
            case "index":
                reply["deviceID"] = .string(device.uuidString)
                reply["catalogRevision"] = .number(1)
                reply["entries"] = .array([])
                reply["cached"] = .bool(false)
            case "uninstall":
                writes.append(request)
                try #require(request["area"] == nil && request["installation"] == package["id"])
                try #require(request["revision"]?.intValue == revision)
                if reject { throw ServerError.invalidResponse }
                installed = false
                revision += 1
                if loseReceipt { throw URLError(.networkConnectionLost) }
            default: Issue.record("Unexpected request")
            }
            return .object(reply)
        }
        let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
        model.start(on: .installed)
        await model.load()
        return model
    }
}

@MainActor
struct CenterUninstallTests {
    @Test func listAndManagementUseTheSameReviewAndNeverRemoveAnArea() async throws {
        let host = UninstallHost(), model = await host.open()
        let item = try #require(model.installed.first)
        let list = try #require(CenterUninstallReview(item, from: .installed, in: model))
        #expect(list.summary.contains("Room A") && list.summary.contains("Archive B"))
        #expect(list.summary.contains(model.hostName) && list.summary.contains("4.2.1"))
        #expect(!list.summary.contains("private-account") && !list.summary.contains("studio.example.test"))
        #expect(!list.summary.contains(" · "))
        #expect(CenterUninstallReview(item, from: .manage, in: model) == nil)
        model.search("example")
        model.open(item, tab: .manage)
        let manage = try #require(CenterUninstallReview(item, from: .manage, in: model))
        #expect(manage.summary == list.summary)
        await list.confirm(in: model)
        #expect(host.writes.isEmpty)
        await manage.confirm(in: model)
        #expect(host.writes.count == 1 && model.installed.isEmpty)
        #expect(model.current == nil && model.searchText == "example")
        #expect(model.workspace.error == nil)
    }

    @Test func lostReceiptReconcilesWithoutASecondUninstall() async throws {
        let host = UninstallHost(), model = await host.open()
        host.loseReceipt = true
        let item = try #require(model.installed.first)
        let list = try #require(CenterUninstallReview(item, from: .installed, in: model))
        await list.confirm(in: model)
        await list.confirm(in: model)
        #expect(model.page == .installed && model.installed.isEmpty)
        #expect(host.writes.count == 1 && model.workspace.error != nil)
    }

    @Test func staleOrRejectedReviewsNeverChangeTheTarget() async throws {
        let host = UninstallHost(), model = await host.open()
        let item = try #require(model.installed.first)
        let list = try #require(CenterUninstallReview(item, from: .installed, in: model))
        model.workspace.deviceID = UUID()
        await list.confirm(in: model)
        model.workspace.deviceID = host.device
        host.generation = UUID()
        await model.client.refresh(force: true)
        await list.confirm(in: model)
        #expect(host.writes.isEmpty)
        let current = try #require(model.installed.first)
        let changed = try #require(CenterUninstallReview(current, from: .installed, in: model))
        host.revision += 1
        await model.client.refresh(force: true)
        await changed.confirm(in: model)
        #expect(host.writes.isEmpty)
        host.reject = true
        let rejected = try #require(CenterUninstallReview(current, from: .installed, in: model))
        await rejected.confirm(in: model)
        #expect(host.writes.count == 1 && model.workspace.error != nil)
        #expect(model.installed.count == 1 && model.installed.first?.id == item.id)
    }

    @Test func nextStepRequiresUsableMembershipAndKeepsManagementWhenAnUpdateExists() {
        let package = UninstallHost().package
        func item(_ installed: ComponentJSON?, _ status: String) -> CenterItem {
            CenterItem(entry: package["manifest"], installation: installed, copy: nil,
                       update: nil, status: status, memberNames: [])
        }
        let pending = package.updating("memberAreas", .array([]))
        #expect(item(nil, "installable").actionTitle == ccText("Download and Install", "下载并安装"))
        #expect(item(nil, "offline").actionTitle == ccText("Details", "详情"))
        #expect(item(pending, "installed").actionTitle == ccText("Enable in Area", "在领域中启用"))
        for blocked in [pending.updating("invalid", .bool(true)), pending.updating("incompatible", .bool(true)),
                        pending.updating("memberAreas", nil), pending.updating("generation", nil)] {
            #expect(item(blocked, "installed").managementTitle == ccText("Manage", "管理"))
        }
        let update = item(package, "available")
        #expect(update.actionTitle == ccText("Review update", "复核更新"))
        #expect(update.managementTitle == ccText("Manage", "管理"))
    }
}
