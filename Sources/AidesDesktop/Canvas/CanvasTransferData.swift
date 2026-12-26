import AidesCore
import Foundation

/// Portable files carry neither chat identity nor a grant. These helpers only
/// prepare bytes. The originating host must separately authorize every export.
enum CanvasTransferData {
    enum Failure: Error { case restricted, invalid, destination }

    static func portable(_ document: CanvasDocument) -> Bool {
        document.snapshot.basis == .example && document.snapshot.input == .object([:])
    }

    static func package(_ document: CanvasDocument, frame: CanvasFrame) throws -> Data {
        guard portable(document) else { throw Failure.restricted }
        try frame.validate(for: document.work, validators: .standard)
        let copy = CanvasDocument(work: document.work, snapshot: document.snapshot, savedState: frame.state)
        let bytes = try copy.encoded(validators: .standard)
        // Do not produce a package that cannot itself be opened offline.
        guard try unpack(bytes) == copy else { throw Failure.invalid }
        return bytes
    }

    static func unpack(_ data: Data) throws -> CanvasDocument {
        let copy = try CanvasDocument.decode(data, validators: .standard)
        guard portable(copy) else { throw Failure.restricted }
        // The work and saved state have passed the real parsers. Also screen
        // free-form strings (including source and embedded labels) for common
        // accidental disclosures before they leave or enter a workspace.
        let normalized = String(decoding: try copy.encoded(validators: .standard), as: UTF8.self)
        guard normalized.range(of: sensitive, options: [.regularExpression, .caseInsensitive]) == nil
        else { throw Failure.restricted }
        return copy
    }

    private static let sensitive =
        #"file:/{1,3}|/(?:Users|Volumes|private|home|var|tmp|etc)/|~/|\b[a-z]:\\\\|-----BEGIN [A-Z ]*PRIVATE KEY-----|\bbearer\s+[a-z0-9._~-]+|\b(?:gh[pousr]_|github_pat_|sk-)[a-z0-9_-]{12,}|\b(?:password|api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret)["']?\s*[:=]"#

    static func hasCSV(_ document: CanvasDocument, frame: CanvasFrame) -> Bool {
        if frame.state["rows"]?.arrayValue != nil {
            return document.snapshot.basis == .verified || frame.state["columns"]?.arrayValue != nil
        }
        return portable(document) && document.work.controls.contains { $0.kind != .button }
    }

    static func csv(_ document: CanvasDocument, frame: CanvasFrame) throws -> Data {
        try frame.validate(for: document.work, validators: .standard)
        let columns: [String]
        let rows: [ComponentJSON]
        if document.snapshot.basis == .verified {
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
        } else if portable(document), let selection = frame.state["rows"]?.arrayValue {
            guard let keys = frame.state["columns"]?.arrayValue else { throw Failure.invalid }
            columns = keys.compactMap(\.stringValue)
            guard columns.count == keys.count, Set(columns).count == columns.count,
                  columns.allSatisfy({ !$0.isEmpty }) else { throw Failure.invalid }
            rows = selection
        } else {
            guard portable(document) else { throw Failure.restricted }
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
            guard text.range(of: sensitive, options: [.regularExpression, .caseInsensitive]) == nil
            else { throw Failure.restricted }
            let skip = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            let start = text.trimmingCharacters(in: skip).unicodeScalars.first
            let unsafe = start.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
            let quoted = text.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"" + (unsafe ? "'" : "") + quoted + "\""
        default: throw Failure.invalid
        }
    }
}
