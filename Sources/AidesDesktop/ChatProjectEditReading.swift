import AidesCore
import Foundation

/// Summaries consume the server's net version chains. Paths aren't keys:
/// interrupted chains and a later request can legitimately share a path.
struct EditReading {
    let files: [ProjectEditFile]
    let active: Int
    let undone: Int
    let createdFolders: Int
    let undoneFolders: Int
    var hasDirectories: Bool { files.contains { $0.directoryPaths != nil } }
    var directoryOnly: Bool { !files.isEmpty && files.allSatisfy { $0.directoryPaths != nil } }
    let incomplete: Int
    let conflicts: Int
    let pending: Int
    let unknown: Int
    let totals: Counts?

    struct Counts: Equatable {
        let added: Int
        let removed: Int
    }

    init(_ source: [ProjectEditFile]) {
        files = source.filter { $0.status != .verified || $0.reason != "unchanged" }
        let verified = files.filter { $0.status == .verified }
        let edited = verified.filter { !$0.undone && $0.directoryPaths == nil }
        active = edited.count
        undone = verified.filter { $0.undone && $0.directoryPaths == nil }.count
        createdFolders = verified.filter { !$0.undone }.reduce(0) { $0 + ($1.directoryPaths?.count ?? 0) }
        undoneFolders = verified.filter(\.undone).reduce(0) { $0 + ($1.directoryPaths?.count ?? 0) }
        incomplete = files.count - verified.count
        conflicts = verified.filter { !$0.undone && $0.reason == "conflict" }.count
        pending = files.filter { $0.status == .pending }.count
        unknown = files.filter { $0.status == .unknown || $0.status == .dispatched }.count
        if edited.isEmpty || edited.contains(where: { $0.added == nil || $0.removed == nil }) {
            totals = nil
        } else {
            totals = Counts(added: edited.reduce(0) { $0 + ($1.added ?? 0) },
                            removed: edited.reduce(0) { $0 + ($1.removed ?? 0) })
        }
    }

    var fullyUndone: Bool { undone + undoneFolders > 0 && active + createdFolders == 0 && incomplete == 0 }
    var title: String {
        var parts: [String] = []
        if active > 0 && undone > 0 {
            parts.append(L10n.plural("chatProjectEditReading.filesStillEdited", count: active))
            parts.append(L10n.plural("chatProjectEditReading.editsUndone", count: undone))
        } else if active > 0 {
            parts.append(L10n.plural("chatProjectEditReading.editedFiles", count: active))
        } else if undone > 0 {
            parts.append(L10n.plural("chatProjectEditReading.undidChangesToFiles", count: undone))
        }
        if createdFolders > 0 {
            parts.append(L10n.plural("chatProjectEditReading.createdFolders", count: createdFolders))
        }
        if undoneFolders > 0 {
            parts.append(L10n.plural("chatProjectEditReading.undidCreationOfFolders", count: undoneFolders))
        }
        if pending > 0 {
            if directoryOnly, pending == 1, let row = files.first(where: { $0.status == .pending }) {
                parts.append(Self.kind(row) + L10n.text(", awaiting review"))
            } else {
                parts.append(L10n.text("\(pending) awaiting review"))
            }
        }
        if unknown > 0 {
            parts.append(L10n.plural("chatProjectEditReading.unverifiedResults", count: unknown))
        }
        let other = incomplete - pending - unknown
        if other > 0 {
            parts.append(L10n.text("\(other) incomplete"))
        }
        return parts.joined(separator: L10n.text(", ", id: "summary.separator"))
    }

    static func offersDiff(_ file: ProjectEditFile, now: Date = .now) -> Bool {
        guard file.directoryPaths == nil else { return false }
        if file.status == .unknown { return (file.expires ?? .distantPast) > now }
        return true
    }

