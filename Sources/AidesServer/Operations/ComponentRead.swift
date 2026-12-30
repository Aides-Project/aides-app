import AidesCore
import Foundation
import Darwin
import Vapor

/// Only the policy can resolve a model-facing locator to one of the current
/// host-owned resources. Authorization for discovery cannot open any file.
private enum ReadTarget {
    case metadata
    case document(BoundDocument)
    case method(BoundSkill, supplement: String?)
}

private extension Policy {
    func authorize(_ read: ResolvedLookup, in access: TurnAccess) throws -> ReadTarget {
        guard access.lookupAllowed else { throw StorageError("Lookup is not authorized.") }
        let invalid = StorageError("The requested source is not available for this operation.")
        let catalog = access.catalog
        switch read.operation {
        case .search_operations, .search_components, .describe_operation:
            if let target = read.target { _ = try catalog.operation(target) }
            return .metadata
        case .read_operation, .invoke_operation, .search_workspace, .read_workspace:
            // Only the asynchronous gateway can authorize these reads.
            throw invalid
        case .list_resources, .search_skills, .search_memory, .search_history:
            guard read.target == nil else { throw invalid }
            return .metadata
        case .read_history:
            guard let id = read.target?.id, access.history?.earlier.contains(where: { $0.id == id }) == true
            else { throw invalid }
            return .metadata
        case .load_skill:
            guard let target = read.target else { throw invalid }
            let method = try catalog.skill(target.id, version: target.version)
            guard catalog.canLoad(method) else { throw invalid }
            return .method(method, supplement: nil)
        case .read_resource, .search_resources, .query_records:
            guard let target = read.target else { throw invalid }
            if let name = read.supplement {
                guard read.operation == .read_resource, access.local,
                      try TaskBasis.fingerprint(name) == target.position else { throw invalid }
                let method = try catalog.skill(target.id, version: target.version)
                guard method.supplementNames.contains(name) else { throw invalid }
                return .method(method, supplement: name)
            }
            let resource = try catalog.resource(target.id, version: target.version)
            guard read.operation != .query_records || resource.supportsRecords else { throw invalid }
            return .document(resource)
        }
    }
}

/// A synchronous, noncopyable capability for a single resolved target. It
/// cannot be stored in TurnSession, returned by an executor or reused on retry.
struct ComponentRead: ~Copyable {
    private let registry: ComponentRegistry
    private let target: ReadTarget
    private let expiry: ContinuousClock.Instant

    private let allowRecognition: Bool
    fileprivate init(_ target: ReadTarget, registry: ComponentRegistry, until expiry: ContinuousClock.Instant,
                     allowRecognition: Bool = true) {
        self.allowRecognition = allowRecognition
        self.registry = registry
        self.target = target
        self.expiry = expiry
    }

    private func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < expiry else { throw StorageError("The resource read expired.") }
    }

    func verified(_ document: LibraryDocument) throws -> Data {
        try check()
        guard case .document(let bound) = target, document.id == bound.document.id,
              document.binding == bound.document.binding, document.version == bound.document.version,
              document.generation == bound.document.generation, document.digest == bound.document.digest
        else { throw StorageError("Unapproved document.") }
        registry.onDocumentRead?(document.id)
        // LocalImport.read walks each directory descriptor with O_NOFOLLOW and
        // reads a single-linked regular file. Parse only these digest-checked bytes.
        let raw = try LocalImport.read(registry.file(document.id), limit: 2_097_152)
        guard LocalImport.digest(raw) == bound.document.digest else {
            throw StorageError("The library copy changed. Import it again.")
        }
        try check()
        return raw
    }

    func passages(_ document: LibraryDocument) throws -> [Passage] {
        let parts = try Passage.parse(document, bytes: verified(document))
        try check()
        guard allowRecognition || !parts.contains(where: \.recognized) else {
            throw StorageError("Select a local model to read scanned pages.")
        }
        return parts
    }

    func index(for document: LibraryDocument) throws -> LibraryPartition {
        try check()
        guard case .document(let bound) = target, document.id == bound.document.id else {
            throw StorageError("Unapproved search partition.")
        }
        return LibraryPartition(registry: registry, document: bound.document)
    }

    func method() throws -> String {
        try check()
        guard case let .method(skill, name) = target else { throw StorageError("Unapproved skill.") }
        let path = try skill.path(supplement: name)
        _ = try Self.entry(skill.package, path: "component.json", registry: registry)
        let data = try Self.entry(skill.package, path: path, registry: registry)
        guard data.count <= (name == nil ? 32_768 : 16_384) else {
            throw StorageError("Skill exceeds the reading limit.")
        }
        try check()
        return String(decoding: data, as: UTF8.self)
    }

    static func entry(_ record: InstalledComponent, path: String, registry: ComponentRegistry) throws -> Data {
        guard let hash = record.hashes[path], !path.contains("\\"),
              !record.directoryName.contains("/"), !record.directoryName.hasPrefix("."),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") })
        else { throw StorageError("Undeclared component entry.") }
        registry.onPackageRead?(path)
        let url = registry.root.appending(path: record.directoryName).appending(path: path)
        let bytes = try LocalImport.read(url, limit: 524_288)
        guard hash == LocalImport.digest(bytes) else { throw StorageError("Component changed. Reinstall it.") }
        return bytes
    }
}

