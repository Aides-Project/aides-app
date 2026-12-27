import AidesCore
import Foundation

/// Used only to deny a conflicting publication, never to locate, read or
/// authorize a file. All evidence stays inside the executing Mac's journal.
struct ProjectEditFootprint {
    private struct Location {
        let parents: [String]
        let parts: [String]
        let absolute: [String]

        init(_ root: ComponentFilePin, parents: [String], parts: [String]) throws {
            guard root.root.isFileURL, parents.first == root.identity, parents.count == parts.count,
                  !parts.isEmpty else { throw ProjectIO.uncertain }
            self.parents = parents
            self.parts = parts.map(FileSaveDisk.folded)
            // A new grant may start *inside* an unresolved directory tree,
            // sharing no saved parent. Compare lexical ancestors as an extra
            // veto only, without resolving links or opening another grant.
            var path = root.root.pathComponents.map(FileSaveDisk.folded)
            if path.count >= 2, ["tmp", "var", "etc"].contains(path[1]) { path.insert("private", at: 1) }
            absolute = path + self.parts
        }

        func overlaps(_ other: Self) -> Bool {
            if absolute.starts(with: other.absolute) || other.absolute.starts(with: absolute) { return true }
            // The last common parent survives aliases, independent roots
            // and renames. Also protect the original slot after substitution.
            for (i, parent) in parents.enumerated() {
                guard let j = other.parents.firstIndex(of: parent) else { continue }
                let left = parts[i...], right = other.parts[j...]
                if left.starts(with: right) || right.starts(with: left) { return true }
            }
            return false
        }
    }

    private var locations = [Location]()
    private var directories = Set<String>()

    init(_ batch: ProjectEditBatch, matching: (ProjectEditItem) -> Bool) throws {
        for item in batch.plan.items where matching(item) {
            guard let source = batch.targets[item.id], (item.kind == .move) == (batch.destinations[item.id] != nil)
            else { throw ProjectIO.uncertain }
            for target in [source, batch.destinations[item.id]].compactMap({ $0 }) {
                // The first missing level, not just the last requested leaf,
                // is moved as one subtree during a directory transaction.
                let parts = target.directoryIDs == nil ? target.path.components :
                    Array(target.path.components.prefix(target.parents.count))
                locations.append(try Location(batch.grant.root, parents: target.parents, parts: parts))
                directories.formUnion(target.directoryIDs ?? [])
            }
            directories.formUnion(batch.receipts[item.id]?.directoryIDs ?? [])
        }
    }

    init(_ record: ProjectEditRecord, matching: (ProjectEditItem) -> Bool) throws {
        for item in record.plan.items where matching(item) {
            for name in [item.name, item.destination].compactMap({ $0 }) {
                locations.append(try Location(record.root, parents: [record.root.identity], parts: [name]))
            }
        }
    }

    fileprivate func overlaps(_ other: Self) -> Bool {
        !directories.isDisjoint(with: other.directories) ||
            locations.contains { !other.directories.isDisjoint(with: $0.parents) } ||
            other.locations.contains { !directories.isDisjoint(with: $0.parents) } ||
            locations.contains { location in other.locations.contains(where: location.overlaps) }
    }

    func reject(_ other: Self) throws {
        if overlaps(other) { throw ProjectIO.uncertain }
    }

    static func unresolved(_ item: ProjectEditItem) -> Bool {
        item.status == .unknown || item.status == .dispatched
    }
}

extension ProjectEditBatch {
    func rejectUnresolvedOverlap(_ history: [ProjectEditBatch]) throws {
        let candidate = try ProjectEditFootprint(self) { $0.status == .pending }
        for other in history where other.plan.id != plan.id && other.plan.items.contains(where: ProjectEditFootprint.unresolved) {
            try candidate.reject(ProjectEditFootprint(other, matching: ProjectEditFootprint.unresolved))
        }
    }
}

extension ProjectEditJournal {
    /// The receipt stays verified. Only suppress the unavailable action,
    /// without exposing a different project's name, state or revision.
    func availableEdits(_ rows: [ProjectEditProjection], batches: [ProjectEditBatch]) -> [ProjectEditProjection] {
        guard rows.contains(where: { $0.file.canUndo || $0.file.canRedo }) else { return rows }
        do {
            var unresolved = [ProjectEditFootprint]()
            try visitUnresolved { unresolved.append($0) }
            guard !unresolved.isEmpty else { return rows }
            return try rows.map { row in
                guard row.file.canUndo || row.file.canRedo else { return row }
                guard let batch = batches.first(where: { $0.plan.id == row.file.operation }),
                      batch.targets[row.file.id] != nil else { return row.readOnly() }
                let candidate = try ProjectEditFootprint(batch) { $0.id == row.file.id }
                return unresolved.contains(where: candidate.overlaps) ? row.readOnly() : row
            }
        } catch {
            return rows.map { $0.readOnly() }
        }
    }
}