    static func status(_ file: ProjectEditFile) -> String? {
        if file.reason == "expired" { return L10n.text("Expired", id: "chatProjectEditReading.expired") }
        switch file.status {
        case .verified:
            if file.reason == "conflict" { return L10n.text("Changed since") }
            if file.reason == "unavailable" { return L10n.text("Recovery unavailable") }
            if file.undone { return L10n.text("Undone") }
            if file.directoryPaths != nil { return nil }
            if file.added == nil || file.removed == nil {
                return L10n.text("Exact line counts unavailable")
            }
            return nil
        case .pending: return L10n.text("Awaiting review")
        case .denied: return L10n.text("Declined")
        case .dispatched: return L10n.text("Verifying")
        case .conflict: return L10n.text("Conflict", id: "chatProjectEditReading.conflict")
        case .failed: return L10n.text("Failed")
        case .unknown: return L10n.text("Result unknown", id: "chatProjectEditActionSheet.resultUnknown")
        case .skipped: return L10n.text("Skipped")
        case .unavailable: return L10n.text("Unavailable")
        }
    }

    static func kind(_ file: ProjectEditFile) -> String {
        if let paths = file.directoryPaths {
            switch file.action {
            case .apply: return L10n.plural("chatProjectEditReading.createFolders", count: paths.count)
            case .undo: return L10n.text("Undo folder creation")
            case .redo: return L10n.text("Redo folder creation")
            }
        }
        let name = switch file.kind {
        case .create: L10n.text("Create", id: "chatProjectEditReading.create")
        case .modify: L10n.text("Modify")
        case .delete: L10n.text("Delete")
        case .move: L10n.text("Move")
        }
        return switch file.action {
        case .apply: name
        case .undo: L10n.text("Undo (\(name.lowercased()))")
        case .redo: L10n.text("Redo (\(name.lowercased()))")
        }
    }
}

struct EditDisclosure {
    private(set) var expanded: Set<UUID> = []
    private(set) var more = false

    func all(_ reading: EditReading) -> Bool {
        !reading.files.isEmpty && reading.files.allSatisfy { expanded.contains($0.id) }
    }

    func visible(_ reading: EditReading) -> ArraySlice<ProjectEditFile> {
        if reading.fullyUndone && expanded.isEmpty { return [] }
        return reading.files.prefix(more ? reading.files.count : 3)
    }

    mutating func toggle(_ id: UUID) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
    }

    mutating func toggleMore(_ reading: EditReading) {
        more.toggle()
        if !more { expanded.formIntersection(reading.files.prefix(3).map(\.id)) }
    }

    mutating func toggleAll(_ reading: EditReading) {
        let open = !all(reading)
        more = open
        expanded = open ? Set(reading.files.map(\.id)) : []
    }

    mutating func reconcile(_ reading: EditReading) {
        if reading.fullyUndone { self = Self() }
        expanded.formIntersection(reading.files.map(\.id))
    }
}

/// Keep one server page and a stack of *opaque* cursors. A page can itself
/// contain hundreds of lines; don't attach all of them to every open row.
struct EditPageCursor: Equatable {
    private(set) var previous = [Int]()
    private(set) var offset = 0
    private(set) var start = 0
    static let limit = 24

    func rows(_ page: ProjectEditPage) -> ArraySlice<ProjectEditLine> {
        page.rows.dropFirst(start).prefix(Self.limit)
    }

    mutating func advance(_ page: ProjectEditPage) {
        guard page.offset == offset else { return }
        if start + Self.limit < page.rows.count {
            start += Self.limit
        } else if let next = page.next, next > offset {
            previous.append(offset)
            offset = next
            start = 0
        }
    }

    mutating func back() {
        if start > 0 {
            start = max(0, start - Self.limit)
        } else if let prior = previous.popLast() {
            offset = prior
            start = -1
        }
    }

    mutating func accept(_ page: ProjectEditPage, revision: Int, file: UUID) throws {
        guard page.file == file, page.offset == offset, page.revision == revision,
              page.rows.count <= 512, page.next.map({ $0 > offset && !page.rows.isEmpty }) ?? true,
              zip(page.rows, page.rows.dropFirst()).allSatisfy({ $0.id < $1.id }),
              page.rows.allSatisfy({ $0.new != nil || $0.old != nil })
        else { throw ServerError.invalidResponse }
        if start < 0 { start = max(0, page.rows.count - 1) / Self.limit * Self.limit }
    }
}