extension OperationGateway {
    func execute<Value>(_ read: ResolvedLookup, in access: TurnAccess,
                        _ body: (borrowing ComponentRead) throws -> Value) throws -> Value {
        try observed(read.operation.rawValue, scope: access.scope, target: read.target?.id, key: read.fingerprint) {
            try access.check(registry)
            let target = try policy.authorize(read, in: access)
            let grant = ComponentRead(target, registry: registry, until: access.expiry, allowRecognition: access.local)
            return try body(grant)
        }
    }

    func selection(_ use: SourceUse, in access: TurnAccess) throws -> SelectedResource {
        try access.check(registry)
        switch use {
        case let .document(id, version, .full) where access.fullDocuments.contains(id):
            let active = try access.catalog.resource(id, version: version)
            return try observed("selected_document", scope: access.scope, target: id, key: String(version)) {
                let grant = ComponentRead(.document(active), registry: registry, until: access.expiry)
                let passages: [Passage]
                do { passages = try grant.passages(active.document) }
                catch is CancellationError { throw CancellationError() }
                catch { throw StorageError("The selected document is unreadable or changed. Import it again.") }
                guard access.local || !passages.contains(where: \.recognized) else {
                    throw StorageError("Select a local model to read scanned pages.")
                }
                return .document(passages)
            }
        case let .skill(id, version, .entry) where access.selectedSkill == id:
            let method = try access.catalog.skill(id, version: version)
            return try observed("selected_skill", scope: access.scope, target: id, key: String(version)) {
                let grant = ComponentRead(.method(method, supplement: nil), registry: registry, until: access.expiry)
                do { return .skill(method, try grant.method()) }
                catch is CancellationError { throw CancellationError() }
                catch { throw StorageError("The selected skill is unavailable. Reinstall it.") }
            }
        default: throw StorageError("Unapproved selection.")
        }
    }

    enum SelectedResource { case document([Passage]), skill(BoundSkill, String) }

    /// Delivery and checkpoint validation may re-hash a dependency. These
    /// checks cannot return bytes, add evidence or mint a new lookup handle.
    func verify(_ use: SourceUse, in access: TurnAccess) throws {
        try access.check(registry)
        switch use {
        case let .document(id, version, mode):
            guard mode != .directory, mode != .full || access.fullDocuments.contains(id) else {
                throw StorageError("Unapproved document dependency.")
            }
            let resource = try access.catalog.resource(id, version: version)
            try observed("verify_document", scope: access.scope, target: id, key: resource.document.digest) {
                let grant = ComponentRead(.document(resource), registry: registry, until: access.expiry)
                _ = try grant.verified(resource.document)
            }
        case let .skill(id, version, mode):
            let method = try access.catalog.skill(id, version: version)
            let name: String?
            switch mode {
            case .entry: name = nil
            case .supplement(let value) where access.local: name = value
            default: throw StorageError("Unapproved skill dependency.")
            }
            try observed("verify_skill", scope: access.scope, target: id, key: try TaskBasis.fingerprint([String(version), name ?? ""])) {
                let grant = ComponentRead(.method(method, supplement: name), registry: registry, until: access.expiry)
                _ = try grant.method()
            }
        default: throw StorageError("Invalid file dependency.")
        }
    }
}

