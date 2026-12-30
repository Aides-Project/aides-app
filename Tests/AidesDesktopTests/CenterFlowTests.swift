import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Exercises the desktop through its paired manage transport. No filesystem,
/// network, workspace credentials or production catalog are needed.
@MainActor private final class CenterFlowHost {
    typealias Payload = ComponentClient.Payload
    let workspace = Workspace(preview: true)
    let id = UUID(), device = UUID()
    let area = Area(name: "Field notes", icon: .book, sortOrder: 0)
    var requests = [Payload]()
    var entries = [ComponentJSON]()
    var packages = [ComponentJSON]()
    var updates = [ComponentJSON]()
    var selections = Payload()
    var cached = false, legacy = false, mediaUnavailable = false, indexUnavailable = false
    var indexWorkspace: UUID?, indexDevice: UUID?
    var supportsMedia = true
    var failedCheck = false, lostReceipt = false, enabled = false
    var revision = 10
    var bindings = [ComponentJSON]()
    var beforeResponse: ((String) -> Void)?

    init() {
        workspace.deviceID = device
        workspace.state.areas = [area]
        #if DEBUG
        workspace.previewConnection(.init(mode: .remote("https://studio.example.test")))
        #endif
        let rows = [
            ("finance", "Finance", "finance", "auto"),
            ("git", "Git", "developer", "notify"),
            ("pdf", "Document Tools", "knowledge", "manual"),
            ("tasks", "Tasks", "productivity", ""),
            ("custom", "Other", "unmapped", "")
        ]
        for (i, row) in rows.enumerated() {
            let (key, name, category, policy) = row
            let entry = ComponentJSON.object([
                "id": .string(key), "name": .string(name), "description": .string("Signed " + name),
                "category": .string(category), "repository": .string("Aides-Project/comp-" + key),
                "ownerID": .number(368857922), "repositoryID": .number(Double(810 + i)),
                "minAidesVersion": .string("0.5.0"), "version": .string("1.1.0"),
                "commit": .string(String(repeating: "c", count: 40)), "digest": .string(String(repeating: "d", count: 64))
            ])
            entries.append(entry)
            guard !policy.isEmpty else {
                selections[key] = .object(["status": .string("installable")])
                continue
            }
            let installation = ComponentJSON.string(UUID().uuidString)
            let generation = ComponentJSON.string(UUID().uuidString)
            let upgrade = policy != "manual"
            let manifest = entry.updating("version", .string(upgrade ? "1.0.0" : "1.1.0"))
            var fields: Payload = [
                "id": installation, "generation": generation, "manifest": manifest,
                "source": .string("github"), "official": .bool(true), "updatePolicy": .string(policy),
                "memberAreas": .array([]), "areas": .array([.string(area.id.uuidString)])
            ]
            for field in ["repository", "ownerID", "repositoryID", "digest", "commit"] { fields[field] = entry[field] }
            if upgrade { fields["digest"] = .string(String(repeating: "a", count: 64)) }
            packages.append(.object(fields))
            selections[key] = .object(["installation": installation, "generation": generation,
                                       "status": .string(upgrade ? "available" : "installed")])
            let status = policy == "auto" ? "review" : upgrade ? "available" : "current"
            updates.append(.object([
                "installation": installation, "name": .string(name), "status": .string(status),
                "version": .string("1.1.0"), "digest": .string(entry.text("digest")),
                "checkedAt": .string(upgrade ? "2026-12-23T06:00:00Z" : "2026-12-22T06:00:00Z")
            ]))
        }
    }

