import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class RemovalFixture {
    let workspace = UUID()
    let area = Area(name: "Design", icon: .book, sortOrder: 0)
    let other = UUID()
    let device = UUID()
    let installation = UUID().uuidString
    var generation = UUID().uuidString
    let binding = UUID().uuidString
    var joined = true
    var revision = 9
    var lostReply = false
    var name = "Fixture inbox"
    var membershipProjection: ComponentJSON?
    var lingeringGrant = false
    var writes = [ComponentClient.Payload]()

    var host: ComponentUpdateHost {
        ComponentUpdateHost(workspace: workspace, device: device, address: "fixture", reset: 3)
    }

    func directory(project: UUID? = nil) async -> ComponentClient {
        let client = ComponentClient(area: area.id, project: project) { [self] payload in
            if payload["action"] == .string("catalog") {
                let areas = joined ? [area.id, other] : [other]
                let item: ComponentJSON = .object([
                    "id": .string(installation), "generation": .string(generation),
                    "manifest": .object(["name": .string("Mail")]), "invalid": .bool(true),
                    "memberAreas": membershipProjection ?? .array(areas.map { .string($0.uuidString) }),
                    "connectors": .object(["mail": .object(["operations": .array([
                        .object(["id": .string("read"), "name": .string("Read messages")]),
                        .object(["id": .string("send"), "name": .string("Send messages")])
                    ])])])
                ])
                let grant: ComponentJSON = .object(["id": .string(binding), "installation": .string(installation),
                                                    "area": .string(area.id.uuidString), "entry": .string("mail"),
                                                    "name": .string(name), "operations": .array([.string("read")])])
                return .object([
                    "revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                    "memberships": .bool(true), "areaEnabled": .bool(false), "installations": .array([item]),
                    "bindings": .array(joined || lingeringGrant ? [grant] : []),
                    "rules": .array([.object(["binding": .string(binding), "name": .string("Morning digest")]),
                                     .object(["binding": .string("other"), "name": .string("Other rule")])])
                ])
            }
            writes.append(payload)
            guard payload["action"] == .string("leave"), payload["area"] == .string(area.id.uuidString),
                  payload["workspaceID"] == .string(workspace.uuidString), payload["installation"] == .string(installation),
                  payload["generation"] == .string(generation), payload["revision"] == .number(Double(revision)) else {
                throw ServerError.invalidResponse
            }
            revision += 1
            joined = false
            if lostReply { throw ServerError.invalidResponse }
            return .object([:])
        }
        await client.refresh()
        return client
    }

    func review(_ client: ComponentClient) throws -> AreaComponentRemoval {
        let item = try #require(client.members.first)
        return try #require(AreaComponentRemoval(client: client, area: area, item: item, host: host, hostName: "Test Mac"))
    }
}

