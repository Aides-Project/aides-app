import AidesCore
import Foundation
import ImageIO
import Observation

/// A presentation snapshot has no authority to create an entry, select a version or
/// satisfy an install review. Only the authenticated catalog can do that.
@MainActor
@Observable
final class CenterMedia: ImageSource {
    private struct Location: Equatable {
        let host: ComponentUpdateHost?
        let workspace, device: UUID
        var locale: String
        let revision: Int
        let modern: Bool
    }

    // Memory only. Never reuse installation data, authorization, or an image
    // reference from a previous session. Project the copy again on every bind.
    private struct Copy {
        let location: Location
        let content: ComponentJSON
        let artwork: CenterArtworkIndex?
        let checkedAt: String
        var fresh: Bool {
            guard let stamp = ISO8601DateFormatter().date(from: checkedAt) else { return false }
            return (0..<300).contains(Date().timeIntervalSince(stamp))
        }
    }

    private static var recent = [Copy]()
    private var projection: CenterProjection?
    private var frozen: ComponentJSON?
    private var prior = [String: [ImageReference]]()
    var index: ComponentJSON? { valid ? projection?.index : nil }
    var layout: ComponentJSON? { valid ? frozen : nil }
    private(set) var cached = false
    private(set) var checkedAt = ""
    private(set) var failed = false
    private(set) var loading = false
    private(set) var retryID = UUID()

    private var catalog: ComponentJSON?
    private var location: Location?
    private var client: ComponentClient?
    private var epoch: UUID?
    private var expiry: Date?
    private var session = UUID()
    private var locale: String { location?.locale ?? "" }
    @ObservationIgnored private let requests = CenterRequests()
    @ObservationIgnored let pipeline: ImagePipeline
    @ObservationIgnored private let useSeed: Bool
    @ObservationIgnored private var seeds = [String: CenterSeed]()
    @ObservationIgnored private var details = [String: ComponentJSON]()
    @ObservationIgnored private var retryAfter = [ImageReference: ContinuousClock.Instant]()
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshID = UUID()
    @ObservationIgnored private var subscribers = [UUID: CheckedContinuation<Void, Never>]()
    @ObservationIgnored private var binding = UUID()
    @ObservationIgnored private var copy: Copy?
    @ObservationIgnored private var forceRefresh = false
    @ObservationIgnored var onCatalogAdvance: ((Int) -> Void)?

    init(pipeline: ImagePipeline = .shared, useSeed: Bool = true) {
        self.pipeline = pipeline
        self.useSeed = useSeed
    }

    private var valid: Bool {
        guard let client, let catalog, let location, client.epoch == epoch,
              expiry.map({ $0 > Date() }) ?? true, client.mediaHost?() == location.host else { return false }
        if let live = client.catalog {
            return live["workspaceID"] == catalog["workspaceID"] && live["revision"] == catalog["revision"]
        }
        return true
    }

    // A missing projection may simply be the result of a cancelled or failed
    // first index request. Retry it only under the original live binding.
    func isBound(to client: ComponentClient, catalog: ComponentJSON, locale: String) -> Bool {
        valid && self.client === client && self.locale == locale && self.catalog == catalog
    }

    func reset() {
        onCatalogAdvance = nil
        clearLanguage()
        session = UUID()
        binding = UUID()
        expiryTask?.cancel()
        expiryTask = nil
        projection = nil
        frozen = nil
        prior.removeAll()
        catalog = nil
        client = nil
        epoch = nil
        location = nil
        expiry = nil
    }

    private func clearLanguage() {
        retryID = UUID()
        endRefresh()
        requests.cancel()
        pipeline.invalidate(scope: session)
        copy = nil
        cached = false
        failed = false
        loading = false
        checkedAt = ""
        retryAfter.removeAll()
        details.removeAll()
    }

