import AidesCore
import Foundation

/// Target-local evidence that each selected entry was really enumerated by
/// this Mac. Only rechecks for previews are recorded. Keep hashes instead of
/// names, never evict an active plan, and survive a target restart. Serialized
/// by the target's existing DeviceSession worker.
struct FolderPageReceipts {
    private struct Receipt: Codable {
        let expires: Date
        let scope: String
        let entries: Set<String>
    }
    private let file: URL

    init(_ ledger: URL) { file = ledger.appending(path: "folder-pages.json") }

    private func read() throws -> [UUID: Receipt] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([UUID: Receipt].self, from: Data(contentsOf: file))
            .filter { $0.value.expires > .now }
    }

    private func scope(_ workspace: UUID, _ device: UUID, _ resource: UUID, _ generation: UUID, _ caller: UUID) -> String {
        LocalImport.digest(Data([workspace, device, resource, generation, caller].map(\.uuidString).joined().utf8))
    }

    private func digest(_ entry: FileEntry) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return LocalImport.digest(try encoder.encode(entry))
    }

    func record(_ page: FolderPage) throws {
        let query = page.probe.query
        var records = try read()
        guard records.count < 256, records[page.probe.id] == nil else { throw DeviceFolder.Failure.limit }
        records[page.probe.id] = Receipt(expires: .now.addingTimeInterval(900),
            scope: scope(query.workspace, query.target, query.resource, query.generation, page.probe.requester),
            entries: Set(try page.entries.map(digest)))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
    }

    func contains(_ entry: FileEntry, page: UUID, caller: UUID, grant: FolderGrant) throws -> Bool {
        guard let receipt = try read()[page],
              receipt.scope == scope(grant.workspace, grant.device, grant.id, grant.version, caller)
        else { return false }
        return try receipt.entries.contains(digest(entry))
    }
}
