import AidesCore
import Foundation

/// Portable files carry neither chat identity nor a grant. These helpers only
/// prepare bytes. The originating host must separately authorize every export.
enum CanvasTransferData {
    enum Failure: Error { case restricted, invalid }

    static func package(_ document: CanvasDocument, frame: CanvasFrame) throws -> Data {
        guard document.isIndependentExample else { throw Failure.restricted }
        try frame.validate(for: document.work, validators: .standard)
        let copy = CanvasDocument(work: document.work, snapshot: document.snapshot, savedState: frame.state)
        let bytes = try copy.encoded(validators: .standard)
        // Do not produce a package that cannot itself be opened offline.
        guard try unpack(bytes) == copy else { throw Failure.invalid }
        return bytes
    }

    static func unpack(_ data: Data) throws -> CanvasDocument {
        let copy = try CanvasDocument.decode(data, validators: .standard)
        try copy.validatePortable()
        return copy
    }

    static func hasCSV(_ document: CanvasDocument, frame: CanvasFrame) -> Bool {
        if WeeklyCanvasPlan(document: document) != nil { return WeeklyCanvasPlan(state: frame.state) != nil }
        if frame.state["rows"]?.arrayValue != nil {
            return document.snapshot.basis == .verified || frame.state["columns"]?.arrayValue != nil
        }
        return document.isIndependentExample && document.work.controls.contains { $0.kind != .button }
    }

    static func csv(_ document: CanvasDocument, frame: CanvasFrame) throws -> Data {
        try frame.validate(for: document.work, validators: .standard)
        let columns: [String]
        let rows: [ComponentJSON]
        if WeeklyCanvasPlan(document: document) != nil {
            guard let plan = WeeklyCanvasPlan(state: frame.state) else { throw Failure.invalid }
            columns = ["weekday_minutes", "saturday_minutes", "sunday_minutes", "weekly_minutes"]
            rows = [.array([plan.weekday, plan.saturday, plan.sunday, plan.total].map { .number(Double($0)) })]
        } else if document.snapshot.basis == .verified {
            // Never silently substitute the input when the dashboard filters
            // rows out. Only the exact authorized pairs may be exported, once.
            let input = document.snapshot.input
            columns = ["category", "total"]
            guard input["columns"] == .array(columns.map(ComponentJSON.string)),
                  let source = input["rows"]?.arrayValue, (1...256).contains(source.count),
                  let selection = frame.state["rows"]?.arrayValue, selection.count <= source.count
            else { throw Failure.invalid }
            var remaining = source
            for row in selection {
                guard let cells = row.arrayValue, cells.count == 2, cells[0].stringValue != nil,
                      case .number = cells[1], let index = remaining.firstIndex(of: row) else { throw Failure.invalid }
                remaining.remove(at: index)
            }
            rows = selection
        } else if document.isIndependentExample, let selection = frame.state["rows"]?.arrayValue {
            guard let keys = frame.state["columns"]?.arrayValue else { throw Failure.invalid }
            columns = keys.compactMap(\.stringValue)
            guard columns.count == keys.count, Set(columns).count == columns.count,
                  columns.allSatisfy({ !$0.isEmpty }) else { throw Failure.invalid }
            rows = selection
        } else {
            guard document.isIndependentExample else { throw Failure.restricted }
            columns = ["parameter", "value"]
            rows = try document.work.controls.filter { $0.kind != .button }.map { control in
                guard let value = frame.state[control.id] else { throw Failure.invalid }
                return .array([.string(control.label), value])
            }
            guard !rows.isEmpty else { throw Failure.invalid }
        }

        guard (1...64).contains(columns.count) else { throw Failure.invalid }
        var text = try columns.map { try cell(.string($0)) }.joined(separator: ",") + "\r\n"
        for row in rows {
            guard let cells = row.arrayValue, cells.count == columns.count else { throw Failure.invalid }
            text += try cells.map(cell).joined(separator: ",") + "\r\n"
        }
        let bytes = Data(text.utf8)
        guard ArtifactFormat.csv.accepts(bytes) else { throw Failure.invalid }
        return bytes
    }

    private static func cell(_ value: ComponentJSON) throws -> String {
        switch value {
        case .number(let n) where n.isFinite: return String(n)
        case .bool(let flag): return String(flag)
        case .null: return ""
        case .string(let text):
            guard !CanvasDocument.containsSensitiveText(text) else { throw Failure.restricted }
            let skip = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            let start = text.trimmingCharacters(in: skip).unicodeScalars.first
            let unsafe = start.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
            let quoted = text.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"" + (unsafe ? "'" : "") + quoted + "\""
        default: throw Failure.invalid
        }
    }
}
