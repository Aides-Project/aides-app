import AidesCore
import Foundation
import ImageIO
import Testing
@testable import AidesDesktop

@MainActor final class MediaFixture {
    typealias Payload = ComponentClient.Payload
    let media = CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)), useSeed: false)
    let device = UUID().uuidString
    var stamp = "2026-12-25T12:00:00Z"
    var artwork: ComponentJSON?
    var files: ComponentJSON?
    var receipt = 1
    let workspace = UUID().uuidString
    let installation = UUID().uuidString
    let generation = UUID().uuidString
    let identity: ComponentJSON = .object([
        "id": .string("calendar"), "version": .string("1.2.3"), "minAidesVersion": .string("0.8.0"),
        "ownerID": .number(368857922), "repositoryID": .number(111),
        "digest": .string(String(repeating:"a", count:64)), "commit": .string(String(repeating:"b", count:40))
    ])
    // Transparent 72×72 RGBA test bitmap, with only IHDR, IDAT and IEND chunks.
    let png = "iVBORw0KGgoAAAANSUhEUgAAAEgAAABICAYAAABV7bNHAAAAK0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAAAAAAAAAAAAAAAAAAAAPgxRSAABHLYB8AAAAABJRU5ErkJggg=="
    var requests = [Payload]()
    var corrupt = false
    var delay: Duration = .zero
    var cancellations = 0
    var active = 0
    var peak = 0
    var hold = false
    var held = [CheckedContinuation<Void, Never>]()

    var signed: ComponentJSON {
        identity.updating("repository", .string("Aides-Project/comp-calendar"))
    }
    var package: ComponentJSON {
        signed.updating("id", .string(installation)).updating("generation", .string(generation))
            .updating("official", .bool(true)).updating("source", .string("github")).updating("manifest", identity)
    }
    var catalog: ComponentJSON {
        let selection = ComponentJSON.object(["status": .string("installed"),
            "installation": .string(installation), "generation": .string(generation)])
        return .object(["entries": .array([signed]), "workspaceID": .string(workspace),
                        "centerVersion": .number(1), "deviceID": .string(device), "catalogRevision": .number(1),
                        "selections": .object(["calendar": selection])])
    }
    var file: ComponentJSON {
        let data = Data(base64Encoded: png)!
        let hash = LocalImport.digest(data)
        return .object(["path": .string("/component-center/v1/assets/" + hash + ".png"), "sha256": .string(hash),
                        "bytes": .number(Double(data.count)), "width": .number(72), "height": .number(72), "scale": .number(1)])
    }
    var projected: ComponentJSON {
        let key = String(repeating:"d", count:64)
        let detail: ComponentJSON = .object(["path": .string("/component-center/v1/details/" + key + ".json"),
                                              "sha256": .string(key), "bytes": .number(200)])
        return identity.updating("detail", detail).updating("assets", .object(["color": .array([file])]))
    }
    lazy var index = ComponentJSON.object([
        "schemaVersion": .number(1), "locale": .string("en"),
        "entries": .array([projected, projected.updating("id", .string("pending"))]),
        "daily": .array([.string("pending"), .string("calendar")]),
        "features": .array([.object(["id": .string("pending")])]),
        "topics": .array([.object(["members": .array([.string("calendar"), .string("pending")]),
                                   "imageID": .string("pending")])])
    ])
    lazy var detail = identity.updating("schemaVersion", .number(1)).updating("locale", .string("en"))
    lazy var client = ComponentClient(area: nil, project: nil) { [unowned self] payload in
        try await self.receive(payload)
    }

    private func receive(_ payload: Payload) async throws -> ComponentJSON {
        requests.append(payload)
        #expect(payload["action"] == .string("center"))
        let content: ComponentJSON
        switch payload["kind"]?.stringValue {
        case "index": content = index
        case "artworkIndex":
            guard let artwork else { throw ServerError.invalidResponse }
            content = artwork
        case "artworkAsset", "asset":
            if let digest = payload["sha256"]?.stringValue, let file = files?[digest] {
                content = file
            } else if payload["kind"] == .string("artworkAsset") {
                content = .string("AAAA")
            } else {
                content = .string(corrupt ? "AAAA" + png.dropFirst(4) : png)
            }
        case "detail": content = detail
        default: throw ServerError.invalidResponse
        }
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        if hold { await withCheckedContinuation { held.append($0) } }
        if delay > .zero {
            do { try await Task.sleep(for: delay) }
            catch { cancellations += 1; throw error }
        }
        return .object(["content": content, "cached": .bool(true), "checkedAt": .string(stamp),
                        "catalogRevision": .number(Double(receipt)), "workspaceID": .string(workspace)])
    }

    func load(_ override: ComponentJSON? = nil) async {
        await media.load(client: client, catalog: override ?? catalog, locale: "en")
    }

    func image(_ reference: ImageReference) async -> CGImage? {
        await media.pipeline.load(reference, from: media)
    }

    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Media task did not reach expected state")
    }
}

