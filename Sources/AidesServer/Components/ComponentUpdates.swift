import AidesCore
import Foundation

/// Cache only public version facts, never archives, credentials or user records.
/// A policy change or replacement has a distinct key. Requests from a second
/// paired settings window cannot race the same automatic installation.
private actor ComponentUpdateCache {
    struct Key: Hashable {
        let workspace: UUID
        let installation: UUID
        let generation: UUID
        let mode: String
    }

    static let shared = ComponentUpdateCache()
    private var checks: [Key: (until: ContinuousClock.Instant, notice: CJ)] = [:]

    func begin(_ key: Key) -> CJ? {
        checks = checks.filter { $0.value.until > .now }
        if let result = checks[key] { return result.notice }
        checks[key] = (.now + .seconds(120), .null)
        return nil
    }

    func save(_ notice: CJ, key: Key, failed: Bool = false) {
        checks[key] = (.now + .seconds(failed ? 900 : 21600), notice)
    }
}

extension OperationGateway {
    struct AutomaticReviewRequired: Error {}

    /// A single catalog lookup per scan. An actual replacement independently
    /// revalidates the entry and the active workspace before committing.
    func checkUpdates(device: UUID, service: AidesService, distribution: ComponentDistribution = .init()) async throws -> CJ {
        let state = await service.store.snapshot()
        let scope = try policy.page(device, in: state)
        var notices = [CJ]()
        var official: Result<OfficialCatalog, any Error>?
        for item in (state.installed ?? [:]).values.sorted(by: { $0.storageKey < $1.storageKey }) {
            try Task.checkCancellation()
            guard let origin = item.github, let generation = item.generation,
                  let id = item.installation, item.updatePolicy != "manual" else { continue }
            let mode = item.updatePolicy ?? "notify"
            let key = ComponentUpdateCache.Key(workspace: scope.workspace, installation: id, generation: generation, mode: mode)
            if let cached = await ComponentUpdateCache.shared.begin(key) {
                if cached != .null { notices.append(cached) }
                continue
            }
            do {
                let current = await service.store.snapshot()
                _ = try policy.page(device, in: current)
                guard let same = current.installed?[item.storageKey], same.generation == generation,
                      same.updatePolicy == item.updatePolicy else { continue }
                let notice: CJ
                if origin.official {
                    if official == nil {
                        do { official = .success(try await currentCatalog(service, scope: scope, distribution: distribution)) }
                        catch { official = .failure(error) }
                    }
                    guard let catalog = try official?.get() else { throw OfficialCatalog.invalid }
                    notice = try await officialNotice(item, catalog: catalog, state: current, service: service,
                                                      scope: scope, device: device, distribution: distribution)
                } else {
                    let (batch, release) = try await distribution.communityRelease(.object(["repository": .string(origin.repository)]))
                    notice = try await updateNotice(item, previous: origin, release: release, batch: batch,
                                                    service: service, device: device, distribution: distribution)
                }
                await ComponentUpdateCache.shared.save(notice, key: key)
                if notice != .null { notices.append(notice) }
            } catch {
                try Task.checkCancellation()
                let unavailable = CJ.object(["installation": .id(id), "status": .string("unavailable")])
                await ComponentUpdateCache.shared.save(unavailable, key: key, failed: true)
                notices.append(unavailable)
            }
        }
        let latest = await service.store.snapshot()
        _ = try policy.page(device, in: latest)
        return .object(["updates": .array(notices), "revision": .int(latest.contextRevision ?? 0)])
    }

