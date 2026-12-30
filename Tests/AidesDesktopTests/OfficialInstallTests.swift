import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct OfficialInstallTests {
    private typealias JSON = ComponentJSON
    private let device = UUID()
    private let workspace = UUID()
    private let installation = UUID()
    private let generation = UUID()
    private let target = OfficialInstallRequest(id: "library")

    @Test func acceptsOnlySingleCanonicalShortID() throws {
        for id in ["library","a","review-spec","github_42",String(repeating:"a",count:64)] {
            let url = try #require(URL(string: "aides://install/" + id))
            #expect(OfficialInstallRequest.link(url)?.id == id)
        }
        for path in ["", "Install/library", "install/", "install//library","install/Library",
                     "install/library/", "install/library/1.0.0", "install/%6cibrary", "install/library%2Fbeta",
                     "install/a%00b", "install/library?version=latest","install/library#approved",
                     "install/library?", "install/library#", "user@install/library", "install:443/library",
                     "install/123", "install/../library", "install/" + String(repeating:"a",count:65)] {
            if let url = URL(string:"aides://" + path) { #expect(OfficialInstallRequest.link(url) == nil, "\(path)") }
        }
        #expect(OfficialInstallRequest.link(try #require(URL(string:"https://install/library"))) == nil)
        #expect(AidesSite.page("docs/getting-started", language:.simplifiedChinese).absoluteString == "https://aides.dev/zh/docs/getting-started")
        #expect(AidesSite.page("marketplace", language:.english).absoluteString == "https://aides.dev/marketplace")
        #expect(AidesSite.source("test/abc?token=1") == nil)
    }

    @Test func coldLaunchDeduplicatesAndDoesNotSurviveWorkspaceChanges() {
        var queue = OfficialInstallQueue()
        queue.open(target, restored: false, connected: false)
        #expect(queue.review == nil)
        queue.restored(connected: false)
        queue.restored(connected: true)
        #expect(queue.review == nil)
        queue.open(target, restored: false, connected: false)
        queue.open(OfficialInstallRequest(id: "github"), restored: false, connected: false)
        queue.restored(connected: true)
        #expect(queue.review == target)
        queue.open(OfficialInstallRequest(id: "github"), restored: true, connected: true)
        #expect(queue.review == target)
        queue.invalidate()
        queue.open(target, restored: true, connected: false)
        #expect(queue.review == nil)
        queue.open(target, restored: true, connected: true)
        #expect(queue.review == target)
        queue.invalidate()
        #expect(queue.review == nil)
    }

    private var item: JSON {
        .object(["id": .string(installation.uuidString),"generation": .string(generation.uuidString),
                 "official":.bool(true),"source":.string("github"),"ownerID":.number(368857922),
                 "repositoryID":.number(123),"manifest":.object(["id":.string("library")])])
    }

    private var entry: JSON {
        .object(["id":.string("library"), "repository":.string("Aides-Project/comp-library"),
                 "digest":.string(String(repeating:"a", count:64)),
                 "version":.string("1.0.0"), "ownerID":.number(368857922),"repositoryID":.number(123)])
    }

    private func index(_ status: String, cached: Bool = false) -> JSON {
        var selection: [String:JSON] = ["status": .string(status)]
        if status != "installable" {
            selection["installation"] = item["id"]
            selection["generation"] = item["generation"]
        }
        return .object(["entries": .array([entry]), "catalogRevision": .number(2), "revision": .number(9),
                        "schemaVersion":.number(1),"registryVersion":.number(2),"deviceID":.string(device.uuidString),"workspaceID":.string(workspace.uuidString),
                        "cached":.bool(cached), "selections":.object(["library":.object(selection)])])
    }

    @Test func artworkCannotChangeTheReviewOrFollowAnInvalidPackage() throws {
        let current = JSON.object(["workspaceID": .string(workspace.uuidString), "revision": .number(9),
                                   "memberships": .bool(true), "installations": .array([item])])
        let update = try OfficialReview(index: index("available"), target: target, device: device,
                                        installations: [item], revision: 9)
        let payload = update.request
        #expect(update.artworkEntry(in: current) == entry)
        #expect(update.artworkEntry(in: current.updating("revision", .number(10))) == nil)
        for stale in [item.updating("official", .bool(false)), item.updating("invalid", .bool(true)),
                      item.updating("generation", .string(UUID().uuidString))] {
            #expect(update.artworkEntry(in: current.updating("installations", .array([stale]))) == nil)
        }
        #expect(update.request == payload)
        let repair = try OfficialReview(index: index("repair"), target: target, device: device,
                                        installations: [item], revision: 9)
        #expect(repair.request != nil)
        #expect(repair.artworkEntry(in: current) == nil)
    }

    @Test func retiredRepositoryOnAnOlderHostCanOnlyBeManaged() throws {
        let entry = self.entry.updating("id", .string("terminal"))
            .updating("repository", .string("Aides-Project/comp-terminal"))
            .updating("repositoryID", .number(1499018457))
        let index = self.index("installable").updating("entries", .array([entry]))
            .updating("selections", .object(["terminal": .object(["status": .string("installable")])]))
        let link = OfficialInstallRequest(id: "terminal")
        let review = try OfficialReview(index: index, target: link, device: device, installations: [], revision: 9)
        #expect(review.status == "unlisted" && review.request == nil)
        #expect(OfficialInstallRequest.pinned(entry: entry, index: index, installation: nil) == nil)

        let existing = item.updating("repositoryID", entry["repositoryID"])
            .updating("manifest", .object(["id": .string("terminal")]))
            .updating("memberAreas", .array([]))
        let management = try OfficialReview(index: index, target: link, device: device,
                                            installations: [existing], revision: 9)
        #expect(management.status == "withdrawn" && management.request == nil)
        #expect(OfficialInstallRequest.installed(existing) != nil)
        let repository = try #require(entry["repository"])
        let legacy = existing.updating("repository", repository)
        #expect(legacy.packageMarketplaceURL == nil && legacy.packageRepositoryURL == nil)
        let active = item.updating("repository", repository)
        #expect(active.packageMarketplaceURL != nil && active.packageRepositoryURL != nil)
        let selection = try #require(ComponentDetailSelection(installation: existing.fieldID, target: nil))
        #expect(selection.resolve([existing]) == existing)
        #expect(existing.isRetiredInstallation && !ComponentDetailSelection.canActivate(existing))
        let installed = CenterItem(entry: nil, installation: existing, copy: nil, update: nil,
                                   status: "withdrawn", memberNames: [])
        #expect(installed.managementTitle == ccText("Manage", "管理"))
        let withGrant = existing.updating("bindingCount", .number(1))
        #expect(withGrant.retirementNotice != existing.retirementNotice)

        // A short ID alone never selects a repository, including in a deep link.
        let different = entry.updating("repositoryID", .number(124))
        let another = index.updating("entries", .array([different]))
        #expect(OfficialInstallRequest.pinned(entry: different, index: another, installation: nil) != nil)
        let fork = existing.updating("official", .bool(false)).updating("ownerID", .number(32))
        #expect(!fork.isRetiredInstallation && fork.acceptsNewBindings)
    }

    @MainActor @Test func retiredSetupCanOnlyTurnOffTheReviewedBinding() async throws {
        let area = UUID()
        let connector = JSON.object(["id": .string("folder")])
        let retired = item.updating("repositoryID", .number(1499018457))
            .updating("manifest", .object(["id": .string("terminal"), "version": .string("1.3.0"),
                                           "connectors": .array([connector])]))
            .updating("memberAreas", .array([.string(area.uuidString)]))
        let original = JSON.object([
            "area": .string(area.uuidString), "installation": .string(retired.fieldID), "id": .string(UUID().uuidString),
            "version": .number(8), "kind": .string("connector"), "entry": .string("folder"), "enabled": .bool(true),
            "manual": .bool(true), "eligible": .bool(false), "projects": .array([.string(UUID().uuidString)]),
            "operations": .array([.string("location")]), "configuration": .object(["label": .string("Original")])
        ])
        let row = original.updating("configuredEnabled", .bool(true)).updating("enabled", .bool(false))
            .updating("directoryToken", .string(UUID().uuidString))
        var catalog = JSON.object([
            "workspaceID": .string(workspace.uuidString), "revision": .number(4), "memberships": .bool(true),
            "areaEnabled": .bool(true), "installations": .array([retired]), "bindings": .array([row])
        ])
        var writes = [JSON]()
        let client = ComponentClient(area: area) { fields in
            if fields["action"] == .string("catalog") { return catalog }
            #expect(fields["action"] == .string("bind") && fields["revision"] == .number(4))
            writes.append(try #require(fields["binding"]))
            let closed = row.updating("version", .number(9)).updating("configuredEnabled", .bool(false))
            catalog = catalog.updating("bindings", .array([closed])).updating("revision", .number(5))
            return .object([:])
        }
        await client.refresh()
        #expect(ComponentBindingSession(client: client, revision: 4, item: retired, entry: connector,
                                        kind: "connector", existing: row) == nil)
        let stale = try #require(RetiredBindingShutdown(client: client, item: retired, binding: row, revision: 4))
        client.invalidate()
        await client.refresh()
        do { try await stale.perform(); Issue.record("An old confirmation survived reconnection") }
        catch ServerError.response(409, _) {}
        #expect(writes.isEmpty)
        let fresh = try #require(RetiredBindingShutdown(client: client, item: retired, binding: row, revision: 4))
        try await fresh.perform()
        #expect(writes == [original.updating("enabled", .bool(false))])
        let stopped = try #require(client.bindings.first)
        #expect(RetiredBindingShutdown(client: client, item: retired, binding: stopped, revision: 5) == nil)
        do { try await fresh.perform(); Issue.record("Repeated a completed turn-off") }
        catch ServerError.response(409, _) {}
        #expect(writes.count == 1)
    }

    @MainActor @Test func oldHostGetsNoNewGrantsFromStaleEditors() async throws {
        let retired = item.updating("repositoryID", .number(1499018457))
        let catalog = JSON.object(["revision": .number(9), "installations": .array([retired]),
            "activationVersion": .number(1), "featureSwitchVersion": .number(1), "areaEnabled": .bool(true),
            "memberships": .bool(true), "workspaceID": .string(workspace.uuidString)])
        var actions = [String]()
        let client = ComponentClient(area: UUID()) { fields in
            let action = JSON.object(fields).text("action")
            actions.append(action)
            return action == "catalog" ? catalog : .object([:])
        }
        await client.refresh()
        #expect(client.supportsActivation)
        #expect(!client.permitsActivation(retired, intent: .object([:])))
        let fields: [String: JSON] = ["installation": .string(retired.fieldID)]
        for action in ["join", "activationPreview", "activate", "bind", "install", "policy"] {
            let payload = action == "bind" ? ["binding": JSON.object(fields)] : fields
            do {
                _ = try await client.request(action, payload)
                Issue.record("Unexpected grant requested")
            } catch ServerError.response(409, _) {}
        }
        for action in ["activationReceipt", "page", "remove", "leave", "uninstall"] {
            _ = try await client.request(action, fields)
        }
        #expect(actions == ["catalog", "activationReceipt", "page", "remove", "leave", "uninstall"])
    }

    @Test func requestDependsOnPairedServerSelectionAndNumericSource() throws {
        let fork = item.updating("official",.bool(false)).updating("ownerID", .number(456))
        #expect(OfficialInstallRequest.installed(fork) == nil)
        #expect(OfficialInstallRequest.installed(item.updating("source",.string("local"))) == nil)
        let install = try OfficialReview(index:index("installable"),target:target,device:device, installations:[fork],revision:9)
        #expect(install.request?["catalogEntry"] == entry)
        #expect(install.request?["installation"] == nil)
        #expect(install.request?["delivery"] == .string("registry"))
        #expect(install.request?["workspaceID"] == .string(workspace.uuidString))
        #expect(install.request?["deviceID"] == .string(device.uuidString))
        #expect(install.request?["catalogRevision"] == .number(2))
        #expect(install.request?["registryVersion"] == .number(2))
        for channel: JSON? in [nil, .number(1), .number(3)] {
            let old = try OfficialReview(index:index("installable").updating("registryVersion", channel),
                                         target:target,device:device,installations:[],revision:9)
            #expect(old.status == "incompatible" && old.request == nil)
        }
        for status in ["available","repair"] {
            let choice = try #require(OfficialInstallRequest.installed(item))
            let update = try OfficialReview(index:index(status), target:choice,device:device,installations:[fork,item],revision:9)
            #expect(update.request?["installation"] == item["id"])
            #expect(update.request?["generation"] == item["generation"])
            let wrong = try OfficialReview(index:index(status),target:choice,device:device,
                                           installations:[item.updating("repositoryID",.number(999))],revision:9)
            #expect(wrong.status == "blocked" && wrong.request == nil)
        }
    }

    @Test func offlineOrLegacyOrChangedTargetsCannotConfirm() throws {
        let offline = try OfficialReview(index:index("installable",cached:true),target:target,device:device,installations:[],revision:9)
        #expect(offline.status == "offline" && offline.request == nil)
        let missing = index("installable").updating("entries", .array([]))
        #expect(try OfficialReview(index:missing,target:target,device:device,installations:[],revision:9).status == "unlisted")
        #expect(try OfficialReview(index:missing,target:target,device:device,installations:[item],revision:9).status == "withdrawn")
        for status in ["incompatible","installed","blocked","unknown"] {
            #expect(try OfficialReview(index:index(status),target:target,device:device,installations:[item],revision:9).request == nil)
        }
        let wrong = OfficialInstallRequest(id:"library",version:"0.8.0")
        #expect(try OfficialReview(index:index("installable"),target:wrong,device:device,installations:[],revision:9).request == nil)
        for field in ["workspaceID","deviceID","catalogRevision","cached","revision","selections"] {
            #expect(throws: (any Error).self) {
                try OfficialReview(index:index("installable").updating(field,nil),target:target,device:device,installations:[],revision:9)
            }
        }
        #expect(throws:(any Error).self) {
            try OfficialReview(index:index("installable"),target:target,device:UUID(),installations:[],revision:9)
        }
    }
}

