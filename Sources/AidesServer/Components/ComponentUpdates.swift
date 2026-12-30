import AidesCore
import Foundation
import Network
import Synchronization

final class ComponentConnectivity: Sendable {
    private let offline = Mutex(false)
    func recovered(_ status: NWPath.Status) -> Bool {
        offline.withLock { previous in
            defer { previous = status != .satisfied }
            return previous && status == .satisfied
        }
    }
}

extension Policy {
    /// No paired identity, stored bearer token, or authority over a chat or account.
    func componentMaintenance(in state: ServerState) throws -> OperationScope {
        try Task.checkCancellation()
        guard let id = state.workspaceID else { throw OperationGateway.Denied() }
        return OperationScope(workspace: id, device: nil)
    }
}

/// One service owns one workspace. Cache only public status and version facts.
/// The scan is host-owned. Cancellation or revocation of one viewer cannot
/// grant access to another viewer or interrupt an already approved update.
actor ComponentUpdateCoordinator {
    enum Trigger: Sendable { case periodic, online, explicit, cached }
    struct Key: Sendable, Hashable {
        let installation: String
        let generation: UUID?
        let mode: String

        init(_ item: InstalledComponent) {
            installation = item.storageKey
            generation = item.generation
            mode = item.effectiveUpdatePolicy
        }
    }

    private struct Batch: Sendable {
        let rows: [Key:CJ]
        let expires: Date?
    }

    private var flight: Task<Batch, Error>?
    private var latest: Batch?
    // Manual policy must not surface a background comparison. Keep the most
    // recent explicit results separate when an online or periodic scan runs.
    private var lastManual: Batch?
    private var retry: ContinuousClock.Instant?
    private var failures = 0

    private var oauthFlight: Task<OAuthDelivery.Refresh,Never>?
    private var oauthRetry: ContinuousClock.Instant?
    private var oauthFailures = 0

    func stop() async {
        let task = flight
        let oauth = oauthFlight
        task?.cancel()
        oauth?.cancel()
        _ = await task?.result
        _ = await oauth?.result
    }

    /// Trust maintenance is independent of archive replacement and its
    /// backoff. A manual installation must still learn about withdrawals.
    private func checkOAuth(_ trigger: Trigger, service: AidesService, scope: OperationScope,
                            distribution: ComponentDistribution, now: ContinuousClock.Instant) async {
        if trigger == .cached { return }
        if let oauthFlight { _ = await oauthFlight.value; return }
        if trigger == .periodic, let oauthRetry, oauthRetry > now { return }
        let task = Task { await distribution.refreshOAuth(service, scope: scope) }
        oauthFlight = task
        defer { oauthFlight = nil }
        let result = await task.value
        oauthFailures = result == .accepted ? 0 : min(oauthFailures + 1, 6)
        let backoff = oauthFailures == 0 ? 21_600 : min(21_600, 900 << (oauthFailures - 1))
        let lifetime = await service.store.snapshot().oauthLifetime
        let seconds = lifetime > 0 ? min(backoff, max(60, Int(lifetime) - 300)) : backoff
        oauthRetry = now.advanced(by: .seconds(seconds))
    }

    func scan(_ trigger: Trigger, service: AidesService, gateway: OperationGateway,
              distribution: ComponentDistribution, now: ContinuousClock.Instant = .now) async throws -> [CJ] {
        let state = await service.store.snapshot()
        let scope = try gateway.policy.componentMaintenance(in: state)
        let items = (state.installed ?? [:]).values.filter { $0.github?.acceptsUpdates == true }
            .sorted { $0.storageKey < $1.storageKey }
        if trigger == .cached {
            // No network, replacement or waiting on an in-flight scan. Empty
            // means unknown, so keep positive "current" answers as well.
            return items.compactMap { item in
                let batch = item.effectiveUpdatePolicy == "manual" ? lastManual : latest
                guard let batch, batch.expires.map({ $0 > Date() }) ?? true else { return nil }
                return batch.rows[Key(item)]
            }
        }
        if items.contains(where: { OAuthDelivery.referenced(by: $0.manifest, definitions: $0.definitions) }) {
            await checkOAuth(trigger, service: service, scope: scope, distribution: distribution, now: now)
            try Task.checkCancellation()
        }
        let requested = items.filter { trigger == .explicit || $0.effectiveUpdatePolicy != "manual" }
        guard !requested.isEmpty else { return [] }
        let current = latest?.expires.map { $0 > Date() } ?? true
        let batch: Batch
        if let flight {
            batch = try await flight.value
        } else if trigger == .periodic, current, let retry, retry > now, let latest,
                  requested.allSatisfy({ latest.rows[Key($0)] != nil }) {
            batch = latest
        } else {
            // Manual entries can be compared against the same public bytes at
            // no cost. They never trigger a background fetch or a replacement.
            let task = Task {
                let catalog = try? await gateway.currentCatalog(service, scope: scope, distribution: distribution)
                let checkedAt = Date().ISO8601Format()
                var rows = [Key:CJ]()
                for item in items {
                    try Task.checkCancellation()
                    var target = item
                    var fields: [String:CJ] = ["installation":.string(item.storageKey), "name":.string(item.manifest.name)]
                    fields["icon"] = item.manifest.icon.map(CJ.string)
                    var status = "unavailable"
                    if let catalog {
                        let snapshot = await service.store.snapshot()
                        guard let live = snapshot.installed?[item.storageKey], Key(live) == Key(item) else { continue }
                        if let entry = catalog.entries.first(where: { $0["id"]?.text == item.manifest.id }) {
                            fields["version"] = entry["version"]
                            fields["digest"] = entry["digest"]
                            let selection = CatalogSelection(entry: entry, in: snapshot)
                            status = selection.existing?.installation == item.installation ? selection.status : "blocked"
                            if status == "installed" { status = "current" }
                            if status == "available", item.effectiveUpdatePolicy == "auto" {
                                do {
                                    target = try await gateway.replaceOfficial(item, from: entry, service: service,
                                        scope: scope, distribution: distribution)
                                    status = "installed"
                                } catch is OperationGateway.AutomaticReviewRequired { status = "review" }
                                catch { status = "unavailable" }
                            }
                        } else { status = "withdrawn" }
                    }
                    // Bind the displayed result to the post-update package, including
                    // automatic replacements that preserve their installation ID.
                    fields["generation"] = target.generation.map(CJ.id)
                    fields["status"] = .string(status)
                    fields["checkedAt"] = .string(checkedAt)
                    rows[Key(target)] = .object(fields)
                }
                try Task.checkCancellation()
                return Batch(rows: rows, expires: catalog?.expiresAt)
            }
            flight = task
            defer { flight = nil }
            batch = try await task.value
            latest = batch
            let failed = batch.rows.values.contains { $0["status"] == .string("unavailable") }
            failures = failed ? min(failures + 1, 6) : 0
            let seconds = failed ? min(21_600, 900 << (failures - 1)) : 21_600
            retry = now.advanced(by: .seconds(seconds))
        }
        try Task.checkCancellation()
        let snapshot = await service.store.snapshot()
        guard try gateway.policy.componentMaintenance(in: snapshot) == scope else { throw OperationGateway.Denied() }
        if trigger == .explicit {
            lastManual = Batch(rows: batch.rows.filter { $0.key.mode == "manual" }, expires: batch.expires)
        }
        return requested.compactMap { item in
            guard let current = snapshot.installed?[item.storageKey], current.github?.acceptsUpdates == true else { return nil }
            guard let row = batch.rows[Key(current)] else {
                // A concurrent replacement or policy edit invalidates the answer.
                // A manual check must not present a missing result as "up to date".
                guard trigger == .explicit else { return nil }
                return .object(["installation":.string(current.storageKey), "name":.string(current.manifest.name),
                                "status":.string("unavailable")])
            }
            return trigger == .explicit || row["status"] != .string("current") ? row : nil
        }
    }
}

