import Foundation

enum LayoutError: Error {
    case grammar, budget, style, shape, binding
}

struct CanvasElement {
    let name: String
    let attributes: [String: String]
    let children: [CanvasElement]
    let text: String

    func allows(_ keys: Set<String>) throws {
        guard attributes.keys.allSatisfy(keys.contains) else { throw LayoutError.grammar }
    }

    func require(_ key: String) throws -> String {
        guard let value = attributes[key], !value.isEmpty else { throw LayoutError.grammar }
        return value
    }
}

/// Strict XML-shaped fragment grammar. Parse UTF-8 directly so there is
/// no encoding detection, error recovery, DTD, namespace or resolver.
struct CanvasMarkup {
    private let bytes: [UInt8]
    private var position = 0
    private var nodesLeft = 256

    init(_ source: String) throws {
        guard source.utf8.count <= 65_536 else { throw LayoutError.budget }
        bytes = Array(source.utf8)
        guard bytes.allSatisfy({ $0 >= 32 || Self.space($0) }) else { throw LayoutError.grammar }
    }

    mutating func parse() throws -> [CanvasElement] {
        var roots = [CanvasElement]()
        skipSpace()
        while position < bytes.count {
            roots.append(try element(depth: 0))
            skipSpace()
        }
        guard !roots.isEmpty else { throw LayoutError.grammar }
        return roots
    }

    private mutating func element(depth: Int) throws -> CanvasElement {
        guard depth < 8, nodesLeft > 0 else { throw LayoutError.budget }
        nodesLeft -= 1
        try expect(60) // <
        let tag = try name()
        var attributes = [String: String]()
        while true {
            let start = position
            skipSpace()
            if take(62) { break } // >
            if take(47) { // />
                try expect(62)
                return CanvasElement(name: tag, attributes: attributes, children: [], text: "")
            }
            guard position > start, attributes.count < 12 else { throw LayoutError.grammar }
            let key = try name()
            guard attributes[key] == nil else { throw LayoutError.grammar }
            skipSpace()
            try expect(61)
            skipSpace()
            guard position < bytes.count, [34, 39].contains(bytes[position]) else { throw LayoutError.grammar }
            let quote = bytes[position]
            position += 1
            attributes[key] = try literal(until: quote, limit: key == "points" ? 16_384 : 512)
            try expect(quote)
        }
        var children = [CanvasElement]()
        var text = ""
        while true {
            let value = try literal(until: 60, limit: 4096).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                guard children.isEmpty, text.isEmpty else { throw LayoutError.grammar }
                text = value
            }
            try expect(60)
            if take(47) {
                guard try name() == tag else { throw LayoutError.grammar }
                skipSpace()
                try expect(62)
                return CanvasElement(name: tag, attributes: attributes, children: children, text: text)
            }
            guard text.isEmpty else { throw LayoutError.grammar }
            position -= 1
            children.append(try element(depth: depth + 1))
        }
    }

    private mutating func literal(until end: UInt8, limit: Int) throws -> String {
        let start = position
        var result = [UInt8]()
        while position < bytes.count, bytes[position] != end {
            guard position - start < limit, bytes[position] != 60 else { throw LayoutError.grammar }
            if take(38) {
                let entity = try name()
                try expect(59)
                switch entity {
                case "amp": result.append(38)
                case "lt": result.append(60)
                case "gt": result.append(62)
                case "quot": result.append(34)
                case "apos": result.append(39)
                default: throw LayoutError.grammar
                }
            } else {
                result.append(bytes[position])
                position += 1
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    private mutating func name() throws -> String {
        let start = position
        while position < bytes.count, Self.identifier(bytes[position]) { position += 1 }
        guard (1...64).contains(position - start) else { throw LayoutError.grammar }
        return String(decoding: bytes[start..<position], as: UTF8.self)
    }

    static func identifier(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    private static func space(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }
    private mutating func skipSpace() {
        while position < bytes.count, Self.space(bytes[position]) { position += 1 }
    }
    private mutating func take(_ byte: UInt8) -> Bool {
        guard position < bytes.count, bytes[position] == byte else { return false }
        position += 1
        return true
    }
    private mutating func expect(_ byte: UInt8) throws {
        guard take(byte) else { throw LayoutError.grammar }
    }
}

extension CanvasLayout {
    public struct Style: Sendable {
        public private(set) var grid = false
        public private(set) var gap = 10
        public private(set) var padding = 0
        public private(set) var radius = 0
        public private(set) var color: UInt32?
        public private(set) var background: UInt32?

        static func parse(_ css: String?) throws -> [String: Self] {
            guard let css else { return [:] }
            guard css.utf8.count <= 8192 else { throw LayoutError.budget }
            var rules = [String: Self]()
            var rest = css.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            while !rest.isEmpty {
                guard rules.count < 64, rest.first == ".", let start = rest.firstIndex(of: "{"),
                      let end = rest.firstIndex(of: "}"), start < end else { throw LayoutError.style }
                let selector = rest[..<start].dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...64).contains(selector.utf8.count), selector.utf8.allSatisfy(CanvasMarkup.identifier),
                      rules[selector] == nil else { throw LayoutError.style }
                var style = Self()
                var seen = Set<String>()
                for pair in rest[start..<end].dropFirst().split(separator: ";") {
                    let fields = pair.split(separator: ":", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if fields == [""] { continue }
                    guard fields.count == 2, seen.insert(fields[0]).inserted else { throw LayoutError.style }
                    let value = fields[1]
                    switch fields[0] {
                    case "display":
                        guard ["grid", "block"].contains(value) else { throw LayoutError.style }
                        style.grid = value == "grid"
                    case "gap": style.gap = try pixels(value)
                    case "padding": style.padding = try pixels(value)
                    case "border-radius": style.radius = try pixels(value)
                    case "background-color": style.background = try rgb(value)
                    case "color": style.color = try rgb(value)
                    default: throw LayoutError.style
                    }
                }
                guard !seen.isEmpty else { throw LayoutError.style }
                rules[selector] = style
                rest = rest[rest.index(after: end)...].drop(while: { $0.isWhitespace })
            }
            guard !rules.isEmpty else { throw LayoutError.style }
            return rules
        }

        private static func pixels(_ value: String) throws -> Int {
            guard value.hasSuffix("px"), let n = Int(value.dropLast(2)), (0...32).contains(n)
            else { throw LayoutError.style }
            return n
        }

        static func rgb(_ value: String) throws -> UInt32 {
            guard value.utf8.count == 7, value.first == "#", value.dropFirst().allSatisfy(\.isHexDigit),
                  let rgb = UInt32(value.dropFirst(), radix: 16) else { throw LayoutError.style }
            return rgb
        }
    }
}
