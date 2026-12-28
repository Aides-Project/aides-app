import Foundation

extension HomeScopeCorrection {
    /// The host checks this question against the selected device IDs and
    /// original predicates before saving. Clients can recognize its receipt
    /// in the next turn without guessing from the answer or the row count.
    package func question(for edit: Edit, chinese: Bool) -> String? {
        guard edit.turn == initial.turn, edit.revision == initial.revision,
              edit.devicesVersion == initial.devicesVersion, edit.origin != .pending, edit.target != .pending,
              statuses.count <= 1, title != nil || !statuses.isEmpty else { return nil }
        let state: String
        switch statuses.first {
        case .queued: state = chinese ? "排队" : "queued "
        case .completed: state = chinese ? "已完成" : "completed "
        case .failed: state = chinese ? "失败" : "failed "
        case nil: state = ""
        default: return nil
        }
        func name(_ id: UUID) -> String? {
            let matches = devices.filter { $0.id == id }
            guard matches.count == 1, let name = matches.first?.name, !name.isEmpty else { return nil }
            return name
        }
        var clauses: [String] = []
        if case .device(let id) = edit.origin {
            guard let origin = name(id) else { return nil }
            clauses.append(chinese ? "由 \(origin) 发起" : "from \(origin)")
        }
        if case .device(let id) = edit.target {
            guard let target = name(id) else { return nil }
            clauses.append(chinese ? "目标设备为 \(target)" : "targeted at \(target)")
        }
        if chinese {
            let prefix = clauses.isEmpty ? "" : clauses.joined(separator: "、") + " 的"
            return "列出" + prefix + state + "任务" + (title.map { "「\($0)」" } ?? "") + "。"
        }
        let suffix = clauses.isEmpty ? "" : " " + clauses.joined(separator: " ")
        return "List " + state + "tasks" + (title.map { " named “\($0)”" } ?? "") + suffix + "."
    }
}
