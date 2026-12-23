import AidesCore
import Foundation

/// A file can only come from the local iWork grant. None of these operands
/// names a source, AppleEvent selector, or directory.
struct PagesPlan: Sendable {
    enum Part: String, Sendable {
        case summary, body, paragraph, item, shape, placeholder, page, section
    }

    enum Action: Sendable {
        case templates(Int)
        case inspect(Part, Int, Int)
        case create(String?, String?)
        case open, savecopy
        case export(AEExport)
        case replace(Part, Int, tag: String?, find: String?, text: String)
        case paragraph(Int, String)
        case style(Part, Int, String?, Int?)
        case table(Int, [[String]])
        case image(Int, x: Int, y: Int, width: Int, height: Int)
        case page, section
    }

    let operation: String
    let action: Action
    let version: String?
    let name: String?

    var requiresSource: Bool { operation != "templates" && operation != "create" }

    init(operation: String, input: ComponentJSON) throws {
        guard let values = input.objectValue else { throw AppleFailure.invalid }
        var consumed = Set<String>()
        func string(_ key: String, _ limit: Int, required: Bool = false,
                    multiline: Bool = false) throws -> String? {
            consumed.insert(key)
            if !required, values[key] == nil { return nil }
            guard let text = values[key]?.stringValue, text.utf8.count <= limit,
                  text.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) || (multiline && "\n\t\r".unicodeScalars.contains($0))
                  }) else { throw AppleFailure.invalid }
            return !required && text.isEmpty ? nil : text
        }
        func required(_ key: String, _ limit: Int) throws -> String {
            guard let text = try string(key, limit), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw AppleFailure.invalid }
            return text
        }
        func integer(_ key: String, _ range: ClosedRange<Int> = 1...1_000_000, fallback: Int? = nil) throws -> Int {
            consumed.insert(key)
            if let fallback, values[key] == nil { return fallback }
            guard let n = values[key]?.intValue, range.contains(n) else { throw AppleFailure.invalid }
            return n
        }
        func part(_ allowed: Set<Part>) throws -> Part {
            guard let part = try Part(rawValue: string("part", 16) ?? "summary"), allowed.contains(part) else {
                throw AppleFailure.invalid
            }
            return part
        }
        self.operation = operation
        var suffix = "pages"
        switch operation {
        case "templates": action = .templates(try integer("offset", 0...100_000, fallback: 0))
        case "inspect":
            let scope = try part([.summary, .body, .paragraph, .placeholder, .item, .shape, .page, .section])
            let index = try integer("index", fallback: 1)
            let offset = try integer("offset", 0...1_048_576, fallback: 0)
            guard (scope != .summary && scope != .body) || index == 1, scope != .summary || offset == 0
            else { throw AppleFailure.invalid }
            action = .inspect(scope, index, offset)
        case "create":
            action = try .create(string("template", 128), string("text", 65536, multiline: true))
        case "open": action = .open
        case "savecopy": action = .savecopy
        case "export":
            switch try required("format", 8) {
            case "pdf": action = .export(.pdf); suffix = "pdf"
            case "word": action = .export(.word); suffix = "docx"
            case "epub": action = .export(.epub); suffix = "epub"
            default: throw AppleFailure.invalid
            }
        case "replace":
            let scope = try part([.body, .item, .shape, .placeholder])
            let index = try integer("index", fallback: scope == .body ? 1 : nil)
            let tag = try string("tag", 1024)
            guard scope == .placeholder || tag == nil, scope != .body || index == 1,
                  let text = try string("text", 65536, required: true, multiline: true)
            else { throw AppleFailure.invalid }
            // A blank or omitted match cannot implicitly turn a partial edit
            // into a rewrite. The separate whole-object action must opt in.
            let find = try string("find", 4096, multiline: true)
            if values["whole"] != nil {
                consumed.insert("whole")
                guard values["whole"] == .bool(true), values["find"] == nil else { throw AppleFailure.invalid }
            } else if find == nil { throw AppleFailure.invalid }
            action = .replace(scope, index, tag: tag, find: find, text: text)
        case "paragraph":
            guard let text = try string("text", 8192, required: true),
                  text.rangeOfCharacter(from: .newlines) == nil else { throw AppleFailure.invalid }
            action = try .paragraph(integer("index"), text)
        case "style":
            let size = values["size"] == nil ? nil : try integer("size", 6...144)
            let font = try string("font", 256)
            guard font != nil || size != nil else { throw AppleFailure.invalid }
            action = try .style(part([.paragraph, .item, .shape]), integer("index"), font, size)
        case "table":
            guard let rows = try string("rows", 13000, multiline: true) else { throw AppleFailure.invalid }
            action = try .table(integer("page"), Self.table(rows))
        case "image":
            action = try .image(integer("page"), x: integer("x", 0...3000), y: integer("y", 0...3000),
                                width: integer("width", 1...3000), height: integer("height", 1...3000))
        case "page": action = .page
        case "section": action = .section
        default: throw AppleFailure.unsupported
        }
        version = ["templates", "inspect", "create"].contains(operation) ? nil : try required("version", 1024)
        if ["templates", "inspect", "open"].contains(operation) {
            name = nil
        } else {
            let filename = try required("name", 160)
            guard !filename.hasPrefix("."), !filename.hasPrefix("~"),
                  filename == filename.trimmingCharacters(in: .whitespacesAndNewlines),
                  filename.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\\")) == nil,
                  filename.hasSuffix("." + suffix) else { throw AppleFailure.invalid }
            name = filename
        }
        guard consumed.isSuperset(of: values.keys) else { throw AppleFailure.invalid }
    }

    private static func table(_ text: String) throws -> [[String]] {
        let rows = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n").map { $0.components(separatedBy: "\t") }
        guard let width = rows.first?.count, width <= 8, rows.count <= 12, rows.count * width <= 48,
              rows.allSatisfy({ $0.count == width }) else { throw AppleFailure.invalid }
        for cell in rows.joined() {
            let canonical = cell.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = canonical.first, !"=+-@".contains(first), cell.utf8.count <= 256,
                  cell.rangeOfCharacter(from: .newlines) == nil else { throw AppleFailure.invalid }
        }
        return rows
    }
}