    private func content(_ locale: String) -> ComponentJSON {
        var records = entries.map { entry in
            var record = entry.updating("englishName", entry["name"])
                .updating("summary", .string("Short " + entry.fieldName))
                .updating("keywords", .array([]))
            switch entry.fieldID {
            case "finance":
                record = record.updating("keywords", .array([.string("账单")]))
            case "pdf":
                record = record.updating("keywords", .array([.string("合并"), .string("receipts")]))
                    .updating("name", .string(locale == "zh" ? "文档工具" : "Document Tools"))
            case "custom":
                record = record.updating("digest", .string(String(repeating: "b", count: 64)))
            default: break
            }
            return record
        }
        // An obsolete copy and an unpublished entry are not eligible for promotion.
        if let first = records.first { records.append(first.updating("id", .string("pending"))) }
        let topics = [("research", "pdf"), ("code", "git"), ("budget", "finance"), ("empty", "pending")]
        let groups = topics.map { key, member in
            ComponentJSON.object([
                "id": .string(key), "title": .string(key), "tint": .string("blue"), "imageID": .string(member),
                "members": .array([.string(member), .string("pending"), .string(member), .string("custom")])
            ])
        }
        return .object([
            "schemaVersion": .number(1), "locale": .string(locale), "entries": .array(records),
            "daily": .array([.string("pending"), .string("pdf"), .string("git")]), "topics": .array(groups),
            "features": .array([.object(["id": .string("pending")]),
                                .object(["id": .string("tasks"), "title": .string("What next?"), "subtitle": .string("Plan")])])
        ])
    }

    func model() -> CenterModel {
        CenterModel(workspace: workspace, client: client(), media: CenterMedia(useSeed: false))
    }

    func client(area areaID: UUID? = nil) -> ComponentClient {
        ComponentClient(area: areaID) { [self] request in
            requests.append(request)
            var result: Payload = ["workspaceID": .string(id.uuidString), "revision": .number(Double(revision)),
                                   "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(!legacy)]
            switch request["action"]?.stringValue {
            case "revision": break
            case "catalog":
                result["installations"] = .array(packages)
                result["bindings"] = .array(bindings)
                if !legacy {
                    result["memberships"] = .bool(true)
                    if areaID != nil { result["areaEnabled"] = .bool(enabled) }
                }
            case "index":
                if indexUnavailable { throw URLError(.notConnectedToInternet) }
                result["workspaceID"] = .string((indexWorkspace ?? id).uuidString)
                result["deviceID"] = .string((indexDevice ?? device).uuidString)
                result["schemaVersion"] = .number(1)
                result["registryVersion"] = .number(2)
                result["catalogRevision"] = .number(4)
                result["cached"] = .bool(cached)
                result["issuedAt"] = .string("2026-12-22T00:00:00Z")
                result["entries"] = .array(entries)
                result["selections"] = .object(selections)
                if !legacy && supportsMedia { result["centerVersion"] = .number(1) }
            case "center":
                result["catalogRevision"] = .number(4)
                if mediaUnavailable { throw URLError(.resourceUnavailable) }
                try #require(!legacy && request["kind"] == .string("index"))
                try #require(request["workspaceID"] == result["workspaceID"])
                try #require(Set(request.keys).isSubset(of: ["action", "kind", "workspaceID", "locale"]))
                result["content"] = content(try #require(request["locale"]?.stringValue))
                result["cached"] = .bool(cached)
                result["checkedAt"] = .string("2026-12-23T06:00:00Z")
            case "updates":
                try #require(request["workspaceID"] == result["workspaceID"])
                try #require((request["cachedOnly"] == .bool(true)) != (request["fresh"] == .bool(true)))
                if failedCheck && request["fresh"] != nil { throw URLError(.timedOut) }
                result["updates"] = .array(updates)
            case "join", "leave":
                try #require(areaID == area.id && request["area"] == .string(area.id.uuidString))
                try #require(request["workspaceID"] == result["workspaceID"] && request["revision"] == result["revision"])
                try #require(request["enabled"] == nil)
                let index = try #require(packages.firstIndex {
                    $0["id"] == request["installation"] && $0["generation"] == request["generation"]
                })
                let join = request["action"] == .string("join")
                packages[index] = packages[index].updating("memberAreas", .array(join ? [.string(area.id.uuidString)] : []))
                revision += 1
                if lostReceipt { throw URLError(.networkConnectionLost) }
            default:
                Issue.record("Unexpected operation in Component Center: \(String(describing: request["action"]))")
                throw ServerError.invalidResponse
            }
            beforeResponse?(request["action"]?.stringValue ?? "")
            return .object(result)
        }
    }