    // React even when no view is currently reading the catalog. Synchronous
    // permits() also checks the live scope before a lookup or a late response.
    private func observeBinding() {
        let token = session
        let current = withObservationTracking {
            valid
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.session == token else { return }
                self.observeBinding()
            }
        }
        if !current { reset() }
    }

    func prepare(locale: String, scale: Int = 2) async {
        guard useSeed, seeds[locale] == nil, ["en", "zh"].contains(locale), !Task.isCancelled else { return }
        // Read public descriptors in parallel with the catalog. Pixels are
        // looked up only after a matching live scope is available.
        seeds[locale] = await CenterSeed.load(locale: locale)
    }

    func bind(client: ComponentClient, catalog: ComponentJSON, locale: String,
              scale: Int = 2, force: Bool = false, preloadDiscovery: Bool = true) async {
        guard !Task.isCancelled else { return }
        let host = client.mediaHost?()
        let expiry = ISO8601DateFormatter().date(from: catalog.text("expiresAt"))
        guard catalog["centerVersion"]?.intValue == 1, ["zh", "en"].contains(locale),
              catalog["entries"]?.arrayValue != nil,
              let workspace = UUID(uuidString: catalog.text("workspaceID")),
              let device = UUID(uuidString: catalog.text("deviceID")),
              let revision = catalog["catalogRevision"]?.intValue, revision > 0,
              catalog["expiresAt"] == nil || (expiry ?? .distantPast) > Date(),
              client.mediaHost == nil || (host?.device == device && host?.workspace == workspace && expiry != nil),
              client.catalog == nil || (client.catalog?["workspaceID"] == catalog["workspaceID"] &&
                                        client.catalog?["revision"] == catalog["revision"]) else { reset(); return }
        let place = Location(host: host, workspace: workspace, device: device, locale: locale,
                             revision: revision, modern: catalog["artworkVersion"]?.intValue == 1)
        var localized = self.location
        localized?.locale = locale
        let sameScope = valid && self.client === client && localized == place && self.expiry == expiry &&
            self.catalog?["revision"] == catalog["revision"] && self.catalog?["entries"] == catalog["entries"] &&
            self.catalog?["selections"] == catalog["selections"]
        if !sameScope {
            reset()
            self.client = client
            self.catalog = catalog
            self.location = place
            self.epoch = client.epoch
            self.expiry = expiry
            observeBinding()
            if let expiry {
                let token = session
                expiryTask = Task { [weak self] in
                    while expiry > Date() {
                        do { try await Task.sleep(for: .seconds(min(86400, expiry.timeIntervalSinceNow))) }
                        catch { return }
                    }
                    if self?.session == token { self?.reset() }
                }
            }
        } else {
            // Keep the latest receipt even when only its cache metadata changed.
            if self.catalog != catalog { self.catalog = catalog }
            if self.locale != locale {
                // Retire language-specific requests and details, but keep the approved
                // layout and public pixels visible until the replacement is verified.
                clearLanguage()
                self.location = place
            }
        }
        let id = UUID()
        binding = id
        loading = true
        forceRefresh = force
        if force {
            retryID = UUID()
            retryAfter.removeAll()
        }
        if projection?.index.text("locale") != locale {
            let previous = Self.recent.first { $0.location == place }
            let seed = useSeed ? seeds[locale] : nil
            let content = previous?.content ?? seed?.index
            if let content {
                let current = await CenterProjection.make(content, catalog: catalog, locale: locale,
                    artwork: previous?.artwork, seed: seed, scope: session, expiry: expiry)
                guard id == binding, valid, !Task.isCancelled else { return }
                if let current, !current.records.isEmpty, copy == nil {
                    publish(current)
                    frozen = current.index
                    copy = previous
                    checkedAt = previous?.checkedAt ?? ""
                    cached = true
                }
            }
        }
        guard id == binding, valid, !Task.isCancelled else { return }
        if preloadDiscovery, let projection {
            // The center can open on All or switch there on the very first
            // Discover frame. Prepare up to three columns × ten rows in the
            // same local batch. The pipeline limits concurrent reads to four.
            var initial = projection.initialImages(scale: scale)
            let discovery = Set(initial.compactMap(\.first))
            for icon in listingIcons(scale: scale).prefix(30) where !discovery.contains(icon) {
                initial.append([icon])
            }
            await withTaskGroup(of: Void.self) { group in
                for choices in initial {
                    group.addTask { [self] in
                        for file in choices {
                            if Task.isCancelled { return }
                            if await pipeline.load(file, from: self, localOnly: true) != nil { return }
                        }
                    }
                }
            }
        }
    }

    // Follow the signed list order, using only matched, current-scale icons.
    // Bound speculative work even if the catalog grows. At 2× these 48 RGBA
    // icons total about 3.8 MiB within the pipeline's existing LRU budget.
    func listingIcons(scale: Int) -> [ImageReference] {
        guard valid, let catalog, let projection else { return [] }
        return catalog.items("entries").prefix(48).compactMap { entry in
            projection.files[entry.fieldID]?.first { $0.kind == "color" && $0.scale == scale }
        }
    }

    func warmListingIcons(_ icons: [ImageReference]) async {
        // Leave local slots free for visible rows. The view owns cancellation
        // and the pipeline rechecks access even for a memory hit.
        await withTaskGroup(of: Void.self) { group in
            for (index, icon) in icons.enumerated() {
                if index >= 2 { await group.next() }
                guard !Task.isCancelled else { break }
                group.addTask(priority: .utility) { [self] in
                    _ = await pipeline.load(icon, from: self, priority: .utility, localOnly: true)
                }
            }
        }
    }

    func resumeLayout() { frozen = index }

    func load(client: ComponentClient, catalog: ComponentJSON, locale: String) async {
        let start = client.epoch, operation = binding
        let host = client.mediaHost?()
        await prepare(locale: locale)
        guard !Task.isCancelled, operation == binding, start == client.epoch, host == client.mediaHost?() else { return }
        await bind(client: client, catalog: catalog, locale: locale)
        guard self.client === client, self.locale == locale, start == client.epoch else { return }
        await refresh()
    }

    private func endRefresh() {
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        loading = false
        for waiter in subscribers.values { waiter.resume() }
        subscribers.removeAll()
    }

    func refresh() async {
        guard valid, !Task.isCancelled else { return }
        if refreshTask == nil {
            if !forceRefresh, copy?.fresh == true {
                loading = false
                return
            }
            forceRefresh = false
            loading = true
            let id = UUID()
            refreshID = id
            refreshTask = Task { [weak self] in
                guard let self, self.refreshID == id else { return }
                await self.update()
                if self.refreshID == id { self.endRefresh() }
            }
        }
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { subscribers[waiter] = $0 }
        } onCancel: {
            Task { @MainActor in
                guard let pending = self.subscribers.removeValue(forKey: waiter) else { return }
                pending.resume()
                if self.subscribers.isEmpty { self.endRefresh() }
            }
        }
    }

    private func update() async {
        guard let catalog, let location else { return }
        let token = session
        let reply = await fetch(["kind": .string("index")], key: "index")
        guard token == session, valid, !Task.isCancelled else { return }
        guard let reply, let content = reply["content"], let cached = reply["cached"]?.boolValue,
              ISO8601DateFormatter().date(from: reply.text("checkedAt")) != nil,
              content["schemaVersion"]?.intValue == 1, content.text("locale") == locale,
              content["entries"]?.arrayValue != nil else { failed = true; return }
        var artwork: CenterArtworkIndex?
        if location.modern {
            if let map = await fetch(["kind": .string("artworkIndex")], key: "artworkIndex")?["content"] {
                artwork = await Self.mapping(map)
            }
        }
        guard token == session, valid, !Task.isCancelled,
              let next = await CenterProjection.make(content, catalog: catalog, locale: locale,
                                                      artwork: artwork, seed: seeds[locale], scope: token, expiry: expiry),
              token == session, valid, !Task.isCancelled else { return }
        // A missing local translation can arrive over the network. Replace an
        // existing layout, but never insert a late layout into a cold first visit.
        if let frozen, frozen.text("locale") != locale { self.frozen = next.index }
        publish(next)
        failed = false
        self.cached = cached
        checkedAt = reply.text("checkedAt")
        let current = Copy(location: location, content: next.index, artwork: artwork, checkedAt: checkedAt)
        copy = current
        Self.recent.removeAll { $0.location == location }
        Self.recent.insert(current, at: 0)
        Self.recent = Array(Self.recent.prefix(8))
    }

    private func publish(_ next: CenterProjection) {
        // Only bridge a re-encoding of the same authorized original. Replacing
        // the v1 PNG immediately retires its pixels, including any derivatives.
        var retained = [String: [ImageReference]]()
        for (id, files) in next.files {
            let old = (projection?.files[id] ?? []) + (prior[id] ?? [])
            for file in old where !files.contains(file) &&
                files.contains(where: {
                    $0.kind == file.kind && $0.scale == file.scale && $0.format == file.format &&
                    $0.original == file.original && $0.digest != file.digest
                }) &&
                retained[id]?.contains(where: { $0.kind == file.kind && $0.scale == file.scale }) != true {
                if pipeline.peek(file, from: self) != nil { retained[id, default: []].append(file) }
            }
        }
        prior = retained
        retryAfter = retryAfter.filter { $0.value > .now && next.files[$0.key.resource]?.contains($0.key) == true }
        projection = next
    }

    @concurrent private static func mapping(_ content: ComponentJSON) async -> CenterArtworkIndex? {
        try? CenterArtworkIndex(content)
    }

    nonisolated static func matches(_ content: ComponentJSON, entry: ComponentJSON) -> Bool {
        OfficialInstallRequest.validID(entry.fieldID) && entry["ownerID"]?.intValue == 368857922 &&
        (entry["repositoryID"]?.intValue ?? 0) > 0 &&
        entry.text("commit").wholeMatch(of: /[0-9a-f]{40}([0-9a-f]{24})?/) != nil &&
        entry.text("digest").wholeMatch(of: /[0-9a-f]{64}/) != nil &&
        !entry.text("version").isEmpty && !entry.text("minAidesVersion").isEmpty &&
        ["id", "ownerID", "repositoryID", "version", "commit", "digest", "minAidesVersion"].allSatisfy {
            content[$0] == entry[$0]
        }
    }

    // Compact update windows do not necessarily hold a full workspace catalog.
    // In that case only the host's exact installed selection may supply art.
    func entry(forInstallation id: String, generation: String? = nil) -> ComponentJSON? {
        guard valid, let catalog, let client, UUID(uuidString: id) != nil else { return nil }
        let entries = catalog.items("entries").filter { item in
            guard let selection = catalog["selections"]?[item.fieldID],
                  selection.text("installation") == id, selection.text("status") == "installed",
                  UUID(uuidString: selection.text("generation")) != nil else { return false }
            return generation == nil || generation == selection.text("generation")
        }
        guard entries.count == 1, let entry = entries.first, record(for: entry) != nil else { return nil }
        if client.catalog != nil {
            let items = client.installations.filter { $0.fieldID == id }
            guard items.count == 1, let item = items.first, installed(item, matches: entry),
                  catalog["selections"]?[entry.fieldID]?["generation"] == item["generation"] else { return nil }
        }
        return entry
    }

    private func installed(_ item: ComponentJSON, matches entry: ComponentJSON) -> Bool {
        item.isOfficial && !item.flag("invalid") && entry.fieldID == item["manifest"]?.fieldID &&
            entry["ownerID"] == item["ownerID"] && entry["repository"] == item["repository"] &&
            entry["repositoryID"] == item["repositoryID"] && entry["version"] == item["manifest"]?["version"] &&
            entry["digest"] == item["digest"]
    }

    func entry(for item: ComponentJSON) -> ComponentJSON? {
        guard let entry = entry(forInstallation: item.fieldID, generation: item.text("generation")),
              installed(item, matches: entry) else { return nil }
        return entry
    }

    private func record(for entry: ComponentJSON?) -> ComponentJSON? {
        guard valid, let entry, entry.text("repository") == "Aides-Project/comp-" + entry.fieldID,
              let record = projection?.records[entry.fieldID], Self.matches(record, entry: entry) else { return nil }
        return record
    }

    func detail(for entry: ComponentJSON) async -> ComponentJSON? {
        let token = session
        if loading { await refresh() }
        guard token == session, projection?.index.text("locale") == locale else { return nil }
        guard !Task.isCancelled, let descriptor = record(for: entry)?["detail"],
              let digest = descriptor["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              descriptor.text("path") == "/component-center/v1/details/" + digest + ".json",
              (1...524288).contains(descriptor["bytes"]?.intValue ?? 0) else { return nil }
        let key = entry.fieldID + ":" + digest
        if let result = details[key] { return result }
        // The server verified the digest over the original bytes, before JSON projection.
        guard let reply = await fetch(["kind": .string("detail"), "component": .string(entry.fieldID),
                                      "sha256": .string(digest)], key: key),
              record(for: entry)?["detail"] == descriptor,
              let content = reply["content"], content["schemaVersion"]?.intValue == 1,
              content.text("locale") == locale, Self.matches(content, entry: entry) else { return nil }
        let history = content.items("history").compactMap { row -> ComponentJSON? in
            let version = row.text("version")
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
            let url = "https://github.com/Aides-Project/comp-" + entry.fieldID + "/releases/tag/v" + version
            return row.text("releaseURL") == url ? row : row.updating("releaseURL", .string(""))
        }
        let result = content.updating("history", .array(history))
        if details.count >= 12 { details.removeAll(keepingCapacity: true) }
        details[key] = result
        return result
    }

    func hasArt(for entry: ComponentJSON?, kind: String) -> Bool {
        !references(for: entry, kind: kind, scale: 2).isEmpty
    }

    func references(for entry: ComponentJSON?, kind: String, scale: Int) -> [ImageReference] {
        guard let entry, record(for: entry) != nil, let projection else { return [] }
        let id = entry.fieldID
        return projection.candidates(id, kind: kind, scale: scale) + (prior[id] ?? []).filter { $0.kind == kind }
    }

    func allows(_ reference: ImageReference) -> Bool {
        guard valid, session == reference.scope else { return false }
        return projection?.files[reference.resource]?.contains(reference) == true ||
            prior[reference.resource]?.contains(reference) == true
    }

    nonisolated func bundledImage(for reference: ImageReference) -> URL? {
        useSeed ? DesktopResources.bundledImage(for: reference) : nil
    }

    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? {
        switch reference.format {
        case .png: try? CenterArtwork.checkPNG(data, width: reference.width, height: reference.height)
        case .webp: try? CenterArtwork.checkWebP(data, width: reference.width, height: reference.height)
        }
    }

    func fetch(_ reference: ImageReference) async -> Data? {
        func current() -> Bool {
            !Task.isCancelled && permits(reference) && projection?.files[reference.resource]?.contains(reference) == true
        }
        guard current() else { return nil }
        if loading { await refresh() }
        guard current(), let copy, copy.location == location,
              (retryAfter[reference] ?? .now) <= .now else { return nil }
        var payload: ComponentClient.Payload = [
            "kind": .string("asset"), "component": .string(reference.resource), "asset": .string(reference.kind),
            "scale": .number(Double(reference.scale)), "sha256": .string(reference.digest)
        ]
        if reference.format == .webp {
            // Only a host-provided mapping may authorize a WebP transfer.
            // Bundle hints may use verified local pixels but never extend the wire protocol.
            guard copy.location.modern,
                  let file = copy.artwork?.file(png: reference.original, kind: reference.kind, scale: reference.scale),
                  file.text("sha256") == reference.digest, file["bytes"]?.intValue == reference.bytes else { return nil }
            payload["kind"] = .string("artworkAsset")
            payload["png"] = .string(reference.original)
        }
        let key = reference.resource + ":" + reference.cacheKey
        let reply = await fetch(payload, key: key)
        guard current() else { return nil }
        var data: Data?
        if let encoded = reply?["content"]?.stringValue {
            data = await Self.bytes(encoded, expected: reference.bytes)
        }
        guard current() else { return nil }
        guard let data else {
            rejectedDownload(reference)
            return nil
        }
        // Memory can be evicted immediately and persistence is best-effort.
        // The pipeline reports a later digest or decode failure separately.
        retryAfter[reference] = nil
        return data
    }

    func rejectedDownload(_ reference: ImageReference) {
        retryAfter[reference] = .now + .seconds(3)
    }

    @concurrent private static func bytes(_ encoded: String, expected: Int) async -> Data? {
        guard !Task.isCancelled, encoded.utf8.count == ((expected + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded), data.count == expected else { return nil }
        return data
    }

    private func fetch(_ fields: ComponentClient.Payload, key: String) async -> ComponentJSON? {
        guard valid, let client, let catalog else { return nil }
        let token = session
        var payload = fields
        payload["locale"] = .string(locale)
        payload["workspaceID"] = catalog["workspaceID"]
        let result = await requests.get(key, client: client, payload: payload) { [weak self] in
            guard let self else { return false }
            return token == self.session && self.valid
        }
        guard let reply = result, !Task.isCancelled, token == session, valid,
              reply["workspaceID"] == catalog["workspaceID"],
              let revision = reply["catalogRevision"]?.intValue, let location else { return nil }
        guard revision == location.revision else {
            // A different client may have advanced the host's signed registry
            // without changing installations. A media receipt can revoke the
            // old scope, but never supplies authority for its replacement.
            if revision > location.revision {
                let notify = onCatalogAdvance
                Self.recent.removeAll {
                    $0.location.host == location.host && $0.location.workspace == location.workspace &&
                        $0.location.device == location.device && $0.location.revision < revision
                }
                reset()
                notify?(revision)
            }
            return nil
        }
        return reply
    }
}