/// SQLite may rank rows from this partition. The evidence always comes
/// from the digest-checked original, even on a successful FTS cache hit.
struct LibraryPartition {
    let url: URL
    let identity: String
    fileprivate init(registry: ComponentRegistry, document: LibraryDocument) {
        url = registry.file(document.id).appendingPathExtension("fts5")
        identity = document.id.uuidString + ":" + String(document.version) + ":" + document.digest +
            (document.name.lowercased().hasSuffix(".pdf") ? ":pdf2" : "")
    }
}

extension OperationGateway {
    func preview(_ draft: OptionsRequest, target: UUID, revision: String?, device: UUID,
                 in state: ServerState) throws -> String {
        let catalog = try options(draft, device: device, in: state, target: target)
        guard revision == String(catalog.scope.revision) else {
            throw Abort(.conflict, reason: "Context changed. Reload and retry.")
        }
        let scope = OperationScope(workspace: catalog.scope.workspaceID, device: device, area: catalog.scope.areaID,
                                   project: catalog.scope.projectID, chat: catalog.scope.chatID)
        return try observed("page_preview", scope: scope, target: target, key: String(catalog.scope.revision)) {
            if let note = catalog.notes.first(where: { $0.id == target }) { return note.value }
            if let skill = catalog.skills.first(where: { $0.binding.id == target }) {
                let grant = ComponentRead(.method(skill, supplement: nil), registry: registry, until: .now + .seconds(12))
                return skill.entry.searchable + "\n" + (try grant.method())
            }
            if let resource = catalog.resources.first(where: { $0.document.id == target }) {
                let grant = ComponentRead(.document(resource), registry: registry, until: .now + .seconds(12))
                return try grant.passages(resource.document).map { $0.location.position + "\n" + $0.text }.joined(separator: "\n")
            }
            let actions = catalog.operations.filter { $0.binding.id == target }
            if !actions.isEmpty { return actions.map { $0.title + " · " + $0.effects + " {" + $0.parameters + "}" }.joined(separator: "\n") }
            throw Abort(.notFound)
        }
    }

    /// A dependency recheck verifies the original bytes without parsing or
    /// returning the body of the selected document.
    func verifyWorkspaceCopy(_ doc: LibraryDocument, reader: UUID, in state: ServerState) throws {
        let (bound, _) = try policy.indexTarget(doc, in: state, reader: reader, permission: "read")
        _ = try ComponentRead(.document(bound), registry: registry, until: .now + .seconds(12)).verified(doc)
    }

    func workspacePassages(_ doc: LibraryDocument, reader: UUID, in state: ServerState) throws -> [Passage] {
        let (bound, _) = try policy.indexTarget(doc, in: state, reader: reader, permission: "read")
        return try ComponentRead(.document(bound), registry: registry, until: .now + .seconds(12)).passages(doc)
    }

    func citation(_ task: UUID, key: String, device: UUID, in state: ServerState) throws -> String {
        let subject = try policy.page(device, in: state)
        return try observed("page_citation", scope: subject, target: task, key: key) {
            switch try resolveCitation(task, key: key, device: device, in: state) {
            case .workspace:
                // The route must recheck asynchronous source and device access.
                throw Denied()
            case let .text(text):
                return text
            case let .document(doc, location):
                let grant = ComponentRead(.document(doc), registry: registry, until: .now + .seconds(12))
                return try doc.evidence(at: location, using: grant)
            case let .method(skill, name, local):
                guard local || name == nil else { throw StorageError("Supplements are local only.") }
                let grant = ComponentRead(.method(skill, supplement: name), registry: registry, until: .now + .seconds(12))
                return try grant.method()
            }
        }
    }