    func calls(_ action: String) -> [Payload] { requests.filter { $0["action"] == .string(action) } }
}

@MainActor struct CenterFlowTests {
    @Test func retiredOfferOnALegacyHostLeavesOnlyManagementAndRemoval() async throws {
        let host = CenterFlowHost()
        host.enabled = true
        let entry = host.entries[0].updating("id", .string("terminal"))
            .updating("name", .string("Terminal")).updating("repositoryID", .number(1499018457))
            .updating("repository", .string("Aides-Project/comp-terminal")).updating("version", .string("1.3.0"))
            .updating("digest", .string("8954896a554eae2a516d9d0f627fbb56dfa0e7b89b815f7af8c4b7372bef8f7f"))
        let legacy = host.packages[0].updating("manifest", entry.updating("version", .string("1.0.0")))
            .updating("repository", entry["repository"]).updating("repositoryID", entry["repositoryID"])
            .updating("digest", .string("22538e4d670a7fdf254c3a87b95fce2c81674931652a18a8b39593e27bac49b3"))
            .updating("memberAreas", .array([.string(host.area.id.uuidString)]))
        host.entries = [entry]
        host.packages = [legacy]
        host.selections = ["terminal": .object(["status": .string("available"),
            "installation": .string(legacy.fieldID), "generation": .string(legacy.text("generation"))])]
        let model = host.model()
        model.start(on: .installed)
        await model.load()
        #expect(model.entries.isEmpty && model.updates.isEmpty)
        #expect(model.feature == nil && model.topics.isEmpty && model.daily.isEmpty)
        let item = try #require(model.installed.first)
        #expect(item.entry == nil && item.update == nil && item.actionable)
        await model.checkUpdates()
        #expect(host.calls("updates").isEmpty && host.calls("install").isEmpty)
        let uninstall = try #require(CenterUninstallReview(item, from: .installed, in: model))
        #expect(uninstall.summary.contains(legacy.retirementUninstallNotice))
        #expect(!uninstall.summary.contains(ccText("Set up access again after reinstalling.", "重新安装后需重新配置访问权限。")))
        let client = host.client(area: host.area.id)
        await client.refresh()
        #expect(CenterAreaStatus.resolve(legacy, client: client) == .retired)
        let removal = AreaComponentRemoval.summary(item: legacy, area: host.area, hostName: nil, client: client)
        #expect(removal.contains(ccText("It no longer accepts new permissions.", "此组件已不再接受新增授权。")))
    }