extension OfficialInstallTests {
    private var activeItem: JSON {
        item.updating("digest", entry["digest"])
            .updating("manifest", item["manifest"]?.updating("version", entry["version"]))
    }

    private func catalog(_ items: [JSON], revision: Int = 9) -> JSON {
        .object(["revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                 "memberships": .bool(true), "installations": .array(items)])
    }

    @Test func pinBindsCatalogRevisionAndBothVersionsAcrossTheSheetBoundary() throws {
        let source = index("available")
        let prior = item.updating("digest", .string(String(repeating: "b", count: 64)))
            .updating("manifest", item["manifest"]?.updating("version", .string("0.9.0")))
        let pin = try #require(OfficialInstallRequest.pinned(entry: entry, index: source, installation: prior))
        #expect(OfficialInstallRequest.pinned(entry: entry, index: source, installation: nil) == nil)
        #expect(OfficialInstallRequest.pinned(entry: entry, index: source, installation: prior.updating("official", .bool(false))) == nil)
        #expect(try OfficialReview(index:source, target:pin, device:device, installations:[prior], revision:9).status == "available")
        for stale in [
            source.updating("catalogRevision", .number(3)), source.updating("revision", .number(10)),
            source.updating("workspaceID", .string(UUID().uuidString)), source.updating("entries", .array([])),
            source.updating("entries", .array([entry.updating("digest", .string(String(repeating: "b", count: 64)))])),
            source.updating("entries", .array([entry.updating("version", .string("1.1.0"))])),
            source.updating("cached", .bool(true))
        ] {
            #expect(throws: OfficialInstallError.self) {
                try OfficialReview(index:stale, target:pin, device:device, installations:[prior],
                                   revision:stale["revision"]?.intValue ?? 0)
            }
        }
        for stale in [
            prior.updating("generation", .string(UUID().uuidString)), prior.updating("digest", entry["digest"]),
            prior.updating("manifest", activeItem["manifest"])
        ] {
            #expect(throws: OfficialInstallError.self) {
                try OfficialReview(index:source, target:pin, device:device, installations:[stale], revision:9)
            }
        }
    }

