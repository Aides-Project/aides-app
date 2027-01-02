#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// A tiny, stateful activation peer. It never opens an account, invokes an
/// operation or contacts the network. Real package input is read-only.
@MainActor
final class FeatureJourneyPeer {
    typealias JSON = ComponentJSON
    enum Scenario { case editable, skill, empty, pending, denied, offline, legacy }
    let area = Area(name: "Coding", icon: .book, sortOrder: 0)
    let workspace = Workspace(preview: true)
    let scope = UUID()
    let scenario: Scenario
    var item: JSON
    var revision = 4
    var bindings: [JSON] = []
    var writes: [JSON] = []
    var previews: [JSON] = []

    init(_ scenario: Scenario = .editable, folder: String = "connectors", package: URL? = nil) throws {
        self.scenario = scenario
        let id = UUID().uuidString
        func entry(_ key: String, _ en: String, _ zh: String) -> JSON {
            .object(["id": .string(key), "name": .string(ccText(en, zh))])
        }
        let skill = entry("youtube", "Plan a YouTube playlist", "规划 YouTube 播放列表")
        let channel = entry("youtube", "YouTube channel", "YouTube 频道")
        let search = entry("youtubepublic", "YouTube public search", "YouTube 公开搜索")
        let uploads = entry("uploads", "Recent uploads", "最近上传")
        var manifest = JSON.object(["id": .string("video-test"), "name": .string("Video"),
                                    "version": .string("1.0.0")])
        var sources = [String: JSON]()
        var locales = [String: JSON]()
        if let package {
            try #require(scenario == .pending)
            func read(_ path: String) throws -> JSON {
                try JSONDecoder().decode(JSON.self, from: Data(contentsOf: package.appending(path: path)))
            }
            manifest = try read("component.json")
            try #require(manifest.fieldID == "youtube")
            for source in manifest.items("connectors") {
                let key = source.fieldID
                try #require(["youtube", "youtubepublic"].contains(key))
                let path = folder + "/" + key + ".json"
                try #require(source.text("entry") == path)
                sources[key] = try read(path)
            }
            for language in ["en", "zh-Hans"] {
                locales[language] = try read("locales/" + language + ".json")
            }
        } else if scenario == .skill {
            manifest = manifest.updating("skills", .array([skill]))
        } else if scenario != .empty {
            let definitions = [search, channel].map { $0.updating("entry", .string(folder + "/" + $0.fieldID + ".json")) }
            manifest = manifest.updating("connectors", .array(definitions)).updating("skills", .array([skill]))
                .updating("views", .array([entry("search", "Search videos", "搜索视频"),
                    entry("subscriptions", "My subscriptions", "我的订阅"), uploads]))
                .updating("widgets", .array([uploads]))
            sources["youtubepublic"] = .object(["operations": .array([entry("search", "Find public videos", "查找公开视频")])])
            sources["youtube"] = .object(["operations": .array([
                entry("subscriptions", "Browse my subscriptions", "浏览我的订阅"),
                entry("uploads", "View channel uploads", "查看频道上传"),
                entry("playlists", "Browse playlists", "浏览播放列表")
            ])])
        }
        item = .object(["id": .string(id), "source": .string("local"), "generation": .string(UUID().uuidString),
                        "memberAreas": .array([.string(area.id.uuidString)]), "manifest": manifest,
                        "connectors": .object(sources), "locales": .object(locales)])
        workspace.deviceID = UUID()
        workspace.state.areas = [area]
        if scenario != .denied {
            for row in ComponentSettingsEntry.list(in: item) {
                // The actual YouTube skill only uses the user's input. In
                // contrast, the synthetic all-pending case has no active rows.
                if scenario == .pending, package == nil || row.kind != "skill" { continue }
                let key = row.definition.fieldID
                var binding = JSON.object(["id": .string(UUID().uuidString), "entry": .string(key),
                    "kind": .string(row.kind), "enabled": .bool(true), "configuredEnabled": .bool(true),
                    "installation": .string(id), "area": .string(area.id.uuidString), "version": .number(1)])
                if row.kind == "connector", let source = sources[key] {
                    binding = binding.updating("operations", .array(source.items("operations").map { .string($0.fieldID) }))
                }
                bindings.append(binding)
            }
        }
    }

    func target() throws -> ComponentSetupTarget {
        try #require(ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision))
    }

    func client() async -> ComponentClient {
        let client = ComponentClient(area: area.id) { [self] fields in try respond(.object(fields)) }
        await client.refresh()
        return client
    }

