import AidesCore
import Darwin
import Foundation
import Vapor

struct InstalledComponent: Codable, Sendable {
    let manifest: ComponentManifest
    let source: String
    let hashes: [String: String]
    var generation: UUID? = UUID()
}

struct ComponentRegistry: Sendable {
    let workspace: URL
    var onDocumentRead: (@Sendable (UUID) -> Void)?
    var onOperation: (@Sendable (OperationAudit) -> Void)?
    var root: URL { workspace.appending(path: "Components") }
    var data: URL { workspace.appending(path: "Context") }

    func validate(_ package: LocalImport) throws -> InstalledComponent {
        let invalid = Abort(.badRequest, reason: "Invalid component manifest, path or dependency.")
        func valid(_ id: String) -> Bool {
            id.range(of: #"^[a-z][a-z0-9_-]{0,62}$"#, options: .regularExpression) != nil
        }
        guard package.bytes <= 1_048_576, let bytes = package.files["component.json"],
              let m = try? JSONDecoder().decode(ComponentManifest.self, from: bytes),
              m.schemaVersion == 1, valid(m.id), !m.name.isEmpty, m.name.count <= 100,
              m.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              (1...100).contains(m.entries.count) else { throw invalid }
        var keys = Set<String>()
        for (kind, item) in m.entries {
            let prefix = kind == .connector ? "connector/" : kind.rawValue + "s/"
            guard valid(item.id), !item.name.isEmpty, item.searchable.utf8.count <= 3000,
                  keys.insert(kind.rawValue + ":" + item.id).inserted,
                  item.entry.hasPrefix(prefix), let file = package.files[item.entry],
                  !file.isEmpty, String(data: file, encoding: .utf8) != nil else { throw invalid }
            switch kind {
            case .connector:
                guard item.entry.hasSuffix(".json"),
                      let object = try JSONSerialization.jsonObject(with: file) as? [String: Any],
                      object["handler"] as? String == "documents", object["readOnly"] as? Bool == true else { throw invalid }
            case .skill:
                guard item.entry == "skills/" + item.id + "/SKILL.md" else { throw invalid }
            case .view, .widget:
                guard item.entry.hasSuffix(".json"), try JSONSerialization.jsonObject(with: file) is [String: Any] else { throw invalid }
            }
        }
        for (kind, entry) in m.entries {
            for dep in entry.requires ?? [] {
                guard kind == .skill && dep.hasPrefix("connector:") && keys.contains(dep) else { throw invalid }
            }
        }
        for (path, file) in package.files {
            guard !path.hasPrefix("/"), !path.contains("\\"), file.count <= 131_072,
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
                  path.hasSuffix(".json") || path.hasSuffix(".md") else { throw invalid }
        }
        return InstalledComponent(manifest: m, source: package.source, hashes: package.files.mapValues(LocalImport.digest))
    }

    func install(_ package: LocalImport, state: inout ServerState, using grant: borrowing ComponentAdministration) throws {
        try grant.check(self, in: state)
        let record = try validate(package)
        let id = record.manifest.id
        let old = state.installed?[id]
        guard old == nil || old?.source == record.source else {
            throw Abort(.conflict, reason: "A different source already owns this component ID.")
        }
        try LocalImport.makeDirectory(root)
        let stage = root.appending(path: ".install-" + UUID().uuidString)
        try LocalImport.makeDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        for (path, bytes) in package.files {
            let target = stage.appending(path: path)
            try LocalImport.makeDirectory(target.deletingLastPathComponent())
            try bytes.write(to: target, options: .withoutOverwriting)
        }
        let copy = try validate(LocalImport(at: stage))
        guard record.hashes == copy.hashes else { throw Abort(.badRequest) }
        let destination = root.appending(path: id)
        if old != nil && FileManager.default.fileExists(atPath: destination.path) {
            guard renamex_np(stage.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw Abort(.conflict, reason: "Could not replace component.")
            }
        } else { try FileManager.default.moveItem(at: stage, to: destination) }
        if state.installed == nil { state.installed = [:] }
        state.installed?[id] = record
        if old?.hashes != record.hashes {
            for i in (state.bindings ?? []).indices where state.bindings?[i].component == id {
                state.bindings?[i].enabled = false
                state.bindings?[i].eligible = false
                state.bindings?[i].version += 1
            }
        }
    }

}

extension ServerState {
    mutating func bind(_ proposal: ComponentBinding) throws {
        try requireArea(proposal.area)
        guard let package = installed?[proposal.component],
              let (_, entry) = package.manifest.entries.first(where: { $0.0 == proposal.kind && $0.1.id == proposal.entry }),
              proposal.kind == .connector || proposal.kind == .skill,
              proposal.projects.allSatisfy({ id in app.projects.contains { $0.id == id && $0.areaID == proposal.area } })
        else { throw Abort(.badRequest) }
        var all = bindings ?? []
        let existing = all.first { $0.id == proposal.id || ($0.area == proposal.area && $0.component == proposal.component &&
            $0.kind == proposal.kind && $0.entry == proposal.entry) }
        if let old = existing {
            guard old.area == proposal.area, old.component == proposal.component, old.id == proposal.id,
                  old.kind == proposal.kind, old.entry == proposal.entry, old.version == proposal.version else { throw Abort(.conflict) }
        }
        var binding = proposal
        binding.version = (existing?.version ?? 0) + 1
        binding.generation = UUID()
        if binding.kind == .skill && (entry.description ?? "").isEmpty { binding.manual = true }
        all.removeAll { $0.id == binding.id }
        bindings = all + [binding]
    }
}

extension ComponentRegistry {
    func bootstrap(_ store: StateStore<ServerState>) async throws {
        try await OperationGateway(registry: self).bootstrap(store)
    }
}
