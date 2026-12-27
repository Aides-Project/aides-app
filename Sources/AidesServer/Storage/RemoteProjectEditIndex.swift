import AidesCore
import Foundation

/// Host-side notification cursor, not evidence of authority. Only the
/// executor's durable receipt can answer an undo, redo or detail request.
/// Never persist a file name, contents, slot, bookmark or credential here.
private struct RemoteEditIndex: Codable {
    struct Item: Codable {
        let file, operation: UUID
        let status: ProjectEditStatus
        let order: Int
        let undone: Bool
    }
    struct Entry: Codable {
        let target, project, revisionID: UUID
        let revision: Int
        let items: [Item]
        let expires: Date
    }
    let workspace: UUID
    var entries = [UUID: Entry]()
}

extension ProjectEditJournal {
    private static let remoteIndex = "remote-edit-receipts.index"

    private func remoteEditIndex() throws -> RemoteEditIndex? {
        guard let data = try readData(Self.remoteIndex) else { return nil }
        let bytes = data.dropLast(64)
        guard data.suffix(64).elementsEqual(LocalImport.digest(bytes).utf8),
              let index = try? JSONDecoder().decode(RemoteEditIndex.self, from: bytes),
              index.workspace == workspace else { throw ProjectIO.changed }
        return index
    }

    private func publish(_ index: RemoteEditIndex, inserting: Bool) throws {
        var data = try JSONEncoder().encode(index)
        data.append(contentsOf: LocalImport.digest(data).utf8)
        try saveData(data, name: Self.remoteIndex, inserting: inserting)
    }

    func purgeRemoteEditIndex(now: Date) throws {
        guard var current = try remoteEditIndex(), current.entries.values.contains(where: { $0.expires <= now })
        else { return }
        current.entries = current.entries.filter { $0.value.expires > now }
        try publish(current, inserting: false)
    }

    fileprivate func record(_ result: ProjectEditResults) throws -> Bool {
        let prior = try remoteEditIndex()
        var index = prior ?? RemoteEditIndex(workspace: workspace)
        if let entry = index.entries[result.run] {
            guard entry.target == result.target, entry.project == result.project,
                  entry.revisionID == result.binding, entry.revision <= result.revision else { throw ProjectIO.changed }
            if entry.revision == result.revision { return false }
        }
        let now = Date.now
        index.entries = index.entries.filter { $0.value.expires > now }
        let items = result.files.map {
            RemoteEditIndex.Item(file: $0.id, operation: $0.operation, status: $0.status, order: $0.order, undone: $0.undone)
        }
        index.entries[result.run] = .init(target: result.target, project: result.project, revisionID: result.binding,
            revision: result.revision, items: items, expires: now.addingTimeInterval(86_400))
        guard index.entries.count <= 1024 else { throw ProjectIO.unavailable }
        try publish(index, inserting: prior == nil)
        return true
    }
}

extension StateStore where State == ServerState {
    func recordRemoteEdits(_ results: ProjectEditResults, grant: ProjectEditGrant, device: UUID) throws {
        let state = snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let scope = try ProjectEditResultScope(run: results.run, device: device, state: state, gateway: gateway)
        guard grant.remoteSelection != nil, scope.grant == grant, scope.run.chatID == results.chat,
              grant.area == results.area, grant.project == results.project, grant.grantor == results.target,
              grant.binding.revision == results.binding, results.revision > 0,
              results.files.count <= 4096, Set(results.files.map(\.id)).count == results.files.count,
              results.files.allSatisfy({
                  $0.order >= 0 && grant.binding.access.allows($0.kind, path: $0.name, destination: $0.destination)
              }) else { throw ProjectIO.changed }
        let changed = try ProjectEditJournal.access(directory: storageDirectory, workspace: grant.workspace,
                                                    create: true) { try $0.record(results) }
        if changed == true { try update { $0.revise() } }
    }
}