    func trace(_ task: UUID, device: UUID, in state: ServerState) throws -> ContextTrace {
        let subject = try policy.page(device, in: state)
        return try observed("page_trace", scope: subject, target: task, key: "trace") {
            var trace = state.context.traces[task] ?? ContextTrace()
            trace.localHistory = nil
            trace.localMemory = nil
            let count = trace.sources.count
            trace.sources.removeAll { (try? resolveCitation(task, key: $0.id, device: device, in: state)) == nil }
            if count != trace.sources.count {
                trace.omissions.append("A previous source is unavailable. Check access or select it again.")
            }
            return trace
        }
    }
}

extension OperationGateway {
    /// Maintenance can verify packages but never project document contents.
    func inventory(_ state: ServerState, device: UUID) throws -> ComponentCatalog {
        let principal = try policy.page(device, in: state)
        return try inspectPackages(state, scope: principal)
    }

    func damagedPackages(_ state: ServerState) throws -> [String] {
        guard let workspace = state.workspaceID else { throw StorageError("Missing workspace identity.") }
        let active = Set((state.bindings ?? []).filter { $0.enabled }.map(\.component))
        return try inspectPackages(state, scope: OperationScope(workspace: workspace, device: nil), subset: active).invalid
    }

    private func inspectPackages(_ state: ServerState, scope principal: OperationScope, subset: Set<String>? = nil) throws -> ComponentCatalog {
        try observed("component_catalog", scope: principal, key: String(state.contextRevision ?? 0)) {
            var packages = [ComponentManifest]()
            var invalid = [String]()
            for (id, record) in state.installed ?? [:] where subset?.contains(id) != false {
                do {
                    for path in record.hashes.keys {
                        try Task.checkCancellation()
                        _ = try ComponentRead.entry(record, path: path, registry: registry)
                    }
                    packages.append(record.manifest)
                } catch is CancellationError { throw CancellationError() }
                catch { invalid.append(id) }
            }
            return ComponentCatalog(revision: state.contextRevision ?? 0, packages: packages.sorted { $0.id < $1.id },
                bindings: (state.bindings ?? []).map { binding in
                    var projected = binding
                    projected.enabled = binding.enabled && state.componentsAllowed(binding) && state.bindingInTime(binding.id)
                    return projected
                }, documents: (state.documents ?? []).filter { doc in
                    guard let b = state.bindings?.first(where: { $0.id == doc.binding }) else { return true }
                    // A detached collection is still owned by the workspace.
                    // A document attached to a disabled grant stays out of its inventory.
                    return b.enabled && state.componentsAllowed(b) && state.bindingInTime(b.id)
                }, invalid: invalid)
        }
    }

    /// Existing background maintenance queue. Treat every stored document as
    /// a candidate, never as a grant. Skip revoked or superseded partitions.
    func index(_ documents: [LibraryDocument], store: StateStore<ServerState>) {
        guard !documents.isEmpty else { return }
        Task.detached(priority: .utility) {
            for doc in documents {
                if Task.isCancelled { return }
                try? await self.rebuild(doc, store: store)
            }
        }
    }

    func rebuild(_ document: LibraryDocument, store: StateStore<ServerState>) async throws {
        let snapshot = await store.snapshot()
        let (resource, scope) = try policy.indexTarget(document, in: snapshot)
        let partition = LibraryPartition(registry: registry, document: resource.document)
        guard !FileManager.default.fileExists(atPath: partition.url.path) else { return }
        let temporary = registry.file(UUID()).appendingPathExtension("building")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let binding = try TaskBasis.fingerprint(resource.binding)
        let key = try TaskBasis.fingerprint([partition.identity, binding])
        let built = try observed("index_document", scope: scope, target: document.id, key: key) {
            let grant = ComponentRead(.document(resource), registry: registry, until: .now + .seconds(12))
            let parts = try grant.passages(resource.document)
            return LibrarySearch.buildIndex(parts, at: temporary, for: partition)
        }
        guard built else { throw StorageError("Indexing failed.") }
        func validate(_ current: ServerState) throws {
            let (fresh, latest) = try policy.indexTarget(document, in: current)
            guard latest == scope, try TaskBasis.fingerprint(fresh.binding) == binding else {
                throw StorageError("Index access changed.")
            }
        }
        try validate(await store.snapshot())
        try FileManager.default.moveItem(at: temporary, to: partition.url)
        do { try validate(await store.snapshot()) }
        catch {
            try? FileManager.default.removeItem(at: partition.url)
            throw error
        }
    }
}