    @Test func discoveryIntersectsOfficialIdentityAndSuppressesUnpublishedOrStaleCopy() async throws {
        let host = CenterFlowHost()
        let fork = host.packages[2].updating("id", .string(UUID().uuidString))
            .updating("official", .bool(false)).updating("repository", .string("Elsewhere/comp-pdf"))
        host.packages.append(fork)
        let model = host.model()
        await model.load()
        #expect(model.page == .discover)
        #expect(!model.canBack && !model.canForward)
        #expect(model.feature == nil && model.topics.isEmpty)
        #expect(model.daily.map(\.shortID) == host.entries.map(\.fieldID))
        model.navigate(.all)
        model.navigate(.discover)
        #expect(model.feature?.fieldID == "tasks")
        #expect(model.daily.prefix(2).map(\.shortID) == ["pdf", "git"])
        #expect(model.topics.map(\.fieldID) == ["research", "code", "budget"])
        #expect(model.media.index?.items("entries").count == 4)
        #expect(model.categories == ["productivity", "knowledge", "developer", "finance"])
        model.navigate(.all)
        #expect(Set(model.results.map(\.shortID)) == Set(host.entries.map(\.fieldID)))
        let stale = try #require(model.results.first { $0.shortID == "custom" })
        #expect(stale.copy == nil && stale.name == "Other")
        let local = try #require(model.installed.first { $0.installation == fork })
        #expect(local.entry == nil && local.copy == nil && local.update == nil)
        let official = try #require(model.entries.first { $0.shortID == "pdf" })
        #expect(official.id != local.id && official.installation == host.packages[2])
        for (category, key) in [("productivity", "tasks"), ("knowledge", "pdf"), ("developer", "git"), ("finance", "finance")] {
            model.navigate(.category(category))
            #expect(model.results.map(\.shortID) == [key])
        }
        for (topic, key) in [("research", "pdf"), ("code", "git"), ("budget", "finance")] {
            model.navigate(.topic(topic))
            #expect(model.results.map(\.shortID) == [key])
            model.open(try #require(model.results.first))
            #expect(model.current?.shortID == key)
            model.back()
            #expect(model.page == .topic(topic) && model.current == nil)
        }
        #expect(host.calls("center").count == 1)
    }

    @Test func coldCatalogPublishesBeforeMediaAndNeverReordersTheActivePage() async throws {
        let host = CenterFlowHost(), model = host.model()
        let order = host.entries.map(\.fieldID)
        var published = false
        await model.load {
            #expect(!model.loading && !model.readOnly && model.media.index == nil)
            #expect(model.daily.map(\.shortID) == order)
            #expect(model.feature == nil && model.topics.isEmpty)
            model.offset = 147
            model.focus = "row-git"
            published = true
        }
        #expect(published && model.media.index != nil)
        #expect(model.daily.map(\.shortID) == order)
        #expect(model.daily.first?.summary != "Short Finance")
        #expect(model.feature == nil && model.topics.isEmpty)
        #expect(model.offset == 147 && model.focus == "row-git")
        await model.load()
        #expect(model.daily.map(\.shortID) == order)
        #expect(model.feature == nil && model.topics.isEmpty)
        #expect(model.offset == 147 && model.focus == "row-git")
        let reopened = host.model()
        await reopened.load {
            #expect(reopened.feature?.fieldID == "tasks")
            #expect(reopened.daily.prefix(2).map(\.shortID) == ["pdf", "git"])
            #expect(reopened.topics.count == 3)
        }
    }

    @Test func installedArtworkMustMatchTheSelectedGenerationAndInstalledVersion() async throws {
        let host = CenterFlowHost(), model = host.model()
        await model.load()
        let offer = try #require(model.entries.first { $0.shortID == "finance" })
        #expect(model.artworkEntry(for: offer) == offer.entry)
        model.navigate(.installed)
        let prior = try #require(model.installed.first { $0.shortID == "finance" })
        let current = try #require(model.installed.first { $0.shortID == "pdf" })
        #expect(model.artworkEntry(for: prior) == nil)
        #expect(model.artworkEntry(for: current) == current.entry)
        host.packages[2] = host.packages[2].updating("generation", .string(UUID().uuidString))
        host.revision += 1
        await model.load()
        #expect(model.artworkEntry(for: current) == nil)
        let replaced = try #require(model.installed.first { $0.shortID == "pdf" })
        #expect(model.artworkEntry(for: replaced) == nil)
    }

    @Test func searchReplacesKeystrokesAndRestoresOriginDetailTabAndForwardHistory() async throws {
        let host = CenterFlowHost(), model = host.model()
        await model.load()
        let count = host.requests.count
        model.navigate(.category("developer"))
        model.offset = 176
        model.focus = "row-git"
        model.search("合")
        model.search("合并")
        model.search("合并 pDf")
        #expect(model.results.map(\.shortID) == ["pdf"])
        let pdf = try #require(model.results.first)
        model.open(pdf)
        model.tab = .permissions
        model.tab = .history
        model.back()
        #expect(model.current == nil && model.page == .search("合并 pDf"))
        model.back()
        #expect(model.page == .category("developer") && model.canForward)
        #expect(model.offset == 176 && model.focus == "row-git")
        model.forward()
        #expect(model.results.map(\.shortID) == ["pdf"])
        model.forward()
        #expect(model.current?.id == pdf.id && model.tab == .history)
        model.back()
        model.search("账单")
        #expect(model.results.map(\.shortID) == ["finance"])
        #expect(!model.canForward)
        model.search("never sent to the host")
        #expect(model.results.isEmpty)
        model.search("")
        #expect(model.page == .category("developer") && model.current == nil)
        model.navigate(.sources)
        model.back()
        #expect(model.page == .category("developer"))
        #expect(host.requests.count == count)
    }

    #if DEBUG
    @Test func languageReloadKeepsEnglishNameShortIDAndLocalizedKeywordsSearchable() async throws {
        let suite = "aides.center.search." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        prefs.set("en", forKey: "aides.componentLanguage")
        try await DesktopLocalization.$shared.withValue(local) {
            let host = CenterFlowHost(), model = host.model()
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                await model.load()
                let zh = language == .simplifiedChinese
                let locale = zh ? "zh" : "en"
                #expect(host.calls("center").last?["locale"] == .string(locale))
                #expect(model.media.index?.text("locale") == locale)
                let pdf = try #require(model.entries.first { $0.shortID == "pdf" })
                #expect(pdf.name == (zh ? "文档工具" : "Document Tools"))
                for term in [pdf.name, pdf.category, "document TOOLS", "pDF", "合并 Receipts", "short document"] {
                    model.search(term)
                    #expect(model.results.map(\.shortID) == ["pdf"])
                }
                model.search("")
            }
        }
    }
    #endif