@MainActor struct CenterMediaTests {
    @Test(arguments: [1, 2])
    func listingWarmsOnlyAuthorizedLocalColorIconsAtDisplayScale(scale: Int) async throws {
        let f = MediaFixture()
        let seed = try #require(await CenterSeed.load(locale: "en"))
        let rows = seed.index.items("entries").map {
            $0.updating("repository", .string("Aides-Project/comp-" + $0.fieldID))
        }
        let entries = Array(rows.reversed().dropLast())
        let catalog = f.catalog.updating("entries", .array(entries))
        let pipeline = ImagePipeline(store: ImageStore(directory: nil))
        let media = CenterMedia(pipeline: pipeline)
        await media.prepare(locale: "en")
        #expect(media.listingIcons(scale: scale).isEmpty)
        await media.bind(client: f.client, catalog: catalog, locale: "en", scale: scale, preloadDiscovery: false)
        let icons = media.listingIcons(scale: scale)
        #expect(icons.allSatisfy { pipeline.peek($0, from: media) == nil })

        // Before catalog publication, even a reversed signed order must be
        // ready for direct list entry and immediate navigation from Discover.
        await media.bind(client: f.client, catalog: catalog, locale: "en", scale: scale)
        #expect(icons.prefix(30).allSatisfy { pipeline.peek($0, from: media) != nil })
        #expect(icons.map(\.resource) == entries.prefix(48).map(\.fieldID))
        #expect(icons.allSatisfy { $0.kind == "color" && $0.scale == scale })
        pipeline.clearMemory()
        let stopped = Task { @MainActor in await media.warmListingIcons(icons) }
        stopped.cancel()
        await stopped.value
        #expect(icons.allSatisfy { pipeline.peek($0, from: media) == nil })
        await media.warmListingIcons(icons)
        #expect(icons.allSatisfy { pipeline.peek($0, from: media) != nil })
        f.client.invalidate()
        #expect(media.listingIcons(scale: scale).isEmpty)
        #expect(icons.allSatisfy { pipeline.peek($0, from: media) == nil })
        #expect(f.requests.isEmpty)
    }

    @Test func listingDoesNotDownloadMissingOrUnmatchedIcons() async {
        let f = MediaFixture()
        await f.load()
        let icons = f.media.listingIcons(scale: 1)
        #expect(icons.map(\.resource) == ["calendar"])
        #expect(f.media.listingIcons(scale: 2).isEmpty)
        await f.media.warmListingIcons(icons)
        #expect(icons.allSatisfy { f.media.pipeline.peek($0, from: f.media) == nil })
        #expect(f.requests.map { $0["kind"] } == [.string("index")])
    }