private extension Policy {
    func indexTarget(_ doc: LibraryDocument, in state: ServerState, reader:UUID? = nil, permission:String = "search") throws -> (BoundDocument, OperationScope) {
        try Task.checkCancellation()
        guard let workspace = state.workspaceID,
              let current = state.documents?.first(where: { $0.id == doc.id }),
              try TaskBasis.fingerprint(current) == TaskBasis.fingerprint(doc),
              let binding = state.documentReader(doc,requested:reader,permission:permission), binding.kind == .connector,
              state.app.areas.contains(where: { $0.id == binding.area }),
              binding.projects.allSatisfy({ id in state.app.projects.contains { $0.id == id && $0.areaID == binding.area } }),
              let package = state.installed?[binding.component], package.storageKey == binding.component,
              package.manifest.connectors?.contains(where: { $0.id == binding.entry }) == true else {
            throw StorageError("Document binding is no longer active.")
        }
        return (BoundDocument(binding: binding, document: current, handle: ""),
                OperationScope(workspace: workspace, device: nil, area: binding.area))
    }
}

extension OperationGateway {
    /// Search only an active page's own copies. Re-authorize each document
    /// separately, then require the same set and versions before projection.
    func documentRows(binding: ComponentBinding, device: UUID, query: String?,
                      document: UUID? = nil, version: Int? = nil, detailed: Bool = false,
                      slot:String? = nil, location:String? = nil, bounded:Bool = false,
                      includeRevision: Bool = false, allowRecognition: Bool = false,
                      store: StateStore<ServerState>) async throws -> CJ {
        struct Selection: Encodable {
            let documents: [LibraryDocument]
            let dataset: UUID?
            let revision: Int?
        }
        let permission = document != nil ? "read" : query != nil ? "search" : "list"
        func authorized() async throws -> Selection {
            let state = await store.snapshot()
            _ = try policy.page(device, in:state)
            let active = try state.activeBinding(binding.id)
            guard active.generation == binding.generation,
                  state.installed?[binding.component]?.definition(active)?["resources"]?.list.contains(where:{
                      $0["type"] == .string("documents")
                  }) == true else { throw ComponentAdapterError.denied }
            let copies = try state.grantedDocuments(binding,slot:slot,permission:permission)
            guard includeRevision else { return Selection(documents: copies, dataset: nil, revision: nil) }
            guard permission == "search", let slot else { throw ComponentAdapterError.denied }
            // Capture the revision with the allowed copies. Never attach a newer
            // stamp to older passages if an import races this read.
            let dataset = try state.grantedDataset(binding, execution: .object([
                "action": .string("documents"), "slot": .string(slot)
            ]))
            return Selection(documents: copies, dataset: dataset.id, revision: dataset.revision)
        }
        let selection = try await authorized()
        let docs = selection.documents
        let deadline = ContinuousClock.now + .seconds(8)
        if document != nil || version != nil {
            guard let document, let version, query == nil, !detailed,
                  let doc = docs.first(where: { $0.id == document && $0.version == version }) else {
                throw ComponentAdapterError.denied
            }
            let (resource, scope) = try policy.indexTarget(doc, in: await store.snapshot(),reader:binding.id,permission:permission)
            guard resource.binding.generation == binding.generation else { throw ComponentAdapterError.denied }
            let pieces = try observed("page_preview", scope: scope, target: doc.id, key: doc.digest) {
                try ComponentRead(.document(resource), registry: registry, until: deadline,
                                  allowRecognition: allowRecognition).passages(doc)
            }
            let selected = pieces.filter { location == nil || $0.location.position == location }
            guard !selected.isEmpty else { throw ComponentAdapterError.conflict }
            let rows = selected.prefix(bounded ? 1 : 3).map { part in
                CJ.object(["id":.id(doc.id), "version":.int(doc.version), "name":.string(doc.name),
                           "location":.string(part.location.position), "text":.string(String(part.text.prefix(1200)))])
            }
            guard try await TaskBasis.fingerprint(authorized()) == TaskBasis.fingerprint(selection) else {
                throw ComponentAdapterError.conflict
            }
            // Text alone cannot establish complete visual coverage, even for a
            // short PDF where all readable passages fit in this preview.
            let partial = doc.name.lowercased().hasSuffix(".pdf") || selected.count > rows.count ||
                selected.prefix(rows.count).contains { $0.text.count > 1200 }
            return .object(["items":.array(rows),"partial":.bool(partial)])
        }
        guard let query else {
            var rows = [CJ]()
            for doc in docs {
                var row: [String:CJ] = ["id":.id(doc.id),"name":.string(doc.name),"version":.int(doc.version)]
                if detailed {
                    let (resource, scope) = try policy.indexTarget(doc, in: await store.snapshot(),reader:binding.id,permission:permission)
                    guard resource.binding.generation == binding.generation else { throw ComponentAdapterError.denied }
                    try observed("page_copy_metadata",scope:scope,target:doc.id,key:doc.digest) {
                        let grant = ComponentRead(.document(resource),registry:registry,until:deadline)
                        let file = registry.file(doc.id)
                        row["type"] = .string((doc.name as NSString).pathExtension.uppercased())
                        // Only metadata of the imported copy is available, never that of the external original.
                        try ChatAttachmentFiles.withDirectory(in: file.deletingLastPathComponent()) { directory in
                            var info = stat()
                            if fstatat(directory, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                               info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
                                let date = Date(timeIntervalSince1970:Double(info.st_mtimespec.tv_sec))
                                row["updated"] = .string(ISO8601DateFormatter().string(from:date))
                                row["indexed"] = .bool(LibrarySearch.hasIndex(try grant.index(for:doc)))
                            }
                        }
                    }
                }
                rows.append(.object(row))
            }
            guard try await TaskBasis.fingerprint(authorized()) == TaskBasis.fingerprint(selection) else {
                throw ComponentAdapterError.conflict
            }
            return .object(["items":.array(rows)])
        }
        guard (1...200).contains(query.count) else { throw ComponentAdapterError.limit }
        var rows = [CJ]()
        var partial = false
        for doc in docs {
            let current = await store.snapshot()
            try current.requirePairedDevice(device)
            let (resource,scope) = try policy.indexTarget(doc,in:current,reader:binding.id,permission:permission)
            guard resource.binding.generation == binding.generation else { throw ComponentAdapterError.denied }
            let hits = try observed("page_search",scope:scope,target:doc.id,key:TaskBasis.fingerprint(query)) {
                let grant = ComponentRead(.document(resource),registry:registry,until:deadline,
                                          allowRecognition:allowRecognition)
                return try LibrarySearch(query,in:grant.passages(doc),limit:4,index:grant.index(for:doc)).hits
            }
            if doc.name.lowercased().hasSuffix(".pdf") || hits.count == 4 ||
                hits.contains(where: { $0.text.count > 1200 }) { partial = true }
            for hit in hits {
                rows.append(.object(["id":.id(doc.id),"name":.string(doc.name),"location":.string(hit.location.position),
                                     "version":.int(doc.version),"text":.string(String(hit.text.prefix(1200)))]))
            }
            if rows.count >= (bounded ? 4 : 40) { break }
        }
        guard try await TaskBasis.fingerprint(authorized()) == TaskBasis.fingerprint(selection) else { throw ComponentAdapterError.conflict }
        let limit = bounded ? 4 : 40
        var result: [String:CJ] = ["items":.array(Array(rows.prefix(limit))),"partial":.bool(partial || rows.count >= limit)]
        result["revision"] = selection.revision.map(CJ.int)
        return .object(result)
    }
}