    @Test func areaMembershipReadbackAfterLostReceiptDoesNotReplayOrEnablePausedArea() async throws {
        let host = CenterFlowHost(), model = host.model()
        model.sourceArea = host.area.id
        await model.load()
        let client = host.client(area: host.area.id)
        await client.refresh()
        let item = try #require(client.installations.first)
        let key = try #require(model.installed.first { $0.installation == item }).id
        #expect(model.installed.allSatisfy { $0.memberNames.isEmpty })
        #expect(CenterAreaStatus.resolve(item, client: client) == .notAdded)
        host.lostReceipt = true
        await #expect(throws: (any Error).self) { try await client.setMembership(item, joined: true, at: 10) }
        let joined = try #require(client.members.first)
        #expect(CenterAreaStatus.resolve(joined, client: client) == .legacyRestriction)
        try await client.setMembership(joined, joined: true, at: 11)
        await model.load()
        #expect(model.installed.first { $0.id == key }?.memberNames == [host.area.name])
        #expect(host.calls("join").count == 1 && !client.areaEnabled && client.bindings.isEmpty)
        host.lostReceipt = false
        try await client.setMembership(joined, joined: false, at: 11)
        await model.load()
        #expect(model.installed.first { $0.id == key }?.memberNames == [])
        #expect(host.calls("leave").count == 1 && client.members.isEmpty && !client.areaEnabled)
        #expect(host.calls("areaEnabled").isEmpty && host.calls("uninstall").isEmpty)
    }

    @Test func onlyCurrentAreaAndGenerationMayReportUsableOrPending() async throws {
        let host = CenterFlowHost()
        host.enabled = true
        host.packages[0] = host.packages[0].updating("memberAreas", .array([.string(host.area.id.uuidString)]))
        let item = host.packages[0], client = host.client(area: host.area.id)
        await client.refresh()
        #expect(CenterAreaStatus.resolve(item, client: client) == .unconfigured)
        let grant = ComponentJSON.object([
            "id": .string(UUID().uuidString), "area": .string(host.area.id.uuidString), "installation": .string(item.fieldID),
            "version": .number(3), "kind": .string("connector"), "enabled": .bool(true),
            "entry": .string("ledger"), "operations": .array([.string("read")])
        ])
        let other = ComponentJSON.string(UUID().uuidString)
        let cases: [(ComponentJSON, CenterAreaStatus)] = [
            (grant.updating("area", other), .unconfigured),
            (grant.updating("connection", other), .account),
            (grant.updating("dataset", other), .resource),
            (grant.updating("availableOperations", .array([])), .review),
            (grant.updating("configuredEnabled", .bool(false)), .disabled),
            (grant, .available)
        ]
        for (row, expected) in cases {
            host.bindings = [row]
            await client.refresh(force: true)
            #expect(CenterAreaStatus.resolve(item, client: client) == expected)
        }
        let approval = ComponentJSON.object([
            "area": .string(host.area.id.uuidString), "binding": .string(grant.fieldID),
            "status": .string("waiting"), "version": .number(3)
        ])
        #expect(CenterAreaStatus.resolve(item, client: client, pending: [approval]) == .pending)
        for old in [approval.updating("area", other), approval.updating("version", .number(2)),
                    approval.updating("expires", .number(1))] {
            #expect(CenterAreaStatus.resolve(item, client: client, pending: [old]) == .available)
        }
        host.packages[0] = item.updating("generation", other)
        await client.refresh(force: true)
        #expect(CenterAreaStatus.resolve(item, client: client) == .unknown)
        await #expect(throws: (any Error).self) { try await client.setMembership(item, joined: false, at: 10) }
        #expect(host.calls("leave").isEmpty)
    }