    private func respond(_ request: JSON) throws -> JSON {
        let stamp = JSON.number(Double(revision))
        switch request.text("action") {
        case "revision": return .object(["revision": stamp])
        case "componentPending":
            try #require(request["workspaceID"] == .string(scope.uuidString))
            try #require(request["area"] == .string(area.id.uuidString) && request["project"] == nil)
            return .object(["items": .array([])])
        case "catalog":
            return JSON.object(["activationVersion": .number(1), "revision": stamp,
                "workspaceID": .string(scope.uuidString), "memberships": .bool(true), "componentsAlwaysOn": .number(1),
                "areaEnabled": .bool(true), "connections": .array([]), "accountAccess": .object([:]),
                "installations": .array([item]), "bindings": .array(bindings)])
                .updating("featureSwitchVersion", scenario == .legacy ? nil : .number(1))
        case "activationPreview":
            previews.append(request)
            if scenario == .offline { throw URLError(.notConnectedToInternet) }
            let rows = ComponentSettingsEntry.list(in: item).reversed().map { preview($0, intent: request["intent"]) }
            return request.updating("entries", .array(rows)).updating("featureSwitchVersion", .number(1))
                .updating("digest", .string("review-\(revision)"))
        case "activate":
            writes.append(request)
            guard scenario == .editable, request["revision"] == stamp,
                  request["workspaceID"] == .string(scope.uuidString), request["installation"] == item["id"],
                  request["area"] == .string(area.id.uuidString), request["generation"] == item["generation"],
                  request.text("digest") == "review-\(revision)" else { throw ServerError.invalidResponse }
            var receipt = [JSON]()
            for index in bindings.indices {
                var row = bindings[index]
                let prior = row
                if row.text("kind") == "connector", let ids = request["intent"]?["operations"]?[row.text("entry")] {
                    row = row.updating("operations", ids)
                }
                if let on = request["intent"]?["enabled"]?[row.activationKey] {
                    row = row.updating("enabled", on).updating("configuredEnabled", on)
                }
                let change = row == prior ? "unchanged" : row.flag("enabled") ? "updated" : "disabled"
                if row != prior { row = row.updating("version", .number(2)) }
                bindings[index] = row
                receipt.append(row.updating("change", .string(change)))
            }
            revision += 1
            return request.updating("revision", .number(Double(revision))).updating("bindings", .array(receipt))
                .updating("datasets", .array([])).updating("pending", .array([]))
        default:
            Issue.record("Unexpected feature action: \(request.text("action"))")
            throw ServerError.invalidResponse
        }
    }

    private func preview(_ entry: ComponentSettingsEntry, intent: JSON?) -> JSON {
        let id = entry.definition.fieldID
        let key = entry.kind + ":" + id
        let binding = bindings.first { $0.activationKey == key }
        let blocked = (scenario == .pending && binding == nil) || scenario == .denied
        let enabled = intent?["enabled"]?[key]?.boolValue ?? binding?.flag("enabled") ?? true
        let status = blocked ? "unavailable" : enabled ? "ready" : "disabled"
        var row = JSON.object(["entry": .string(id), "kind": .string(entry.kind), "status": .string(status),
            "shouldDisable": .bool(!enabled && binding?.flag("enabled") == true), "canResume": .bool(true),
            "unchanged": .bool(binding != nil && intent?["enabled"]?[key] == nil && intent?["operations"]?[id] == nil)])
            .updating("binding", binding?["id"]).updating("version", binding?["version"])
        if !enabled { row = row.updating("reason", .string("disabled")) }
        if blocked {
            let cause = scenario == .denied ? "expired" : entry.kind == "connector" ? "account" : "dependency"
            row = row.updating("reason", .string(cause)).updating("dependencies", .array([.string("connector:youtube")]))
        }
        if entry.kind == "connector" {
            let ops = item["connectors"]?[id]?.items("operations") ?? []
            let selected = intent?["operations"]?[id] ?? binding?["operations"] ?? .array(ops.map { .string($0.fieldID) })
            let options = ops.reversed().map { op in
                op.updating("selected", .bool(selected.arrayValue?.contains(.string(op.fieldID)) == true))
                    .updating("available", .bool(!blocked))
                    .updating("reason", blocked ? row["reason"] : nil)
            }
            row = row.updating("options", .array(options)).updating("selected", selected)
                .updating("operations", blocked ? .array([]) : selected)
        }
        return row
    }
}

@Suite(.serialized)
@MainActor struct ComponentFeatureJourneyTests {
    @Test func onlyMatchingManifestApprovalSuffixesCoalesceWithVerifiedServiceStatus() {
        for (name, expected) in [
            ("Channel (pending approval)", "Channel"),
            ("频道（待审批）", "频道"),
            ("Channel (pending approval) archive", "Channel (pending approval) archive"),
            ("Channel (pending access)", "Channel (pending access)"),
            ("（待审批）", "（待审批）")
        ] {
            let entry = ComponentJSON.object(["id": .string("channel"), "name": .string(name)])
            let item = ComponentJSON.object(["manifest": .object(["connectors": .array([entry])])])
            let row = ComponentJSON.object(["kind": .string("connector"), "entry": .string("channel")])
            let choices = ComponentFeatureChoices(row: row, item: item)
            #expect(choices.inlineName(servicePending: true) == expected)
            #expect(choices.inlineName(servicePending: false) == name)
            #expect(choices.name == name)
            #expect(choices.matches(name))
        }
    }

    @Test func staleReviewCannotTargetAnotherInstallationOrRevokedMembership() async throws {
        for folder in ["connector", "connectors"] {
            for change in ["update", "replace", "revoke"] {
                let peer = try FeatureJourneyPeer(folder: folder)
                let client = await peer.client()
                let target = try peer.target()
                let original = peer.bindings
                let intent = ComponentJSON.object(["enabled": .object(["skill:youtube": .bool(false)])])
                let review = try await ComponentActivationReview.preview(client, target: target, intent: intent)
                switch change {
                case "replace": peer.item = peer.item.updating("generation", .string(UUID().uuidString))
                case "revoke": peer.item = peer.item.updating("memberAreas", .array([]))
                default: break
                }
                peer.revision += 1
                await client.refresh()
                let journal = ComponentActivationJournal(client: client, target: target, store: nil)
                do {
                    _ = try await review.commit(client, journal: journal)
                    Issue.record("Accepted stale \(change) proposal for \(folder)")
                } catch ComponentActivationError.changed { }
                #expect(peer.writes.isEmpty)
                #expect(peer.bindings == original)
                #expect(!review.consumed)
                if change == "replace" { #expect(!target.matches(peer.item)) }
                if change == "revoke" { #expect(!client.isMember(peer.item)) }
            }
        }
    }
}
#endif