    private func officialNotice(_ item: InstalledComponent, catalog: OfficialCatalog, state: ServerState,
                                service: AidesService, scope: OperationScope, device: UUID,
                                distribution: ComponentDistribution) async throws -> CJ {
        let installation = CJ.string(item.storageKey)
        func notice(_ status: String) -> CJ {
            .object(["installation": installation, "status": .string(status)])
        }
        guard let entry = catalog.entries.first(where: { $0["id"]?.text == item.manifest.id })
        else { return notice("withdrawn") }
        let target = CatalogSelection(entry: entry, in: state)
        guard target.existing?.installation == item.installation else { return notice("blocked") }
        switch target.status {
        case "installed": return .null
        case "available": break
        default: return notice(target.status)
        }
        var status = "available"
        if item.updatePolicy == "auto", let revision = state.contextRevision, let generation = item.generation {
            let request: CJ = .object([
                "action": .string("install"), "delivery": .string("registry"), "revision": .int(revision),
                "catalogRevision": .int(catalog.stamp.revision), "catalogEntry": entry,
                "workspaceID": .id(scope.workspace), "deviceID": .id(device),
                "installation": installation, "generation": .id(generation)
            ])
            do {
                _ = try await manage(request, device: device, service: service, distribution: distribution, automatic: true)
                status = "installed"
            } catch is AutomaticReviewRequired { status = "available" }
        }
        return .object(["installation": installation, "status": .string(status),
                        "version": .string(try entry.field("version")), "digest": .string(try entry.field("digest"))])
    }

    private func updateNotice(_ item: InstalledComponent, previous: ComponentOrigin, release: ComponentOrigin,
                              batch: LocalImport, service: AidesService, device: UUID,
                              distribution: ComponentDistribution) async throws -> CJ {
        let blocked: CJ = .object(["installation": .string(item.storageKey), "status": .string("blocked")])
        guard release.repositoryID == previous.repositoryID, release.ownerID == previous.ownerID,
              let manifest = batch.files["component.json"], let decoded = try? JSONDecoder().decode(ComponentManifest.self, from: manifest),
              decoded.id == item.manifest.id else { return blocked }
        if release.version == previous.version { return release.digest == previous.digest ? .null : blocked }
        guard try PackageContract.precedes(previous.version, release.version)
        else { return blocked }
        let current = await service.store.snapshot()
        _ = try policy.page(device, in: current)
        guard let existing = current.installed?[item.storageKey], existing.generation == item.generation,
              existing.updatePolicy == item.updatePolicy else { return .null }
        var status = "available"
        if item.updatePolicy == "auto", let revision = current.contextRevision,
           automaticReplacementAllowed(item, batch: batch, in: current) {
            // Use the regular installer, with the exact version, digest and edit
            // revision. Revalidate the source and bytes before committing anything.
            _ = try await manage(.object(["action": .string("install"), "revision": .int(revision),
                "installation": .string(item.storageKey), "repository": .string(previous.repository),
                "version": .string(release.version), "expectedDigest": .string(release.digest)]),
                device: device, service: service, distribution: distribution, automatic: true)
            status = "installed"
        }
        return .object(["installation": .string(item.storageKey), "status": .string(status),
                        "version": .string(release.version), "digest": .string(release.digest)])
    }

    /// Version-only releases may advance unattended. All changes to scripts,
    /// endpoints, entry files, dependencies or schemas need explicit review.
    func automaticReplacementAllowed(_ item: InstalledComponent, batch: LocalImport, in state: ServerState) -> Bool {
        let ids = Set((state.bindings ?? []).filter { $0.component == item.storageKey }.map(\.id))
        guard !(state.bindings ?? []).contains(where: { ids.contains($0.id) && $0.enabled }),
              !state.components.connections.values.contains(where: { $0["installation"]?.text == item.storageKey }),
              !state.components.datasets.values.contains(where: { $0.manager == item.installation }),
              !state.components.rules.values.contains(where: { $0["binding"]?.uuid.map(ids.contains) == true }),
              let next = batch.files["component.json"],
              let previous = try? ComponentRead.entry(item, path: "component.json", registry: registry),
              var first = try? JSONDecoder().decode([String:CJ].self, from: previous),
              var second = try? JSONDecoder().decode([String:CJ].self, from: next) else { return false }
        first.removeValue(forKey: "version")
        second.removeValue(forKey: "version")
        let other = batch.files.filter { $0.key != "component.json" }.mapValues(LocalImport.digest)
        return first == second && item.hashes.filter { $0.key != "component.json" } == other
    }
}
