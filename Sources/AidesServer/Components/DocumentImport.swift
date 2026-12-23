import AidesCore
import Foundation
import Vapor

/// The requester sends only the bytes it approved. A name is a display label,
/// never a path, a host selection ticket or a component installation source.
struct DocumentCopies {
    let documents: [LibraryDocument]
    private let contents: [Data]

    init(_ items: [CJ], target: UUID, version: Int, restoring: Bool = false) throws {
        guard !items.isEmpty, restoring || items.count <= 500 else { throw Abort(.badRequest) }
        var documents = [LibraryDocument](), contents = [Data]()
        var names = Set<String>(), total = 0
        for item in items {
            try Task.checkCancellation()
            try item.fields(restoring ? "name content digest version id" : "name content digest", "copy")
            let name = try item.field("name")
            try ChatAttachmentFiles.validate(name: name)
            guard !name.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
                  name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  LocalImport.formats.contains((name as NSString).pathExtension.lowercased()),
                  names.insert(name).inserted,
                  let content = item["content"]?.stringValue, content.utf8.count <= 2_796_204,
                  let bytes = Data(base64Encoded: content), bytes.count <= 2_097_152,
                  let digest = item["digest"]?.stringValue, digest == LocalImport.digest(bytes)
            else { throw Abort(.badRequest) }
            total += bytes.count
            guard total <= (restoring ? 15_728_640 : 12_582_912) else { throw Abort(.payloadTooLarge) }
            let doc = LibraryDocument(binding: target, name: name, digest: digest, version: version)
            _ = try Passage.parse(doc, bytes: bytes)
            documents.append(doc)
            contents.append(bytes)
        }
        self.documents = documents
        self.contents = contents
    }

    func write(to registry: ComponentRegistry) throws {
        try LocalImport.makeDirectory(registry.data.appending(path: "Libraries"))
        var written = [URL]()
        do {
            for (doc, bytes) in zip(documents, contents) {
                try Task.checkCancellation()
                let url = registry.file(doc.id)
                try bytes.write(to: url, options: .withoutOverwriting)
                written.append(url)
            }
        } catch {
            for file in written { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }
}

private extension ServerState {
    func documentDestination(_ request: CJ, revision: Int) throws -> UUID {
        guard request["workspaceID"]?.uuid == workspaceID, contextRevision == revision,
              revision >= 0, revision < Int.max else { throw Abort(.conflict) }
        let area = try request.identifier("area")
        try requireArea(area)
        let common = "action workspaceID area revision version files"
        if request["dataset"] != nil {
            try request.fields(common + " dataset", "importDocuments")
            let id = try request.identifier("dataset")
            guard let set = components.datasets[id], set.area == area, set.id == id,
                  set.definition == ComponentDataset.documents, set.copiesVerified != false
            else { throw Abort(.forbidden) }
            guard set.revision == request["version"]?.intValue, set.revision < Int.max else { throw Abort(.conflict) }
            return id
        }
        // Only the legacy library with no existing collection can be initialized
        // here. A read-only slot never grants permission to import into its source.
        try request.fields(common + " binding installation generation entry", "importDocuments")
        let binding = try activeBinding(request.identifier("binding"))
        guard binding.area == area, binding.kind == .connector,
              components.settings[binding.id]?["slots"] == nil, components.datasets[binding.id] == nil,
              binding.component == request["installation"]?.stringValue, binding.entry == request["entry"]?.stringValue,
              let package = installed?[binding.component], package.storageKey == binding.component,
              package.generation.map(CJ.id) ?? .null == request["generation"],
              binding.version == request["version"]?.intValue else { throw Abort(.forbidden) }
        _ = try grantedDocuments(binding, slot: nil, permission: "manage")
        return binding.id
    }
}

extension OperationGateway {
    func importDocuments(_ request: CJ, device: UUID, service: AidesService) async throws -> CJ {
        guard let revision = request["revision"]?.intValue, let files = request["files"]?.arrayValue,
              registry.workspace == service.host.directory else { throw Abort(.badRequest) }
        let before = await service.store.snapshot()
        let principal = try policy.page(device, in: before)
        let id = try before.documentDestination(request, revision: revision)
        let copies = try DocumentCopies(files, target: id, version: revision + 1)
        let names = Set(copies.documents.map(\.name))
        let key = try TaskBasis.fingerprint(copies.documents.map(\.digest))
        // New IDs are private until the transaction commits. Never retire old
        // files when a stale request, cancellation or database write fails.
        try copies.write(to: registry)
        let retired: [LibraryDocument]
        do {
            retired = try await service.store.update { state in
                guard try policy.page(device, in: state) == principal,
                      try state.documentDestination(request, revision: revision) == id else { throw Abort(.conflict) }
                var scope = principal
                scope.area = request["area"]?.uuid
                return try observed("import_documents", scope: scope, target: id, key: key) {
                    try state.editContext(revision, device: device)
                    var documents = state.documents ?? []
                    let old = documents.filter { $0.binding == id && names.contains($0.name) }
                    documents.removeAll { $0.binding == id && names.contains($0.name) }
                    documents.append(contentsOf: copies.documents)
                    state.documents = documents
                    if var set = state.components.datasets[id] {
                        set.documentIDs = documents.filter { $0.binding == id }.map(\.id)
                        set.revision += 1
                        state.components.datasets[id] = set
                    } else {
                        try state.migrateDocumentCollections(registry: registry)
                        guard state.components.datasets[id]?.copiesVerified == true else { throw Abort(.conflict) }
                    }
                    return old
                }
            }
        } catch {
            for doc in copies.documents { try? FileManager.default.removeItem(at: registry.file(doc.id)) }
            throw error
        }
        for doc in retired {
            let file = registry.file(doc.id)
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("fts5"))
        }
        index(copies.documents, store: service.store)
        guard try policy.page(device, in: await service.store.snapshot()) == principal else { throw Abort(.forbidden) }
        return .object(["workspaceID": .id(principal.workspace), "imported": .int(copies.documents.count)])
    }
}