@MainActor struct AreaComponentRemovalTests {
    #if DEBUG
    @Test func summarySeparatesSavedSettingsFromEffectiveAccessInBothLanguages() async throws {
        let f = RemovalFixture()
        let item: ComponentJSON = .object([
            "id": .string(f.installation), "manifest": .object(["name": .string("Calendar")]),
            "memberAreas": .array([.string(f.area.id.uuidString)])
        ])
        func setting(_ kind: String, _ name: String, _ configured: Bool?, _ effective: Bool?) -> ComponentJSON {
            var fields: ComponentClient.Payload = [
                "id": .string(UUID().uuidString), "kind": .string(kind), "name": .string(name),
                "entry": .string("calendar"), "area": .string(f.area.id.uuidString), "installation": .string(f.installation)
            ]
            if let configured { fields["configuredEnabled"] = .bool(configured) }
            if let effective { fields["enabled"] = .bool(effective) }
            return .object(fields)
        }
        let entries = [
            setting("connector", "Calendar", true, true).updating("connection", .string(UUID().uuidString)),
            setting("view", "Calendar", false, false),
            setting("widget", "Events", true, false).updating("widgetLayout", .object([
                "name": .string("Upcoming events"), "hidden": .bool(true)
            ])),
            setting("skill", "Agenda", nil, nil),
            setting("widget", "Unrelated", true, true).updating("area", .string(f.other.uuidString)),
            setting("view", "Another Area", true, true).updating("area", .string(f.other.uuidString)),
            setting("view", "Other install", false, false).updating("installation", .string(UUID().uuidString))
        ]
        let client = ComponentClient(area: f.area.id) { payload in
            guard payload["action"] == .string("catalog") else { throw ServerError.invalidResponse }
            return .object(["workspaceID": .string(f.workspace.uuidString), "revision": .number(9),
                            "memberships": .bool(true), "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1),
                            "installations": .array([item]), "bindings": .array(entries)])
        }
        await client.refresh()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: defaults)
        try DesktopLocalization.$shared.withValue(local) {
            local.language = .english
            let english = try f.review(client).summary
            #expect(english.contains("Saved settings to remove (4)"))
            #expect(!english.contains("Access to remove"))
            #expect(english.contains("Page: Calendar (already disabled)"))
            #expect(english.contains("Widget: Upcoming events (inactive)"))
            #expect(english.contains("Dashboard widgets and saved layouts to remove: 1"))
            #expect(english.contains("Account sign-ins are kept."))
            #expect(english.contains("saved datasets"))
            #expect(!english.contains("Unrelated") && !english.contains("paused"))
            #expect(english.contains("Skill: Agenda (status unknown)"))
            #expect(!english.contains("Another Area") && !english.contains("Other install"))
            #expect(!english.contains("mail drafts"))
            local.language = .simplifiedChinese
            let chinese = try f.review(client).summary
            #expect(chinese.contains("将移除 4 项已保存的配置"))
            #expect(!chinese.contains("4 项访问权限"))
            #expect(chinese.contains("页面：Calendar（已停用）"))
            #expect(chinese.contains("小组件：Upcoming events（当前未生效）"))
            #expect(chinese.contains("1 项小组件及其仪表板布局"))
            #expect(chinese.contains("账户登录状态保留"))
            #expect(chinese.contains("已保存的数据集"))
            #expect(!chinese.contains("Unrelated") && !chinese.contains("暂停"))
            #expect(chinese.contains("技能：Agenda（状态未核实）"))
            #expect(!chinese.contains("邮件草稿"))
        }
    }

    @Test func restrictedLegacyMailStillWarnsAboutDraftsWithoutCountingActiveGrants() async throws {
        let f = RemovalFixture()
        let client = ComponentClient(area: f.area.id) { _ in
            let entry: ComponentJSON = .object(["kind": .string("connector"), "entry": .string("smtp"),
                "configuredEnabled": .bool(true), "enabled": .bool(false), "name": .string("Outbox"),
                "area": .string(f.area.id.uuidString), "installation": .string(f.installation)])
            let package: ComponentJSON = .object(["id": .string(f.installation),
                "memberAreas": .array([.string(f.area.id.uuidString)])])
            return .object(["workspaceID": .string(f.workspace.uuidString), "revision": .number(9),
                            "memberships": .bool(true), "areaEnabled": .bool(false),
                            "installations": .array([package]), "bindings": .array([entry])])
        }
        await client.refresh()
        let summary = try f.review(client).summary
        #expect(summary.contains(ccText("Outbox (inactive)", "Outbox（当前未生效）")))
        #expect(!summary.contains(ccText("(paused)", "（已暂停）")))
        #expect(!summary.contains(ccText("Dashboard widgets", "仪表板")))
        #expect(summary.contains(ccText("local mail drafts", "本地邮件草稿")))
    }
    #endif

    @Test func restrictedBrokenMemberOnlyLeavesSelectedAreaAfterConfirmation() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        #expect(request.summary.contains("Design"))
        #expect(request.summary.contains("Mail"))
        #expect(request.summary.contains("Test Mac"))
        #expect(request.summary.contains("Fixture inbox"))
        #expect(request.summary.contains("Read messages"))
        #expect(!request.summary.contains("Send messages"))
        #expect(request.summary.contains("Morning digest"))
        #expect(!request.summary.contains("Other rule"))
        #expect(AreaComponentRemoval.label(area: f.area.name).contains("Design"))
        #expect(!request.summary.contains("·"))
        #expect(f.writes.isEmpty)
        try await request.perform(client: client, area: f.area, host: f.host)
        #expect(client.members.isEmpty)
        #expect(client.installations.first?.strings("memberAreas") == [f.other.uuidString])
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.count == 1)
    }

    @Test func projectOtherLeaseRenamedAreaAndReplacementNeverReceiveLeave() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        let project = await f.directory(project: UUID())
        #expect(AreaComponentRemoval(client: project, area: f.area, item: request.item, host: f.host, hostName: nil) == nil)
        var renamed = f.area
        renamed.name = "Different"
        let changed = ComponentUpdateHost(workspace: f.workspace, device: f.device, address: "fixture", reset: 3, connection: 1)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: renamed, host: f.host) }
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: changed) }
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: nil, host: f.host) }
        f.generation = UUID().uuidString
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        let replacement = try f.review(client)
        client.invalidate()
        await client.refresh()
        await #expect(throws: (any Error).self) { try await replacement.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.isEmpty)
    }

    @Test func lostReplyReadsBackWithoutRepeatingTheWrite() async throws {
        let f = RemovalFixture()
        f.lostReply = true
        let client = await f.directory()
        let request = try f.review(client)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.count == 1)
        #expect(client.members.isEmpty)
        #expect(request.verifiedRemoval(in: client))
    }

    @Test func reviewWarnsOnlyAboutDraftsInTheSelectedInstallAndArea() async throws {
        let f = RemovalFixture()
        let package: ComponentJSON = .object([
            "id": .string(f.installation), "manifest": .object(["id": .string("mastodon"), "name": .string("Social")]),
            "memberAreas": .array([.string(f.area.id.uuidString)])
        ])
        let view: ComponentJSON = .object([
            "kind": .string("view"), "entry": .string("mastodon"), "installation": .string(f.installation),
            "area": .string(f.area.id.uuidString)
        ])
        let client = ComponentClient(area: f.area.id) { _ in
            .object(["workspaceID": .string(f.workspace.uuidString), "revision": .number(9),
                     "memberships": .bool(true), "areaEnabled": .bool(true),
                     "installations": .array([package, package.updating("id", .string(f.other.uuidString))]),
                     "bindings": .array([view])])
        }
        await client.refresh()
        let request = try f.review(client)
        #expect(request.summary.contains(ccText("local Mastodon drafts", "本地 Mastodon 草稿")))
        #expect(request.summary.contains(f.installation))
        #expect(!request.summary.contains(f.other.uuidString))
        let second = try #require(client.members.last)
        let other = AreaComponentRemoval.summary(item: second, area: f.area, hostName: nil, client: client)
        #expect(!other.contains(ccText("local Mastodon drafts", "本地 Mastodon 草稿")))
    }

    @Test func impactChangedWithoutNewRevisionRequiresAnotherConfirmation() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        f.name = "A different inbox"
        await client.refresh(force: true)
        #expect(client.epoch == request.epoch)
        #expect(client.revision == request.revision)
        await #expect(throws: (any Error).self) {
            try await request.perform(client: client, area: f.area, host: f.host)
        }
        #expect(f.writes.isEmpty)
        #expect(client.members == [request.item])
        let updated = try f.review(client)
        #expect(updated.summary.contains(f.name))
    }

    @Test func missingMembershipStaleRevisionResidualGrantsAndReplacementAreNotSuccess() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        f.joined = false
        await client.refresh(force: true)
        #expect(!request.verifiedRemoval(in: client))
        f.revision += 1
        for projection in [ComponentJSON.null, .array([.string("invalid")]), .array([.string(f.area.id.uuidString.lowercased())])] {
            f.membershipProjection = projection
            await client.refresh(force: true)
            #expect(!request.verifiedRemoval(in: client))
        }
        f.membershipProjection = nil
        f.lingeringGrant = true
        await client.refresh(force: true)
        #expect(!request.verifiedRemoval(in: client))
        f.lingeringGrant = false
        await client.refresh(force: true)
        #expect(request.verifiedRemoval(in: client))
        f.generation = UUID().uuidString
        await client.refresh(force: true)
        #expect(!request.verifiedRemoval(in: client))
        #expect(f.writes.isEmpty)
    }
}
