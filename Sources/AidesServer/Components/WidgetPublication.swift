import AidesCore
import Foundation

/// A transient component publication belongs to this device, connector,
/// resource and current grant. A future grant cannot adopt an older sample.
struct WidgetSnapshotKey: Hashable, Sendable {
    let connector: UUID
    let reader: UUID
    let resource: String
    let authority: String

    init(_ source: ComponentBinding, reader: UUID, resource: String, state: ServerState) throws {
        guard let settings = state.components.settings[source.id] else { throw ComponentAdapterError.denied }
        connector = source.id
        self.reader = reader
        self.resource = resource
        authority = try TaskBasis.fingerprint([state.workspaceID?.uuidString ?? "",
            state.devices?.host?.uuidString ?? "", state.componentEpoch(source)?.uuidString ?? "",
            state.installed?[source.component]?.generation?.uuidString ?? "",
            TaskBasis.fingerprint(source), state.agentGrant(source, settings)])
    }
}

enum WidgetSnapshot: Equatable, Sendable {
    case system(SystemSample)
    case rss(String)
}

extension ServerState {
    mutating func publishWidget(_ snapshot: WidgetSnapshot?, for key: WidgetSnapshotKey) {
        context.widgetSnapshots = context.widgetSnapshots.filter { existing, _ in
            if existing.connector == key.connector { return existing.authority == key.authority }
            return components.settings[existing.connector] != nil
        }
        context.widgetSnapshots[key] = snapshot
    }

    /// This bit goes into the durable commit, never the cache payload. Staging
    /// sync pages, attempts and read receipts aren't publications. In particular
    /// a widget reading a dataset cannot schedule its own next read.
    func publishedComponents(after previous: Self) -> Bool {
        if context.widgetSignals != previous.context.widgetSignals ||
            context.widgetSnapshots != previous.context.widgetSnapshots ||
            !context.hubSpotCounters.hasSamePublishedCounts(as: previous.context.hubSpotCounters) ||
            contextRevision != previous.contextRevision ||
            components.widgetRevision != previous.components.widgetRevision ||
            components.datasets.count != previous.components.datasets.count ||
            context.bloggerTiles.keys != previous.context.bloggerTiles.keys { return true }
        return components.datasets.contains { previous.components.datasets[$0.key]?.revision != $0.value.revision }
    }

    /// Called only for an authenticated bootstrap or committed change, not a
    /// timer, a /changes timeout, or the start of a subscription.
    func componentPublication(for device: UUID) -> ComponentPublication? {
        guard (try? Policy().page(device, in: self)) != nil else { return nil }
        var sources = [String: ComponentPublication.Source]()
        for page in bindings ?? [] where page.kind == .widget && page.projects.isEmpty && page.enabled {
            guard components.widgetLayout?[page.id]?["hidden"] != .bool(true),
                  (try? activeBinding(page.id)) != nil,
                  let source = try? widgetDependency(page, device: device) else { continue }
            sources[page.id.uuidString] = source
        }
        return .init(revision: contextRevision ?? 0, widgetRevision: components.widgetRevision ?? 0, sources: sources)
    }

    private func widgetDependency(_ page: ComponentBinding, device: UUID) throws -> ComponentPublication.Source {
        let connector = try pageConnector(page)
        let grant = try pageGrant(page, connector)
        let access = try TaskBasis.fingerprint([device.uuidString, grant])
        let versions = try datasetRevisions(connector)
        var content = [try TaskBasis.fingerprint(versions)]
        let configuration = components.settings[page.id]?["configuration"]
        let declared = installed?[page.component]?.definition(page)?["dataSources"]?.list ?? []
        let settings = components.settings[connector.id]
        let resources = settings?["resources"]?.strings ?? []
        let selected = configuration?["resource"]?.stringValue ?? (resources.count == 1 ? resources.first : nil)
        let operations = Set(declared.compactMap { $0["operation"]?.stringValue })
        var snapshotAvailable: Bool?
        if connector.entry == "hubspot", operations.contains("due"), let selected {
            let id = context.hubSpotCounters.publication(binding: connector.id, device: device,
                                                         portal: selected, state: self)
            snapshotAvailable = id != nil
            if let id { content.append(id.uuidString) }
        }
        if let signal = context.widgetSignals[connector.id] { content.append(signal.uuidString) }
        if let selected, let snapshot = try? WidgetSnapshotKey(connector, reader: device, resource: selected, state: self),
           let value = context.widgetSnapshots[snapshot] {
            switch value {
            case .system(let sample): content.append(try TaskBasis.fingerprint(sample))
            case .rss(let digest) where operations.contains("cached"): content.append(digest)
            default: break
            }
        }
        // A visible service checkpoint is often produced by a different
        // operation from the cached widget read. The digest excludes drafts.
        for (id, raw) in components.rules where raw["binding"]?.uuid == connector.id {
            guard let rule = try? automation(raw), rule.id == id, rule.network == true,
                  let time = rule.lastRefresh, let value = rule.visibleResult(in: self, to: device) else { continue }
            if let selected, let actual = rule.input["resource"]?.stringValue, actual != selected { continue }
            if rule.isSync(in: self) {
                guard let saved = try? components.checkpoint(id), saved.lock == rule.lock,
                      let digest = try? saved.publicationDigest() else { continue }
                // A successful conditional refresh may leave every committed
                // row unchanged but update the visible as-of time or overtake
                // a foreground snapshot. Drafts never enter this stamp.
                content.append(try TaskBasis.fingerprint([id.uuidString, digest, String(time),
                                                          TaskBasis.fingerprint(value), String(rule.syncStale)]))
            } else if operations.contains(rule.operation) {
                content.append(try TaskBasis.fingerprint([id.uuidString, String(time), TaskBasis.fingerprint(value),
                                                          String(rule.syncStale)]))
            }
        }
        for (id, tile) in context.bloggerTiles where tile.origin == device &&
            tile.display.bindingID == connector.id && operations.contains("queue") &&
            configuration?["resource"] == .string(tile.counts.blog) && tile.valid(id, in: self) {
            content.append(id.uuidString)
        }
        let definitions = installed?[page.component]?.definition(connector)?["operations"]?.list ?? []
        let used = definitions.filter { operations.contains($0["id"]?.text ?? "") }
        let local = !versions.isEmpty && !used.isEmpty && used.count == operations.count && used.allSatisfy {
            let adapter = $0["execution"]?["adapter"]?.text
            return (adapter == "storage" || adapter == "javascript") && $0["effects"] == .array([.string("read")])
        }
        let calendar = local && used.contains { $0["execution"]?["adapter"] == .string("javascript") }
        return .init(access: access, content: try TaskBasis.fingerprint([access] + content.sorted()),
                     calendar: calendar, shareable: local,
                     timeZone: calendar ? settings?["timeZone"]?.stringValue : nil, snapshotAvailable: snapshotAvailable)
    }
}
