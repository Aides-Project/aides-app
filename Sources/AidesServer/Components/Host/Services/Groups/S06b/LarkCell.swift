import AidesCore
import Foundation

/// One explicit, typed cell at a time. Base's write API uses field and
/// option *names*. Resolve only against the freshly pinned IDs and labels.
struct LarkCell: Sendable {
    let column: LarkColumn
    let selfID: String

    var editable: Bool {
        switch column.type {
        case 1, 2, 5, 7, 11: true
        case 3, 4: !column.options.isEmpty && Set(column.options.values).count == column.options.count
        default: false
        }
    }

    func encode(_ text: String) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard editable else { throw ComponentAdapterError.denied }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 4096, Self.safe(text) else { throw invalid }
        switch column.type {
        case 1:
            return .string(text)
        case 2:
            guard text.wholeMatch(of: /-?(?:0|[1-9][0-9]{0,14})(?:\.[0-9]{1,12})?/) != nil,
                  let value = Double(text), value.isFinite,
                  Decimal(string: text) == Decimal(string: String(value)) else { throw invalid }
            return .number(value)
        case 3, 4:
            let keys = text.components(separatedBy: ",")
            guard keys.count <= (column.type == 3 ? 1 : 50), Set(keys).count == keys.count else { throw invalid }
            let options = try keys.map { key -> CJ in
                guard let name = column.options[key] else { throw ComponentAdapterError.conflict }
                return .string(name)
            }
            return column.type == 3 ? options[0] : .array(options)
        case 5:
            guard let millis = Int(text), String(millis) == text,
                  (-62_135_596_800_000...253_402_300_799_999).contains(millis) else { throw invalid }
            return .int(millis)
        case 7:
            guard let flag = Bool(text) else { throw invalid }
            return .bool(flag)
        case 11:
            guard text == "me", selfID.wholeMatch(of: /ou_[A-Za-z0-9_-]{1,128}/) != nil
            else { throw ComponentAdapterError.denied }
            return .array([.object(["id":.string(selfID)])])
        default:
            throw ComponentAdapterError.denied
        }
    }

    static func safe(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value == 9 || $0.value == 10 || $0.value == 13 ||
            (!CharacterSet.controlCharacters.contains($0) && !(0x202A...0x202E).contains($0.value)) }
    }

    /// Return nil for absent, rich or unsupported data. Never infer an
    /// editable empty value from a missing cell or overwrite mentions.
    func plain(_ raw: CJ?) -> String? {
        guard let raw else { return nil }
        let text: String
        switch column.type {
        case 1:
            if let value = raw.stringValue { text = value }
            else {
                guard let runs = raw.arrayValue, !runs.isEmpty,
                      runs.allSatisfy({ run in
                          run["type"] == .string("text") && run["text"]?.stringValue != nil &&
                          Set(run.objectValue?.keys.map { $0 } ?? []) == ["type", "text"]
                      }) else { return nil }
                text = runs.compactMap { $0["text"]?.stringValue }.joined()
            }
        case 2:
            guard case .number(let number) = raw, number.isFinite else { return nil }
            text = String(number)
        case 3:
            guard let name = raw.stringValue, column.options.values.contains(name) else { return nil }
            text = name
        case 4:
            guard let names = raw.arrayValue, !names.isEmpty, names.count <= 50,
                  names.count == Set(raw.strings).count,
                  raw.strings.allSatisfy({ column.options.values.contains($0) }) else { return nil }
            text = raw.strings.joined(separator: " · ")
        case 5:
            guard let value = raw.intValue else { return nil }
            text = String(value)
        case 7:
            guard case .bool(let flag) = raw else { return nil }
            text = String(flag)
        case 11:
            guard let users = raw.arrayValue, users.count == 1, users.first?["id"] == .string(selfID)
            else { return nil }
            text = "me"
        case 20:
            // Formulas are always read-only, including plain scalar results.
            switch raw {
            case .string(let value): text = value
            case .number(let value): text = String(value)
            case .bool(let flag): text = String(flag)
            default: return nil
            }
        default: return nil
        }
        return Self.safe(text) && !text.isEmpty && text.utf8.count <= 4096 ? text : nil
    }

    func matches(_ raw: CJ?, _ sent: CJ) -> Bool {
        guard let actual = plain(raw), let expected = plain(sent) else { return false }
        if column.type == 4, let raw { return Set(raw.strings) == Set(sent.strings) }
        return actual.utf8.elementsEqual(expected.utf8)
    }
}
