import Foundation
import AidesCore

struct ComponentWorkspace: Codable, Sendable {
    // nil denotes an older workspace. Explicit empty membership must stay empty.
    var areaMembers: [UUID:[String]]?
    var pausedAreas: Set<UUID>?
    var areaEpochs: [UUID:UUID]?
    // Legacy switches are decoded until bootstrap has frozen their scope.
    struct MemberPause: Codable, Sendable {
        var paused: Bool
        let epoch: UUID
    }
    var memberPauses: [UUID:[String:MemberPause]]?
    // An epoch is a revocation fence, including while a member has no
    // bindings or is absent from an Area. It grants no component access.
    var memberEpochs: [UUID:[String:UUID]]?
    var pauseMigrationVersion: Int?
    var pauseMigrationNotices: [UUID:[String:UUID]]?
    var widgetRevision: Int?
    var widgetLayout: [UUID:CJ]?
    // Global widgetRevision remains the invalidation fence for live reads.
    // Area revisions only identify conflicting dashboard transactions.
    var widgetAreaRevisions: [UUID:Int]?
    var widgetColumns: [UUID:Int]?
    var widgetLayoutReceipts: [UUID:CJ]?
    // Old stores have no record of a deliberate refusal. A missing field
    // must not become a positive grant when the workspace is reopened.
    var activationChoices: [ActivationChoice]?
    var activationReceipts: [UUID:CJ]?
    var settings = [UUID:CJ]()
    var datasets = [UUID:ComponentDataset]()
    var connections = [UUID:CJ]()
    var rules = [UUID:CJ]()
    // Bounded private read checkpoints. Never included in the public rule projection.
    var sync: [UUID:Data]?
    var syncThrottle: [UUID:Int]?
    var receipts = [UUID:CJ]()
    var fileCopies: [UUID:FileCopyReceipt]?
    var mail: MailStorage?
    var shares: [UUID:CJ]?
    var directories = [UUID:String]()
    var hasData: Bool {
        activationChoices?.isEmpty == false || activationReceipts?.isEmpty == false ||
        areaMembers?.isEmpty == false || pausedAreas?.isEmpty == false || !settings.isEmpty || !datasets.isEmpty ||
        !connections.isEmpty || !rules.isEmpty || !receipts.isEmpty || shares?.isEmpty == false ||
        mail?.drafts.isEmpty == false || mail?.remote.isEmpty == false || mail?.submissions.isEmpty == false
    }
}

struct ComponentDataset: Codable, Sendable {
    var id = UUID()
    let area: UUID
    var name: String
    var definition: CJ
    var manager: UUID?
    var revision = 0
    @DatasetRecords var records = [String:[CJ]]()
    var externalRecords: Int?
    var recordRow: Data? { get throws { try _records.row(id:id,revision:revision) } }
    var documentIDs: [UUID] = []
    var copiesVerified: Bool?
    var created = Date()
    var source: UUID?
    // Present only for an empty local record set created during first
    // activation. It is not a component, document or external service grant.
    var ordinaryRecordScope: String?
    // Host-owned, independent of a mutable manager and retained after uninstall.
    var privateLocal: Bool?
    // Set only on a pristine, host-owned dataset after an approved favorite.
    var favoriteBinding: UUID?
    static let documents = CJ.object(["id":.string("documents"),"version":.number(1),"collections":.array([])])
}

extension ServerState {
    /// Both management protocols must revoke the same grants. The caller
    /// removes the retired credential files only after the database commits.
    @discardableResult
    mutating func uninstallComponent(_ key: String) -> Set<UUID> {
        // Resolve ownership before detach removes connector settings. This
        // includes legacy Gmail records from no-longer-present Areas.
        let connections = Set(components.connections.compactMap {
            $0.value["installation"]?.text == key ? $0.key : nil
        }).union(components.mail?.owners?.values.compactMap {
            $0.installation.uuidString == key ? $0.connection : nil
        } ?? [])
        let recoveries = Set(accounts.links.compactMap {
            $0.value.recovery?["row"]?["installation"]?.text == key ? $0.key : nil
        })
        // Account cleanup redacts tickets. Capture waiting runs and in-flight
        // operations first so their status cannot be lost during removal.
        let ids = Set((bindings ?? []).filter { $0.component == key }.map(\.id))
        let revoked = suspendComponentWork(ids)
        purgeConnectionContent(connections.union(recoveries))
        for id in connections.union(recoveries) { accounts.links[id] = nil }
        var memberAreas = Set(components.areaMembers?.keys ?? [:].keys)
        memberAreas.formUnion(components.memberPauses?.keys ?? [:].keys)
        memberAreas.formUnion(components.memberEpochs?.keys ?? [:].keys)
        memberAreas.formUnion(components.pauseMigrationNotices?.keys ?? [:].keys)
        for area in memberAreas {
            removeMember(key, from: area)
        }
        detachResources(ids)
        components.activationChoices?.removeAll { $0.installation.uuidString == key }
        components.activationReceipts = components.activationReceipts?.filter { $0.value["result"]?["installation"]?.text != key }
        bindings?.removeAll { ids.contains($0.id) }
        if let package = installed?[key], LocalDatasetUse.sensitive(package) {
            for (id, set) in components.datasets where set.definition != ComponentDataset.documents &&
                (set.source?.uuidString == key || set.manager?.uuidString == key) {
                components.datasets[id]?.privateLocal = true
            }
        }
        installed?[key] = nil
        components.connections = components.connections.filter { $0.value["installation"]?.text != key }
        reconcileAccounts()
        for id in components.datasets.keys where components.datasets[id]?.manager?.uuidString == key {
            components.datasets[id]?.ordinaryRecordScope = nil
            components.datasets[id]?.manager = nil
        }
        return revoked
    }

