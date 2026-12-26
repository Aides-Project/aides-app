import AidesCore
import Foundation

/// Pinned by the fields response. A label is never sent in place of an
/// option ID. The server independently resolves the ID against fresh schema.
struct LarkNativeColumn {
    struct Option: Identifiable {
        let id, name: String
    }
    let row: ComponentJSON
    let type: String
    let options: [Option]

    init?(_ row: ComponentJSON) {
        guard LarkSelection.validID(row.fieldID), !row.text("title").isEmpty,
              let type = row["type"]?.stringValue, Int(type) != nil,
              row["editable"]?.boolValue != nil else { return nil }
        self.row = row
        self.type = type
        var values = [Option](), ids = Set<String>(), names = Set<String>()
        if ["3","4"].contains(type), !row.text("options").isEmpty {
            for pair in row.text("options").components(separatedBy:"\n") {
                guard let split = pair.firstIndex(of:"=") else { return nil }
                let id = String(pair[..<split]), name = String(pair[pair.index(after:split)...])
                guard LarkSelection.validID(id), !name.isEmpty, !name.contains(where:\.isNewline),
                      ids.insert(id).inserted, names.insert(name).inserted else { return nil }
                values.append(Option(id:id,name:name))
            }
        }
        options = values
    }

    var editable: Bool {
        row.flag("editable") && (["1","2","5","7","11"].contains(type) ||
            (["3","4"].contains(type) && !options.isEmpty))
    }

    /// Human-readable value used for preview, no-op rejection and readback.
    func display(_ input: String) -> String? {
        guard editable, input.utf8.count <= 4096,
              !input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
        switch type {
        case "1": return input
        case "2":
            guard input.wholeMatch(of: /-?(?:0|[1-9][0-9]{0,14})(?:\.[0-9]{1,12})?/) != nil,
                  let value = Double(input), value.isFinite,
                  Decimal(string:input) == Decimal(string:String(value)) else { return nil }
            return String(value)
        case "3","4":
            let ids = input.components(separatedBy:",")
            guard ids.count <= (type == "3" ? 1 : 50), Set(ids).count == ids.count else { return nil }
            let names = ids.compactMap { id in options.first { $0.id == id }?.name }
            return names.count == ids.count ? names.joined(separator:" · ") : nil
        case "5":
            guard let value = Int(input), String(value) == input,
                  (-62_135_596_800_000...253_402_300_799_999).contains(value) else { return nil }
            return input
        case "7": return Bool(input) == nil ? nil : input
        case "11": return input == "me" ? input : nil
        default: return nil
        }
    }
}
