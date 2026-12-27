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
            parts.append(ccText(active == 1 ? "1 file still edited" : "\(active) files still edited",
                                "\(active) 个文件保留修改"))
            parts.append(ccText(undone == 1 ? "1 edit undone" : "\(undone) edits undone", "已撤销 \(undone) 个文件的修改"))
        } else if active > 0 {
            parts.append(ccText(active == 1 ? "Edited 1 file" : "Edited \(active) files", "已修改 \(active) 个文件"))
        } else if undone > 0 {
            parts.append(ccText(undone == 1 ? "Undid changes to 1 file" : "Undid changes to \(undone) files",
                                "已撤销 \(undone) 个文件的修改"))
        }
        if createdFolders > 0 {
            parts.append(ccText(createdFolders == 1 ? "Created 1 folder" : "Created \(createdFolders) folders",
                                "已创建 \(createdFolders) 个文件夹"))
        }
        if undoneFolders > 0 {
            parts.append(ccText(undoneFolders == 1 ? "Undid creation of 1 folder" : "Undid creation of \(undoneFolders) folders",
                                "已撤销创建 \(undoneFolders) 个文件夹"))
        }
        if pending > 0 {
            if directoryOnly, pending == 1, let row = files.first(where: { $0.status == .pending }) {
                parts.append(Self.kind(row) + ccText(", awaiting review", "，等待确认"))
            } else {
                parts.append(ccText("\(pending) awaiting review", "\(pending) 项等待确认"))
            }
        }
        if unknown > 0 {
            parts.append(ccText(unknown == 1 ? "1 unverified result" : "\(unknown) unverified results",
                                "\(unknown) 项结果待核实"))
        }
        let other = incomplete - pending - unknown
        if other > 0 {
            parts.append(ccText("\(other) incomplete", "\(other) 项未完成"))
        }
        return parts.joined(separator: ccText(", ", "，"))
    }

    static func offersDiff(_ file: ProjectEditFile, now: Date = .now) -> Bool {
        guard file.directoryPaths == nil else { return false }
        if file.status == .unknown { return (file.expires ?? .distantPast) > now }
        return true
    }

    static func status(_ file: ProjectEditFile) -> String? {
        if file.reason == "expired" { return ccText("Expired", "已到期") }
        switch file.status {
        case .verified:
            if file.reason == "conflict" { return ccText("Changed since", "有后续修改") }
            if file.reason == "unavailable" { return ccText("Recovery unavailable", "暂时无法恢复") }
            if file.undone { return ccText("Undone", "已撤销") }
            if file.directoryPaths != nil { return nil }
            if file.added == nil || file.removed == nil {
                return ccText("Exact line counts unavailable", "无法精确统计行数")
            }
            return nil
        case .pending: return ccText("Awaiting review", "等待确认")
        case .denied: return ccText("Declined", "已拒绝")
        case .dispatched: return ccText("Verifying", "核验中")
        case .conflict: return ccText("Conflict", "冲突")
        case .failed: return ccText("Failed", "失败")
        case .unknown: return ccText("Result unknown", "结果待核实")
        case .skipped: return ccText("Skipped", "已跳过")
        case .unavailable: return ccText("Unavailable", "不可用")
        }
    }

    static func kind(_ file: ProjectEditFile) -> String {
        if let paths = file.directoryPaths {
            switch file.action {
            case .apply: return ccText(paths.count == 1 ? "Create 1 folder" : "Create \(paths.count) folders",
                                       "创建 \(paths.count) 个文件夹")
            case .undo: return ccText("Undo folder creation", "撤销创建文件夹")
            case .redo: return ccText("Redo folder creation", "重做创建文件夹")
            }
        }
        let name = switch file.kind {
        case .create: ccText("Create", "新建")
        case .modify: ccText("Modify", "修改")
        case .delete: ccText("Delete", "删除")
        case .move: ccText("Move", "移动")
        }
        return switch file.action {
        case .apply: name
        case .undo: ccText("Undo (\(name.lowercased()))", "撤销时执行\(name)")
        case .redo: ccText("Redo (\(name.lowercased()))", "重做时执行\(name)")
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