    @discardableResult
    mutating func detach(_ ids: Set<UUID>) -> Set<UUID> {
        let revoked = suspendComponentWork(ids)
        detachResources(ids)
        return revoked
    }

    private mutating func detachResources(_ ids: Set<UUID>) {
        purgeDetachedContent(ids)
        let dashboards = Set((bindings ?? []).compactMap {
            $0.kind == .widget && ids.contains($0.id) ? $0.area : nil
        })
        if !dashboards.isEmpty {
            components.widgetLayoutReceipts = components.widgetLayoutReceipts?.filter {
                guard let area = $0.value["result"]?["area"]?.uuid else { return false }
                return !dashboards.contains(area)
            }
            for area in dashboards where !(bindings ?? []).contains(where: {
                $0.area == area && $0.kind == .widget && !ids.contains($0.id)
            }) {
                components.widgetColumns?[area] = nil
                components.widgetAreaRevisions?[area] = nil
            }
        }
        for binding in bindings ?? [] where ids.contains(binding.id) {
            markActivationRemoved(binding)
            let docs = (documents ?? []).filter { $0.binding == binding.id }
            // Prototype quarantine already saved the document set. Preserve
            // it when retiring the last reference. A legacy client-supplied
            // binding ID cannot overwrite any unrelated dataset.
            let existing = components.datasets[binding.id]
            let detached = existing?.area == binding.area && existing?.definition == ComponentDataset.documents
                && Set(existing?.documentIDs ?? []) == Set(docs.map(\.id))
            if !docs.isEmpty && !detached {
                let id = existing == nil ? binding.id : UUID()
                var set = ComponentDataset(id:id,area:binding.area,name:components.settings[binding.id]?["name"]?.text ?? binding.entry,
                                           definition:ComponentDataset.documents)
                set.documentIDs = docs.map(\.id)
                set.source = UUID(uuidString:binding.component)
                components.datasets[set.id] = set
                for i in (documents ?? []).indices where documents?[i].binding == binding.id { documents?[i].binding = set.id }
            }
            components.widgetLayout?[binding.id] = nil
            components.settings.removeValue(forKey:binding.id)
            components.directories.removeValue(forKey:binding.id)
            for (key, rule) in components.rules where rule["binding"]?.uuid == binding.id {
                components.sync?[key] = nil
            }
            components.rules = components.rules.filter { $0.value["binding"]?.uuid != binding.id }
        }
    }

    /// No published operation or account can be inferred from prototype metadata.
    /// Keep document-only provenance. Never run a prototype package. Re-link by explicit consent.
    mutating func quarantinePrototype() throws {
        let originals = installed ?? [:]
        var mapping = [String:String]()
        installed = [:]
        for (key,var record) in originals {
            record.installation = UUID()
            record.github = nil
            record.definitions = nil
            mapping[key] = record.storageKey
            installed?[record.storageKey] = record
        }
        let old = bindings ?? []
        if !old.isEmpty {
            legacy.fields["prototypeBindings"] = try AppJSON.decoder().decode(LegacyWorkspaceValue.self,from:AppJSON.encoder().encode(old))
        }
        detach(Set(old.map(\.id)))
        bindings = old.map { original in
            var b = original
            b.component = mapping[b.component] ?? UUID().uuidString
            // A host-owned document source has no executable entries. Keep
            // its ID and scope exactly so a frozen read can prove continuity.
            if original.kind == .connector, original.generation != nil,
               let package = originals[original.component], package.generation != nil,
               package.manifest.id == original.component,
               package.manifest.connectors?.contains(where:{ $0.id == original.entry }) == true {
                return b
            }
            b.enabled = false
            b.eligible = false
            b.generation = UUID()
            b.version += 1
            return b
        }
        if !old.isEmpty || !originals.isEmpty { contextRevision = (contextRevision ?? 0) + 1 }
    }
}