    @Test(arguments: [false, true])
    func packagedArtSurvivesPNGOnlyAndUnavailableMappings(modern: Bool) async throws {
        let f = MediaFixture()
        let loaded = await CenterSeed.load(locale: "en")
        let seed = try #require(loaded)
        f.index = seed.index
        f.stamp = ISO8601DateFormatter().string(from: Date())
        let entries = seed.index.items("entries").map { $0.updating("repository", .string("Aides-Project/comp-" + $0.fieldID)) }
        guard !entries.isEmpty else { return } // All recommendations may be withdrawn.
        let catalog = f.catalog.updating("entries", .array(entries)).updating("artworkVersion", modern ? .number(1) : nil)
        let pipeline = ImagePipeline(store: ImageStore(directory: nil))
        let media = CenterMedia(pipeline: pipeline)
        await media.prepare(locale: "en")
        await media.bind(client: f.client, catalog: catalog, locale: "en", scale: 1)
        #expect(f.requests.isEmpty)
        var visible = seed.index.items("topics").prefix(4).map { ($0.text("imageID"), "illustration") }
        if let feature = seed.index.items("features").first { visible.append((feature.fieldID, "banner")) }
        var cold = [ImageReference]()
        for (id, kind) in visible where !id.isEmpty {
            let entry = try #require(entries.first { $0.fieldID == id })
            let file = try #require(media.references(for: entry, kind: kind, scale: 1).first)
            let derived = seed.artwork?.file(png: file.original, kind: kind, scale: 1)
            #expect(file.format == (derived == nil ? .png : .webp))
            #expect(pipeline.peek(file, from: media) != nil)
            cold.append(file)
        }
        await media.refresh() // Fixture rejects artworkIndex when advertised.
        for file in cold {
            #expect(pipeline.peek(file, from: media) != nil)
            if file.format == .webp { #expect(await media.fetch(file) == nil) }
        }
        media.reset()
        await media.load(client: f.client, catalog: catalog, locale: "en")
        for file in cold {
            let entry = entries.first { $0.fieldID == file.resource }
            let next = try #require(media.references(for: entry, kind: file.kind, scale: 1).first)
            #expect(next.scope != file.scope && next.cacheKey == file.cacheKey)
            #expect(pipeline.peek(next, from: media) != nil)
        }
        #expect(f.requests.compactMap { $0["kind"]?.stringValue } == (modern ? ["index", "artworkIndex"] : ["index"]))
    }

    @Test func legacyHostAndMismatchedEntriesDoNotRequestResources() async {
        let f = MediaFixture()
        await f.load(f.catalog.updating("centerVersion", nil))
        await f.load(f.catalog.updating("centerVersion", .number(2)))
        #expect(f.requests.isEmpty && f.media.index == nil && !f.media.failed)
        await f.load()
        #expect(f.media.cached && f.media.checkedAt == "2026-12-25T12:00:00Z")
        #expect(f.media.index?.items("entries") == [f.projected])
        #expect(f.media.index?.strings("daily") == ["calendar"])
        #expect(f.media.index?.items("features") == [])
        #expect(f.media.index?.items("topics").first?.strings("members") == ["calendar"])
        #expect(f.media.index?.items("topics").first?.text("imageID") == "")
        #expect(f.requests == [["action": .string("center"), "kind": .string("index"),
                                "locale": .string("en"), "workspaceID": .string(f.workspace)]])
        for key in ["id","ownerID","repositoryID","commit","digest","version","minAidesVersion"] {
            let stale = f.signed.updating(key, .string("different"))
            #expect(!f.media.hasArt(for: stale, kind: "color"))
            #expect(await f.media.detail(for: stale) == nil)
        }
        #expect(f.requests.count == 1)
        f.index = f.index.updating("locale", .string("zh"))
        await f.load()
        #expect(f.media.index != nil && f.media.failed)
        #expect(f.media.index?.text("locale") == "en")
    }

    @Test func verifiedReviewHasItsOwnWarmFirstFrameWithoutNetworkOrParentScope() async throws {
        let f = MediaFixture()
        let locale = ccText("en", "zh")
        let device = try #require(UUID(uuidString: f.device))
        let host = ComponentUpdateHost(workspace: UUID(uuidString: f.workspace), device: device, address: "local", reset: 1)
        let index = f.catalog.updating("revision", .number(7)).updating("schemaVersion", .number(1))
            .updating("registryVersion", .number(2)).updating("cached", .bool(false))
            .updating("selections", .object(["calendar": .object(["status": .string("installable")])]))
        f.index = f.index.updating("locale", .string(locale))
        f.stamp = ISO8601DateFormatter().string(from: Date())
        await f.media.load(client: f.client, catalog: index, locale: locale)
        let parent = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(parent) != nil)

        var actions = [String]()
        let client = ComponentClient(area: nil) { payload in
            let action = payload["action"]?.stringValue ?? ""
            actions.append(action)
            guard action == "catalog" else { throw ServerError.invalidResponse }
            return .object(["workspaceID": .string(f.workspace), "memberships": .bool(true),
                            "revision": .number(7), "installations": .array([])])
        }
        await client.refresh()
        let review = try OfficialReview(index: index, target: .init(id: "calendar"), device: device,
                                        installations: [], revision: 7)
        let ticket = OfficialInstallTicket(review)
        let request = try #require(OfficialArtworkRequest(ticket: ticket, installed: nil, client: client, host: host))
        let sheet = CenterMedia(pipeline: f.media.pipeline, useSeed: false)
        defer { sheet.reset(); f.media.reset() }
        await request.prepareReview(client: client, media: sheet, entry: review.entry, scale: 1) { nil }
        #expect(sheet.index == nil)
        await request.prepareReview(client: client, media: sheet, entry: review.entry, scale: 1) { host }
        // Before SwiftUI starts the refresh task, body must already see authorized pixels.
        let first = try #require(sheet.references(for: review.artworkEntry(in: client.catalog),
                                                  kind: "color", scale: 1).first)
        #expect(first.scope != parent.scope && !sheet.allows(parent) && !f.media.allows(first))
        #expect(sheet.pipeline.peek(first, from: sheet) != nil)
        #expect(actions == ["catalog"])
        await request.load(client: client, media: sheet, scale: 1) { host }
        #expect(sheet.allows(first) && !sheet.loading)
        #expect(actions == ["catalog"])
        #expect(f.requests.compactMap { $0["kind"]?.stringValue } == ["index", "asset"])
        client.invalidate()
        #expect(sheet.pipeline.peek(first, from: sheet) == nil)
        #expect(f.media.pipeline.peek(parent, from: f.media) != nil)
    }

    @Test func coldDeepLinkRebindsArtworkToVerifiedInstallationBeforeCenterResumes() async throws {
        let f = MediaFixture()
        let device = try #require(UUID(uuidString: f.device))
        let host = ComponentUpdateHost(workspace: UUID(uuidString: f.workspace), device: device, address: "local", reset: 1)
        let target = try #require(OfficialInstallRequest.link(URL(string: "aides://install/calendar")!))
        let before = f.catalog.updating("revision", .number(7)).updating("schemaVersion", .number(1))
            .updating("registryVersion", .number(2)).updating("cached", .bool(false))
            .updating("selections", .object(["calendar": .object(["status": .string("installable")])]))
        let after = before.updating("revision", .number(8)).updating("selections", f.catalog["selections"])
        let receipt = try #require(after["selections"]?["calendar"])
        f.index = f.index.updating("locale", .string(ccText("en", "zh")))
        f.stamp = ISO8601DateFormatter().string(from: Date())
        var wrote = false
        var actions = [String]()
        let client = ComponentClient(area: nil) { payload in
            let action = payload["action"]?.stringValue ?? ""
            if action == "center" { return try await f.client.request("center", payload) }
            actions.append(action)
            switch action {
            case "catalog":
                return .object(["workspaceID": .string(f.workspace), "memberships": .bool(true),
                                "revision": .number(wrote ? 8 : 7), "installations": .array(wrote ? [f.package] : [])])
            case "index": return wrote ? after : before
            case "install":
                #expect(payload["catalogEntry"] == f.signed && payload["area"] == nil)
                wrote = true
                return receipt
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        #expect(ComponentArtworkRequest(client: client, host: host) == nil)
        let index = try await client.request("index")
        let review = try OfficialReview(index: index, target: target, device: device, installations: [], revision: 7)
        let ticket = OfficialInstallTicket(review)
        let initial = try #require(OfficialArtworkRequest(ticket: ticket, installed: nil, client: client, host: host))
        await initial.prepareReview(client: client, media: f.media, entry: review.entry, scale: 1) { host }
        #expect(f.requests.isEmpty && actions == ["catalog", "index"])
        await initial.load(client: client, media: f.media, scale: 1) { host }
        let first = try #require(f.media.references(for: review.artworkEntry(in: client.catalog),
                                                    kind: "color", scale: 1).first)
        #expect(await f.image(first) != nil)
        #expect(f.media.entry(for: f.package) == nil)
        #expect(actions == ["catalog", "index"])

        let row = try await ticket.submit(using: client) { true }
        #expect(!f.media.allows(first))
        let setup = try #require(ComponentSetupTarget(row, device: device, reset: 1))
        let request = try #require(OfficialArtworkRequest(ticket: ticket, installed: setup, client: client, host: host))
        #expect(request != initial)
        for key in ["id", "generation"] {
            let changed = row.updating(key, .string(UUID().uuidString))
            let other = try #require(ComponentSetupTarget(changed, device: device, reset: 1))
            #expect(OfficialArtworkRequest(ticket: ticket, installed: other, client: client, host: host) == nil)
        }
        await request.load(client: client, media: f.media, scale: 1) { host }
        let installed = f.media.entry(forInstallation: setup.id.uuidString, generation: setup.generation.uuidString)
        #expect(installed == f.signed)
        let second = try #require(f.media.references(for: installed, kind: "color", scale: 1).first)
        #expect(first.scope != second.scope)
        #expect(f.media.pipeline.peek(first, from: f.media) == nil)
        #expect(f.media.pipeline.peek(second, from: f.media) != nil)
        #expect(actions == ["catalog", "index", "index", "install", "catalog", "index"])
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 1)
        client.invalidate()
        #expect(!f.media.allows(second))
        #expect(OfficialArtworkRequest(ticket: ticket, installed: setup, client: client, host: host) == nil)
    }

    @Test func onlyMatchedOfficialInstallationAndCurrentEpochMayDisplayArt() async {
        let f = MediaFixture()
        await f.load()
        #expect(f.media.entry(for: f.package) == f.signed)
        #expect(f.media.entry(forInstallation: f.installation) == f.signed)
        #expect(f.media.entry(for: f.package.updating("official", .bool(false))) == nil)
        #expect(f.media.entry(for: f.package.updating("invalid", .bool(true))) == nil)
        #expect(f.media.entry(for: f.package.updating("repositoryID", .number(222))) == nil)
        #expect(f.media.entry(for: f.package.updating("generation", .string(UUID().uuidString))) == nil)
        f.client.invalidate()
        #expect(f.media.index == nil && f.media.entry(for: f.package) == nil)
        #expect(!f.media.hasArt(for: f.signed, kind: "color"))
    }

    @Test func detailBoundToLanguageReleaseAndOfficialLinks() async throws {
        let f = MediaFixture()
        await f.load()
        let valid = f.detail
        for key in ["id","locale","ownerID","repositoryID","commit","digest","version","minAidesVersion"] {
            f.detail = valid.updating(key, .string("wrong"))
            #expect(await f.media.detail(for: f.signed) == nil)
        }
        let url = "https://github.com/Aides-Project/comp-calendar/releases/tag/v1.2.3"
        let releases: [ComponentJSON] = [.object(["version": .string("1.2.3"), "releaseURL": .string(url)]),
                                         .object(["version": .string("1.2.2"), "releaseURL": .string(url)])]
        f.detail = valid.updating("history", .array(releases))
        let result = await f.media.detail(for: f.signed)
        #expect(result?.items("history").map { $0.text("releaseURL") } == [url, ""])
        let count = f.requests.count
        #expect(await f.media.detail(for: f.signed) == result)
        #expect(f.requests.count == count)
    }

    @Test func coalescedPNGReadCacheFallbackAndCorruption() async throws {
        let f = MediaFixture()
        await f.load()
        let asset = try #require(f.media.references(for: f.signed, kind: "color", scale: 2).first)
        #expect(asset.scale == 1)
        #expect(f.requests.count == 1)
        f.delay = .milliseconds(30)
        async let first = f.image(asset)
        async let second = f.image(asset)
        let pair = await (first, second)
        #expect(pair.0?.width == 72 && pair.1?.height == 72)
        #expect(await f.image(asset) != nil)
        #expect(f.requests.count == 2)
        #expect(f.requests.last?["sha256"] == f.file["sha256"])
        #expect(f.requests.last?["path"] == nil && f.requests.last?["url"] == nil)
        f.delay = .zero
        f.corrupt = true
        await f.load()
        #expect(await f.image(asset) != nil)
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 1)
        f.media.pipeline.clearMemory()
        await f.media.bind(client: f.client, catalog: f.catalog, locale: "en", force: true)
        await f.media.refresh()
        let next = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(next) == nil)
        let count = f.requests.count
        #expect(await f.image(next) == nil)
        #expect(f.requests.count == count)
        // A corrupt transfer cannot collapse the reserved geometry.
        #expect(f.media.hasArt(for: f.signed, kind: "color"))
        #expect(f.media.index != nil && !f.media.failed)
        for file in [f.file.updating("path", .string("https://invalid.test/icon.png")),
                     f.file.updating("bytes", .number(999999)), f.file.updating("height", .number(7000))] {
            #expect(CenterAsset(file, kind: "color", component: "calendar", session: UUID()) == nil)
        }
    }

    @Test func successfulDownloadCanReloadImmediatelyAfterMemoryPressure() async throws {
        let f = MediaFixture()
        await f.load()
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(file)?.width == 72)
        f.media.pipeline.clearMemory()
        #expect(await f.image(file)?.width == 72)
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 2)
    }

    @Test func interruptedDownloadCanRetryImmediately() async throws {
        let f = MediaFixture()
        await f.load()
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        f.delay = .seconds(5)
        let first = Task { await f.image(file) }
        try await f.waitFor { f.active == 1 }
        first.cancel()
        #expect(await first.value == nil)
        try await f.waitFor { f.cancellations == 1 }
        f.delay = .zero
        #expect(await f.image(file)?.width == 72)
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 2)
    }

    @Test func downloadFailuresBackOffUntilManualRefresh() async throws {
        let f = MediaFixture()
        await f.load()
        let file = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        f.receipt = 0
        #expect(await f.image(file) == nil)
        f.receipt = 1
        #expect(await f.image(file) == nil)
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 1)
        await f.media.bind(client: f.client, catalog: f.catalog, locale: "en", force: true)
        await f.media.refresh()
        #expect(await f.image(file)?.width == 72)
    }

    @Test func decodedSizeMismatchBacksOffEvenWithMatchingDigest() async throws {
        let f = MediaFixture()
        let descriptor = f.file.updating("width", .number(128)).updating("height", .number(128))
        let record = f.projected.updating("assets", .object(["illustration": .array([descriptor])]))
        f.index = f.index.updating("entries", .array([record]))
        await f.load()
        let file = try #require(f.media.references(for: f.signed, kind: "illustration", scale: 1).first)
        #expect(await f.image(file) == nil)
        #expect(await f.image(file) == nil)
        #expect(f.requests.filter { $0["kind"] == .string("asset") }.count == 1)
    }

    @Test func freshCopyIsReprojectedAndLateLayoutWaitsForNextVisit() async throws {
        let f = MediaFixture()
        f.stamp = ISO8601DateFormatter().string(from: Date())
        await f.load()
        #expect(f.media.layout == nil && f.media.index != nil)
        f.media.resumeLayout()
        #expect(f.media.layout?.strings("daily") == ["calendar"])
        let old = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        await f.load()
        #expect(f.requests.count == 1)
        #expect(f.media.permits(old))
        f.media.reset()
        await f.load()
        #expect(!f.media.permits(old))
        #expect(f.media.layout?.strings("daily") == ["calendar"])
        #expect(f.requests.count == 1)
        f.receipt = 0
        await f.media.bind(client: f.client, catalog: f.catalog, locale: "en", force: true)
        await f.media.refresh()
        #expect(f.media.failed && f.media.checkedAt == f.stamp && f.media.index != nil)
        await f.load(f.catalog.updating("deviceID", .string(UUID().uuidString)))
        #expect(f.media.index == nil && f.media.layout == nil)
        #expect(f.requests.count == 3)
        await f.load(f.catalog.updating("expiresAt", .string("2001-01-01T00:00:00Z")))
        #expect(f.media.index == nil && f.requests.count == 3)
    }

    @Test func languageSwitchKeepsVerifiedLayoutAndPixelsUntilReplacement() async throws {
        let f = MediaFixture()
        f.stamp = ISO8601DateFormatter().string(from: Date())
        await f.load()
        f.media.resumeLayout()
        let old = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(old) != nil)
        #expect(await f.media.detail(for: f.signed)?.text("locale") == "en")

        // No local Chinese snapshot. The host may take several frames to respond.
        f.index = f.index.updating("locale", .string("zh"))
        f.detail = f.detail.updating("locale", .string("zh"))
        f.hold = true
        let change = Task { await f.media.load(client: f.client, catalog: f.catalog, locale: "zh") }
        try await f.waitFor { f.held.count == 1 }
        #expect(f.requests.last?["locale"] == .string("zh"))
        #expect(f.media.index?.text("locale") == "en")
        #expect(f.media.layout?.strings("daily") == ["calendar"])
        #expect(f.media.pipeline.peek(old, from: f.media) != nil)
        f.hold = false
        f.held.forEach { $0.resume() }
        await change.value
        #expect(f.media.index?.text("locale") == "zh")
        #expect(f.media.layout?.text("locale") == "zh")
        #expect(await f.media.detail(for: f.signed)?.text("locale") == "zh")

        // Switching back uses the English copy and the same decoded public pixels.
        let count = f.requests.count
        await f.load()
        #expect(f.media.index?.text("locale") == "en")
        #expect(f.media.layout?.text("locale") == "en")
        #expect(f.media.pipeline.peek(old, from: f.media) != nil)
        #expect(f.requests.count == count)
    }

    @Test func languageSwitchCannotExtendOrRestoreRevokedAccess() async throws {
        let f = MediaFixture()
        await f.load()
        f.media.resumeLayout()
        let old = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        #expect(await f.image(old) != nil)
        f.index = f.index.updating("locale", .string("zh"))
        f.hold = true
        let change = Task { await f.media.load(client: f.client, catalog: f.catalog, locale: "zh") }
        try await f.waitFor { f.held.count == 1 }
        f.client.invalidate()
        #expect(f.media.layout == nil && f.media.pipeline.peek(old, from: f.media) == nil)
        f.hold = false
        f.held.forEach { $0.resume() }
        await change.value
        #expect(f.media.index == nil && !f.media.permits(old))

        f.index = f.index.updating("locale", .string("en"))
        for changed in [f.catalog.updating("selections", .object([:])),
                        f.catalog.updating("expiresAt", .string("2001-01-01T00:00:00Z"))] {
            await f.load()
            let active = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
            await f.media.bind(client: f.client, catalog: changed, locale: "zh")
            #expect(f.media.index == nil && f.media.layout == nil && !f.media.permits(active))
        }
    }

    @Test func languageSwitchDoesNotPostponeExpiryWhileWaitingForHost() async throws {
        let f = MediaFixture()
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(2))
        let catalog = f.catalog.updating("expiresAt", .string(stamp))
        await f.load(catalog)
        f.media.resumeLayout()
        let old = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        let expiry = try #require(old.expiresAt)
        f.index = f.index.updating("locale", .string("zh"))
        f.hold = true
        let change = Task { await f.media.load(client: f.client, catalog: catalog, locale: "zh") }
        try await f.waitFor { f.held.count == 1 }
        #expect(f.media.layout != nil && f.media.permits(old))
        try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.05))
        #expect(f.media.layout == nil && !f.media.permits(old))
        f.hold = false
        f.held.forEach { $0.resume() }
        await change.value
        #expect(f.media.index == nil && f.media.layout == nil)
    }

    @Test func derivativeRequestsAreDigestBoundAndFallbackIsOrdered() async throws {
        let f = MediaFixture()
        let png = f.file.text("sha256")
        let digest = String(repeating: "e", count: 64)
        let file = f.file.updating("width", .number(128)).updating("height", .number(128))
        let larger = file.updating("width", .number(256)).updating("height", .number(256)).updating("scale", .number(2))
        let record = f.projected.updating("assets", .object(["illustration": .array([larger, file])]))
        f.index = f.index.updating("entries", .array([record]))
        let webp: ComponentJSON = .object(["png": .string(png), "kind": .string("illustration"),
            "role": .string("final"), "format": .string("webp"), "bytes": .number(123),
            "scale": .number(1), "width": .number(128), "height": .number(128), "sha256": .string(digest)])
        f.artwork = .object(["schemaVersion": .number(1), "entries": .array([webp]),
                             "center": .object(["en": .string(png), "zh": .string(png)])])
        let mapping = try CenterArtworkIndex(#require(f.artwork))
        func formats(_ bundled: [ComponentJSON]) async -> [ImageFormat] {
            let seed = CenterSeed(index: f.index.updating("entries", .array(bundled)), artwork: mapping)
            let projection = await CenterProjection.make(f.index, catalog: f.catalog, locale: "en",
                artwork: nil, seed: seed, scope: UUID(), expiry: nil)
            return projection?.candidates("calendar", kind: "illustration", scale: 1).map(\.format) ?? []
        }
        #expect(await formats([record]) == [.webp, .png, .png])
        #expect(await formats([record, record]) == [.png, .png])
        for key in ["id", "ownerID", "repositoryID", "commit", "digest", "version", "minAidesVersion"] {
            #expect(await formats([record.updating(key, .string("changed"))]) == [.png, .png])
        }
        let different = file.updating("bytes", .number(1))
        let stale = record.updating("assets", .object(["illustration": .array([different])]))
        #expect(await formats([stale]) == [.png, .png])
        await f.load()
        #expect(f.requests.count == 1)
        #expect(f.media.references(for: f.signed, kind: "illustration", scale: 1).allSatisfy { $0.format == .png })
        await f.load(f.catalog.updating("artworkVersion", .number(1)))
        let files = f.media.references(for: f.signed, kind: "illustration", scale: 1)
        #expect(files.map(\.format) == [.webp, .png, .png])
        #expect(files.map(\.scale) == [1, 1, 2])
        let fileToLoad = try #require(files.first)
        #expect(await f.image(fileToLoad) == nil)
        #expect(f.requests.last?["kind"] == .string("artworkAsset"))
        #expect(f.requests.last?["png"] == .string(png) && f.requests.last?["sha256"] == .string(digest))
        #expect(f.requests.last?["path"] == nil && f.requests.last?["url"] == nil)
        f.client.invalidate()
        #expect(!f.media.permits(fileToLoad) && f.media.layout == nil)
    }

    @Test func replacementKeepsVerifiedPixelsOnlyForTheSameOriginal() async throws {
        let f = MediaFixture()
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentArtwork/vectors.json")
        let vectors = try JSONDecoder().decode(ComponentJSON.self, from: Data(contentsOf: url))
        f.files = vectors["files"]
        let english = try #require(vectors["center"]?["en"]?.stringValue)
        let center = try JSONDecoder().decode(ComponentJSON.self, from: Data(english.utf8))
        let assets = try #require(center.items("entries").first?["assets"])
        let manifest = try CenterArtworkIndex(data: Data(vectors.text("valid").utf8)).content
        let illustration = try #require(manifest.items("entries").first { $0.text("kind") == "illustration" })
        let catalog = f.catalog.updating("artworkVersion", .number(1))
        let initial = f.projected.updating("assets", assets.updating("color", .array([f.file])))
        f.index = f.index.updating("entries", .array([initial]))
        f.artwork = manifest
        await f.load(catalog)
        let old = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        let prior = try #require(f.media.references(for: f.signed, kind: "illustration", scale: 1).first)
        #expect(prior.format == .webp)
        #expect(await f.image(old) != nil)
        #expect(await f.image(prior) != nil)

        // The icon changes originals while the illustration gets a new encoding.
        let next = f.projected.updating("assets", assets)
        f.index = f.index.updating("entries", .array([next]))
        let upgrade = illustration.updating("sha256", .string(String(repeating: "e", count: 64)))
        f.artwork = manifest.updating("entries", .array([upgrade]))
        await f.load(catalog)
        let files = f.media.references(for: f.signed, kind: "color", scale: 1)
        let replacement = try #require(files.first)
        #expect(files.count == 1 && replacement.original != old.original)
        #expect(!f.media.permits(old))
        #expect(f.media.pipeline.peek(old, from: f.media) == nil)
        #expect(await f.image(replacement) != nil)
        #expect(!f.media.references(for: f.signed, kind: "color", scale: 1).contains(old))
        #expect(f.media.pipeline.peek(old, from: f.media) == nil)
        #expect(f.media.references(for: f.signed, kind: "illustration", scale: 1).last == prior)
        #expect(f.media.pipeline.peek(prior, from: f.media) != nil)
        let count = f.requests.count
        #expect(await f.media.fetch(old) == nil)
        #expect(await f.image(old) == nil)
        #expect(await f.media.fetch(prior) == nil)
        #expect(f.requests.count == count)
        f.index = f.index.updating("entries", .array([]))
        await f.load(catalog)
        #expect(f.media.references(for: f.signed, kind: "color", scale: 1).isEmpty)
        #expect(f.media.pipeline.peek(replacement, from: f.media) == nil)
        #expect(!f.media.permits(prior))
    }

    @Test func immediateRetryWaitsForCancelledTransportWithoutBlockingOtherKeys() async throws {
        let f = MediaFixture()
        await f.load()
        let asset = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        f.hold = true
        let first = Task { await f.image(asset) }
        try await f.waitFor { f.held.count == 1 }
        first.cancel()
        #expect(await first.value == nil)
        let retry = Task { await f.image(asset) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.active == 1)
        let detail = Task { await f.media.detail(for: f.signed) }
        try await f.waitFor { f.requests.last?["kind"] == .string("detail") }
        #expect(f.active == 2 && f.requests.count == 3)
        f.hold = false
        f.held.forEach { $0.resume() }
        #expect(await retry.value != nil)
        #expect(await detail.value != nil)
        #expect(f.peak == 2 && f.requests.count == 4)
        #expect(f.requests.last?["kind"] == .string("asset"))
    }

    @Test func resetDoesNotReleaseDrainingTransportSlots() async throws {
        let f = MediaFixture()
        f.hold = true
        for n in 1...4 {
            let task = Task { await f.load() }
            try await f.waitFor { f.held.count == n }
            f.media.reset()
            await task.value
        }
        let current = Task { await f.load() }
        try await Task.sleep(for: .milliseconds(25))
        #expect(f.peak == 4 && f.requests.count == 4)
        f.hold = false
        f.held.forEach { $0.resume() }
        await current.value
        #expect(f.requests.count == 5 && f.peak == 4 && f.media.index != nil)
    }

    @Test func lastIndexConsumerCancelsAndDoesNotMarkFailure() async throws {
        let f = MediaFixture()
        await f.media.bind(client: f.client, catalog: f.catalog, locale: "en")
        f.delay = .seconds(5)
        let first = Task { await f.media.refresh() }
        let second = Task { await f.media.refresh() }
        try await f.waitFor { f.active == 1 }
        first.cancel()
        await first.value
        #expect(f.active == 1 && f.requests.count == 1)
        second.cancel()
        await second.value
        try await f.waitFor { f.cancellations == 1 }
        #expect(!f.media.failed && f.media.index == nil)
        f.delay = .zero
        await f.media.refresh()
        #expect(f.media.index != nil)
    }

    @Test func boundedRequestsAndRepeatedConsumers() async throws {
        let f = MediaFixture()
        let entries = (0..<9).map { f.signed.updating("id", .string("item" + String($0)))
            .updating("repository", .string("Aides-Project/comp-item" + String($0))) }
        let rows = entries.enumerated().map { i, entry -> ComponentJSON in
            let key = String(repeating: String(i), count: 64)
            let pointer = ComponentJSON.object(["sha256": .string(key), "bytes": .number(200),
                "path": .string("/component-center/v1/details/" + key + ".json")])
            return entry.updating("detail", pointer)
        }
        f.index = f.index.updating("entries", .array(rows))
        await f.load(f.catalog.updating("entries", .array(entries)))
        f.delay = .milliseconds(30)
        let consumers = (entries + entries).map { entry in Task { await f.media.detail(for: entry) } }
        for task in consumers { _ = await task.value }
        #expect(f.peak == 4)
        #expect(f.requests.count == 10)

        // A paired transport may take time to tear down after cancellation.
        // Queueing the next visible rows must not create unbounded requests.
        f.hold = true
        f.delay = .zero
        let pending = entries.prefix(4).map { entry in Task { await f.media.detail(for: entry) } }
        try await f.waitFor { f.held.count == 4 }
        for task in pending { task.cancel() }
        for task in pending { _ = await task.value }
        let newRow = Task { await f.media.detail(for: entries[4]) }
        try await Task.sleep(for: .milliseconds(10))
        #expect(f.peak == 4)
        f.hold = false
        for continuation in f.held { continuation.resume() }
        _ = await newRow.value
        #expect(f.requests.count == 15)
    }

    @Test func disappearingConsumersCancelInFlightRequestsAndResetClearsState() async throws {
        let f = MediaFixture()
        await f.load()
        let asset = try #require(f.media.references(for: f.signed, kind: "color", scale: 1).first)
        f.delay = .seconds(5)
        let task = Task { await f.image(asset) }
        try await f.waitFor { f.active == 1 }
        task.cancel()
        #expect(await task.value == nil)
        try await f.waitFor { f.cancellations == 1 }
        #expect(f.media.hasArt(for: f.signed, kind: "color"))
        let pending = Task { await f.media.detail(for: f.signed) }
        try await f.waitFor { f.active == 1 }
        f.media.reset()
        #expect(await pending.value == nil)
        try await f.waitFor { f.cancellations == 2 }
        #expect(f.media.index == nil)
    }
}
