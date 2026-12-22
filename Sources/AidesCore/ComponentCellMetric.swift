import Foundation

/// Only the native picker can issue this selection. The widget has no way to
/// supply a workbook, sheet, range, or a file handle in the operation input.
package struct ComponentCellMetric: Codable, Sendable, Equatable {
    package let sheet: String
    package let cell: String

    package init(sheet: String, cell: String) {
        self.sheet = sheet
        self.cell = cell
    }

    package var isValid: Bool {
        guard (1...31).contains(sheet.utf16.count),
              !sheet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sheet.hasPrefix("'"), !sheet.hasSuffix("'"),
              sheet.rangeOfCharacter(from: CharacterSet(charactersIn: ":\\/?*[]").union(.controlCharacters)) == nil,
              let match = cell.wholeMatch(of: /([A-Z]{1,3})([1-9][0-9]{0,6})/),
              let row = Int(match.2), row <= 1_048_576 else { return false }
        return match.1.utf8.reduce(0) { $0 * 26 + Int($1) - 64 } <= 16_384
    }

    package static func resource(in definition: ComponentJSON?) -> String? {
        guard let resources = definition?["resources"]?.arrayValue, resources.count == 1,
              resources[0]["type"] == .string("directory"), let key = resources[0]["id"]?.stringValue,
              let operations = definition?["operations"]?.arrayValue, operations.count == 1,
              operations[0]["resources"] == .array([.string(key)]), supports(operations[0]) else { return nil }
        return key
    }

    package static func supports(_ operation: ComponentJSON) -> Bool {
        guard let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["version"]?.intValue == 1, execution["capability"] == .string("format"),
              execution["profile"]?["id"] == .string("xlsx"), execution["action"] == .string("inspect"),
              operation["effects"] == .array([.string("read")]), operation["availability"] == .array([.string("widget")]),
              let field = operation["input"]?["properties"]?["params"]?["properties"]?["metric"]
        else { return false }
        return field["type"] == .string("boolean") && field["enum"] == .array([.bool(true)])
    }
}