    @Test func policyNoticesUseCachedRowsAndPendingUpdatesComeFirst() async throws {
        let host = CenterFlowHost(), model = host.model()
        await model.load()
        model.navigate(.updates)
        #expect(host.calls("updates") == [[
            "action": .string("updates"), "workspaceID": .string(host.id.uuidString), "cachedOnly": .bool(true)
        ]])
        #expect(model.checkedAt?.ISO8601Format() == "2026-12-22T06:00:00Z")
        #expect(model.installed.map(\.shortID) == ["finance", "git", "pdf"])
        #expect(model.installed.compactMap { $0.installation?.componentUpdatePolicy } == ["auto", "notify", "manual"])
        #expect(model.installed.compactMap { $0.update?.text("status") } == ["review", "available", "current"])
        #expect(model.updates.map(\.shortID) == ["finance", "git"])
        let item = try #require(model.updates.first)
        #expect(item.version == "1.0.0" && item.entry?.text("version") == "1.1.0")
        var target: OfficialInstallRequest?
        model.presentReview = { target = $0 }
        model.action(item)
        #expect(target?.pin?.workspace == host.id && target?.pin?.device == host.device)
        #expect(target?.pin?.entry == item.entry && target?.pin?.previousVersion == item.version)
        let generation = ComponentJSON.string(UUID().uuidString)
        host.packages[0] = host.packages[0].updating("generation", generation)
        host.selections["finance"] = host.selections["finance"]?.updating("generation", generation)
        host.revision += 1
        await model.load()
        target = nil
        model.review(item)
        #expect(target == nil && host.calls("install").isEmpty)
    }

    #if DEBUG
    @Test func manualOnlyCanCheckAfterUnknownCacheAndRetryAfterFailedScan() async throws {
        let host = CenterFlowHost(), model = host.model()
        let manual = try #require(host.packages.last)
        let row = try #require(host.updates.last)
        host.packages = [manual]
        host.selections["finance"] = .object(["status": .string("installable")])
        host.selections["git"] = .object(["status": .string("installable")])
        host.updates = []
        await model.load()
        #expect(model.checkedAt == nil && model.updates.isEmpty && model.notices.isEmpty)
        #expect(host.calls("updates").first?["cachedOnly"] == .bool(true))
        host.failedCheck = true
        await model.checkUpdates()
        #expect(model.checkFailure != nil && model.checkedAt == nil && !model.checking)
        host.failedCheck = false
        host.updates = [row]
        await model.checkUpdates()
        #expect(model.checkFailure == nil && model.checkedAt != nil && model.updates.isEmpty)
        #expect(model.installed.first?.update == row)
        #expect(host.calls("updates").filter { $0["fresh"] == .bool(true) }.count == 2)
        #expect(host.calls("install").isEmpty)
    }
    #endif

    @Test func offlineCatalogWebsiteOutageAndOldHostHaveIndependentFallbacks() async throws {
        let host = CenterFlowHost(), model = host.model()
        var reviews = [OfficialInstallRequest]()
        model.presentReview = { reviews.append($0) }
        host.cached = true
        await model.load()
        #expect(model.readOnly && model.media.cached)
        let item = try #require(model.entries.first { $0.shortID == "tasks" })
        model.action(item)
        model.review(try #require(model.installed.first))
        #expect(reviews.isEmpty)
        host.cached = false
        host.mediaUnavailable = true
        let prior = model.media.index, checkedAt = model.media.checkedAt
        await model.load(force: true)
        #expect(!model.readOnly && model.media.failed)
        #expect(model.media.index == prior && model.media.checkedAt == checkedAt)
        let fresh = try #require(model.entries.first { $0.shortID == "tasks" })
        #expect(fresh.summary == "Short Tasks" && fresh.copy != nil)
        model.review(fresh)
        #expect(reviews.count == 1 && reviews.first?.pin?.entry == fresh.entry)
        host.indexUnavailable = true
        await model.load()
        #expect(model.readOnly && model.failure != nil && model.entries.isEmpty)
        #expect(model.installed.count == 3 && model.installed.allSatisfy { $0.entry == nil })
        model.review(fresh)
        #expect(reviews.count == 1)
        host.indexUnavailable = false
        host.legacy = true
        host.requests.removeAll()
        await model.load()
        await model.checkUpdates()
        #expect(host.calls("center").isEmpty && host.calls("updates").isEmpty)
        #expect(model.entries.count == 5 && model.installed.count == 3)
        #expect(model.checkFailure != nil && model.checkedAt == nil)
        #expect(model.media.index == nil && model.topics.isEmpty)
        let areaClient = host.client(area: host.area.id)
        await areaClient.refresh()
        #expect(CenterAreaStatus.resolve(host.packages[0], client: areaClient) == .unknown)
    }

    @Test func differentDeviceOrWorkspaceCannotSupplyOfficialTargets() async throws {
        let host = CenterFlowHost(), model = host.model()
        host.indexWorkspace = UUID()
        await model.load()
        #expect(model.readOnly && model.catalog == nil && model.media.index == nil)
        host.indexWorkspace = nil
        host.indexDevice = UUID()
        await model.load()
        #expect(model.readOnly && model.entries.isEmpty && host.calls("center").isEmpty)
        // A signed v2 host can still present its own review without website support.
        host.indexDevice = nil
        host.supportsMedia = false
        await model.load()
        let task = try #require(model.entries.first { $0.shortID == "tasks" })
        #expect(host.calls("center").isEmpty && task.copy == nil)
        var review: OfficialInstallRequest?
        model.presentReview = { review = $0 }
        model.review(task)
        #expect(review?.pin?.device == host.device && review?.pin?.workspace == host.id)
        #expect(host.calls("install").isEmpty)
    }

    @Test func losingInstallationWhileInHistoryFallsBackToInstalled() async throws {
        let host = CenterFlowHost(), model = host.model()
        await model.load()
        model.navigate(.installed)
        let pdf = try #require(model.installed.first { $0.shortID == "pdf" })
        model.open(pdf, tab: .manage)
        model.navigate(.sources)
        host.packages.removeLast()
        host.updates.removeLast()
        host.selections["pdf"] = .object(["status": .string("installable")])
        host.revision += 1
        await model.load()
        model.back()
        #expect(model.page == .installed && model.current == nil)
        #expect(model.installed.count == 2)
        #expect(model.entries.first { $0.shortID == "pdf" }?.id != pdf.id)
    }

    @Test func resetDuringReloadDiscardsLateResponseAndAllWorkspaceScopedState() async throws {
        let host = CenterFlowHost(), model = host.model()
        await model.load()
        model.sourceArea = host.area.id
        model.navigate(.updates)
        model.open(try #require(model.updates.first))
        model.navigate(.sources)
        model.back()
        #expect(model.canBack && model.canForward && model.current != nil)
        #expect(model.media.index != nil && !model.notices.isEmpty)
        host.beforeResponse = { [weak model] action in
            guard action == "index" else { return }
            model?.reset()
        }
        await model.load()
        #expect(model.page == .discover && model.sourceArea == nil)
        #expect(model.current == nil && !model.canBack && !model.canForward)
        #expect(model.catalog == nil && model.client.catalog == nil && model.media.index == nil)
        #expect(model.notices.isEmpty && model.checkedAt == nil && model.installed.isEmpty)
        #expect(!model.loading && !model.checking && model.readOnly)
        host.workspace.isConnected = false
        let count = host.requests.count
        await model.load()
        await model.checkUpdates()
        #expect(!model.connected && host.requests.count == count)
    }
}
