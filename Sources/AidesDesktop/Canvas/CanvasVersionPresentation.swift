import AidesCore
import Foundation

/// An absent receipt is not evidence that the host did nothing. Require
/// checking chat history before another send, save, restore or branch.
enum CanvasWriteIssue: Equatable {
    case conflict, declined, unknown

    init(_ error: Error) {
        guard case ServerError.response(let status, _) = error else { self = .unknown; return }
        switch status {
        case 409: self = .conflict
        case 400, 401, 403, 404, 413, 422: self = .declined
        default: self = .unknown
        }
    }
}

enum CanvasComparison {
    static func value(_ value: ComponentJSON?) -> String {
        guard let value, let data = try? JSONEncoder().encode(value) else { return "—" }
        return String(decoding: data, as: UTF8.self)
    }

    static func between(_ old: CanvasDocument, _ new: CanvasDocument) -> [String] {
        let a = old.work, b = new.work
        var result = [String]()
        if a.script != b.script { result.append(canvasLabel("Logic changed", "计算逻辑已修改")) }
        if a.html != b.html || a.css != b.css || a.svg != b.svg || a.drawing != b.drawing || a.scene != b.scene {
            result.append(canvasLabel("Visuals changed", "布局或图形已修改"))
        }
        if a.controls != b.controls { result.append(canvasLabel("Controls changed", "控件已修改")) }
        let first = old.savedState ?? a.initialState
        let last = new.savedState ?? b.initialState
        for id in Set((a.controls + b.controls).map(\.id)).sorted() where first[id] != last[id] {
            let controls = b.controls + a.controls
            let name = controls.first { $0.id == id }?.label ?? id
            let duplicate = controls.contains { $0.id != id && $0.label == name }
            let label = duplicate ? name + " (" + id + ")" : name
            result.append(label + "\n" + value(first[id]) + " → " + value(last[id]))
        }
        return result
    }
}