    @Test func receiptRequiresExactNewGenerationAndVerifiedCurrentOrigin() throws {
        let review = try OfficialReview(index:index("available"), target:target, device:device, installations:[item], revision:9)
        let updated = activeItem.updating("generation", .string(UUID().uuidString))
        let receipt = JSON.object(["installation": .string(installation.uuidString), "generation": try #require(updated["generation"])])
        let valid = catalog([updated], revision:10)
        #expect(review.verifiedInstallation(receipt, catalog:valid) == updated)
        for malformed in [
            valid.updating("workspaceID", .string(UUID().uuidString)), valid.updating("memberships", nil),
            catalog([updated, updated]), catalog([updated.updating("invalid", .bool(true))]),
            catalog([updated.updating("official", .bool(false))]), catalog([updated.updating("ownerID", .number(1))]),
            catalog([updated.updating("repositoryID", .number(2))]), catalog([updated.updating("digest", nil)]),
            catalog([updated.updating("manifest", item["manifest"])]), catalog([activeItem])
        ] {
            #expect(review.verifiedInstallation(receipt, catalog:malformed) == nil)
        }
        let other = JSON.string(UUID().uuidString)
        #expect(review.verifiedInstallation(receipt.updating("installation", other),
                                            catalog:catalog([updated.updating("id", other)])) == nil)
        #expect(review.verifiedInstallation(receipt.updating("generation", activeItem["generation"]),
                                            catalog:catalog([activeItem])) == nil)
    }

    @MainActor @Test func preflightRefusesWithdrawalOfflineStaleSessionAndConcurrentUpdate() async throws {
        let initial = index("installable")
        let review = try OfficialReview(index:initial, target:target, device:device, installations:[], revision:9)
        for stale in [initial.updating("entries", .array([])), index("installable", cached:true),
                      initial.updating("revision", .number(10)), initial.updating("deviceID", .string(UUID().uuidString)),
                      initial.updating("catalogRevision", .number(4)), initial] {
            var reads = [String]()
            let client = ComponentClient(area:nil) { input in
                let action = input["action"]?.stringValue ?? ""
                reads.append(action)
                return action == "catalog" ? catalog([]) : stale
            }
            await client.refresh()
            let ticket = OfficialInstallTicket(review)
            await #expect(throws: OfficialInstallError.self) {
                try await ticket.submit(using:client) { stale != initial || reads.count == 1 }
            }
            #expect(reads == ["catalog", "index"])
        }
    }

    @MainActor @Test func confirmationIsSingleUseEvenIfTheWriteReplyIsLost() async throws {
        let initial = index("installable")
        let review = try OfficialReview(index:initial, target:target, device:device, installations:[], revision:9)
        for lost in [false, true] {
            var calls = [String]()
            let client = ComponentClient(area:nil) { input in
                let action = input["action"]?.stringValue ?? ""
                calls.append(action)
                switch action {
                case "catalog": return calls.contains("install") ? catalog([activeItem], revision:10) : catalog([])
                case "index": return initial
                case "install":
                    #expect(input["catalogEntry"] == entry && input["delivery"] == .string("registry"))
                    #expect(input["area"] == nil && input["enabled"] == nil && input["installation"] == nil)
                    if lost { throw ServerError.invalidResponse }
                    return .object(["installation": .string(installation.uuidString), "generation": .string(generation.uuidString)])
                default: throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            let ticket = OfficialInstallTicket(review)
            #expect(calls == ["catalog"])
            if lost {
                await #expect(throws: ServerError.self) { try await ticket.submit(using:client) { true } }
            } else {
                let result = try await ticket.submit(using:client) { true }
                #expect(result == activeItem)
                let receipt = try #require(ticket.verifiedReceipt)
                let setup = try #require(ComponentSetupTarget.resolve(receipt, in: client.installations, device: device, reset: 2))
                #expect(setup.id == installation && setup.generation == generation)
            }
            #expect((ticket.verifiedReceipt == nil) == lost)
            await #expect(throws: OfficialInstallError.self) { try await ticket.submit(using:client) { true } }
            #expect(calls == ["catalog", "index", "install", "catalog"])
            #expect(client.installations == [activeItem])
        }
    }

    @Test func detectsChangedOutboundTargetAndRemovedOperationsWithoutSurfacingPaths() throws {
        let op = JSON.object(["id": .string("get"), "effects": .array([.string("read"), .string("outbound")]),
                              "execution": .object(["adapter": .string("http"), "url": .string("https://old.example.test/private")])])
        let previous = item.updating("connectors", .object(["api": .object([
            "operations": .array([op, op.updating("id", .string("search"))])])]))
        let projected = JSON.object(["operation": .string("get"), "effects": try #require(op["effects"]),
                                     "adapter": .string("http"), "connector": .string("api"),
                                     "resources": .array([]), "destination": .string("https://old.example.test")])
        let unchanged = try #require(OfficialCapabilityChanges(installed:previous, proposed:[projected]))
        #expect(unchanged.changed.isEmpty && unchanged.removed == ["api.search"])
        let next = projected.updating("destination", .string("https://new.example.test"))
        let change = try #require(OfficialCapabilityChanges(installed:previous, proposed:[next]))
        #expect(change.changed == ["api.get"])
        #expect(OfficialCapabilityChanges(installed:previous.updating("invalid", .bool(true)), proposed:[next]) == nil)
    }
}