extension OperationGateway {
    struct AutomaticReviewRequired: Error {}

    func checkUpdates(device: UUID, service: AidesService, distribution: ComponentDistribution = .init(),
                      fresh: Bool = false, cachedOnly: Bool = false) async throws -> CJ {
        let initial = await service.store.snapshot()
        let principal = try policy.page(device, in: initial)
        let updates = try await service.componentUpdates.scan(fresh ? .explicit : cachedOnly ? .cached : .periodic,
            service: service, gateway: self, distribution: distribution)
        let latest = await service.store.snapshot()
        guard try policy.page(device, in: latest) == principal,
              !cachedOnly || initial.contextRevision == latest.contextRevision else { throw Denied() }
        return .object(["backgroundUpdates":.bool(true), "updates": .array(updates), "revision": .int(latest.contextRevision ?? 0),
                        "oauthStatus": .string(latest.oauthProfileStatus), "oauthRefresh": .string(latest.oauthRefreshStatus),
                        "workspaceID": .id(principal.workspace)])
    }
}

extension AidesService {
    /// Runs independently of the chat queue and desktop sessions. A network
    /// transition interrupts backoff, without treating a path as proof of access.
    func monitorComponentUpdates(distribution: ComponentDistribution = .init(),
                                 interval: Duration = .seconds(300)) async {
        let (events, sender) = AsyncStream<ComponentUpdateCoordinator.Trigger>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let monitor = NWPathMonitor()
        let connectivity = ComponentConnectivity()
        monitor.pathUpdateHandler = { path in
            if connectivity.recovered(path.status) { sender.yield(.online) }
        }
        monitor.start(queue: DispatchQueue(label:"aides.component-connectivity"))
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                sender.yield(.periodic)
            }
        }
        defer {
            timer.cancel()
            monitor.cancel()
            sender.finish()
        }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        _ = try? await componentUpdates.scan(.periodic, service:self, gateway:gateway, distribution:distribution)
        for await trigger in events {
            guard !Task.isCancelled else { break }
            _ = try? await componentUpdates.scan(trigger, service:self, gateway:gateway, distribution:distribution)
        }
    }
}
