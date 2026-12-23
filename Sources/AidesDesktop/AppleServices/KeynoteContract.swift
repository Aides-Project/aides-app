import AidesCore
import Foundation

struct KeynotePlan: Sendable {
    struct Content: Sendable {
        let layout: String
        let title: String
        let body: String
        let notes: String
    }

    struct Frame: Sendable {
        let x, y, width, height: Int
    }

    struct Chart: Sendable {
        let type: AEChart
        let rows, columns: [String]
        let values: [[Double]]
    }

    enum Change: Sendable {
        case create(String, Content)
        case add(Content)
        case duplicate(Int, after: Int)
        case move(Int, after: Int)
        case layout(Int, String)
        case text(Int, title: Bool, String)
        case notes(Int, String)
        case image(Int, Frame)
        case table(Int, [[String]])
        case chart(Int, Chart)
        case save
    }

    enum Action: Sendable {
        case themes(Int)
        case inspect(Int, notes: Bool)
        case open
        case edit(Change)
        case export(AEExport)
        case present(Int)
        case control(AEShow)
    }

    let action: Action
    let name: String?
    let version: String?

    var needsSource: Bool {
        if case .edit(.create) = action { return false }
        return true
    }

    var needsImage: Bool {
        if case .edit(.image) = action { return true }
        return false
    }

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.keynote", !call.authorization, call.mutation, call.approver != nil,
              !call.resource.isEmpty,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.accepts(input: call.input),
              var fields = call.input.objectValue else { throw AppleFailure.unauthorized }
        let invalid = AppleFailure.invalid
        func string(_ key: String, optional: Bool = false, limit: Int = 8192) throws -> String {
            guard let value = fields.removeValue(forKey: key) else {
                if optional { return "" }
                throw invalid
            }
            guard let s = value.stringValue, s.utf8.count <= limit, !s.utf8.contains(0) else { throw invalid }
            return s
        }
        func integer(_ key: String, _ limits: ClosedRange<Int> = 1...512, fallback: Int? = nil) throws -> Int {
            if let fallback, fields[key] == nil { return fallback }
            guard let n = fields.removeValue(forKey: key)?.intValue, limits.contains(n) else { throw invalid }
            return n
        }
        func content(_ creating: Bool) throws -> Content {
            let layout = try string("layout", optional: creating, limit: 256)
            guard creating || !layout.isEmpty else { throw invalid }
            return try Content(layout: layout, title: string("title", optional: true),
                               body: string("body", optional: true), notes: string("notes", optional: true))
        }
        switch call.operation {
        case "templates":
            action = try .themes(integer("offset", 0...4096, fallback: 0))
        case "inspect":
            let wantsNotes = fields.removeValue(forKey: "includeNotes") ?? .bool(false)
            guard let notes = wantsNotes.boolValue else { throw invalid }
            action = try .inspect(integer("slide", fallback: 1), notes: notes)
        case "create":
            action = try .edit(.create(string("theme", optional: true, limit: 128), content(true)))
        case "open": action = .open
        case "savecopy": action = .edit(.save)
        case "export":
            switch try string("format") {
            case "pdf": action = .export(.pdf)
            case "pptx": action = .export(.powerPoint)
            case "images": action = .export(.images)
            default: throw invalid
            }
        case "addslide": action = try .edit(.add(content(false)))
        case "duplicate": action = try .edit(.duplicate(integer("slide"), after: integer("after")))
        case "reorder":
            let i = try integer("slide"), after = try integer("after")
            guard i != after, i != after + 1 else { throw invalid }
            action = .edit(.move(i, after: after))
        case "layout":
            let layout = try string("layout", limit: 256)
            guard !layout.isEmpty else { throw invalid }
            action = try .edit(.layout(integer("slide"), layout))
        case "text":
            let part = try string("part")
            guard ["title", "body"].contains(part) else { throw invalid }
            action = try .edit(.text(integer("slide"), title: part == "title", string("text")))
        case "notes": action = try .edit(.notes(integer("slide"), string("text")))
        case "image":
            let frame = try Frame(x: integer("x", 0...9999), y: integer("y", 0...9999),
                                  width: integer("width", 1...10000), height: integer("height", 1...10000))
            action = try .edit(.image(integer("slide"), frame))
        case "table":
            action = try .edit(.table(integer("slide"), Self.grid(string("rows", limit: 16384), chart: false)))
        case "chart":
            let grid = try Self.grid(string("rows", limit: 16384), chart: true)
            action = try .edit(.chart(integer("slide"), Self.chart(string("kind"), grid: grid)))
        case "present": action = try .present(integer("slide"))
        case "next", "previous", "stop":
            guard let control = AEShow(rawValue: call.operation) else { throw invalid }
            action = .control(control)
        default: throw AppleFailure.unsupported
        }
        switch action {
        case .themes, .control, .inspect, .edit(.create): version = nil
        default:
            let revision = try string("version", limit: 1024)
            guard !revision.isEmpty else { throw invalid }
            version = revision
        }
        let suffix: String?
        switch action {
        case .edit: suffix = "key"
        case .export(.pdf): suffix = "pdf"
        case .export(.powerPoint): suffix = "pptx"
        case .export(.images): suffix = "zip"
        default: suffix = nil
        }
        if let suffix {
            let filename = try string("name", limit: 160)
            guard !filename.hasPrefix("."), !filename.hasPrefix("~"),
                  filename.trimmingCharacters(in: .whitespacesAndNewlines) == filename,
                  !filename.contains("/"), !filename.contains("\\"), !filename.contains(":"),
                  !filename.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }),
                  filename.lowercased().hasSuffix("." + suffix) else { throw invalid }
            name = filename
        } else { name = nil }
        guard fields.isEmpty else { throw invalid }
    }

    private static func grid(_ text: String, chart: Bool) throws -> [[String]] {
        let grid = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n").map { $0.components(separatedBy: "\t") }
        let width = grid[0].count
        guard grid.count <= 12, width <= 8, grid.count * width <= 48,
              !chart || (grid.count >= 2 && width >= 2) else { throw AppleFailure.invalid }
        for (y, row) in grid.enumerated() {
            guard row.count == width else { throw AppleFailure.invalid }
            for (x, cell) in row.enumerated() {
                let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
                guard cell.utf8.count <= 256, !cell.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
                }), !trimmed.isEmpty || (chart && x == 0 && y == 0) else { throw AppleFailure.invalid }
                if !chart || x == 0 || y == 0 {
                    guard !["=", "+", "-", "@"].contains(trimmed.prefix(1)) else { throw AppleFailure.invalid }
                }
            }
        }
        return grid
    }

    private static func chart(_ kind: String, grid: [[String]]) throws -> Chart {
        let type: AEChart = switch kind {
        case "bar": .bar
        case "line": .line
        case "pie": .pie
        default: throw AppleFailure.invalid
        }
        let values = try grid.dropFirst().map { row in
            try row.dropFirst().map { cell in
                guard cell.allSatisfy({ "0123456789.-+eE".contains($0) }),
                      let number = Double(cell), number.isFinite, abs(number) <= 1e15 else { throw AppleFailure.invalid }
                return number
            }
        }
        if type == .pie {
            guard values.count == 1, values[0].allSatisfy({ $0 >= 0 }),
                  values[0].contains(where: { $0 > 0 }) else { throw AppleFailure.invalid }
        }
        return Chart(type: type, rows: grid.dropFirst().map { $0[0] }, columns: Array(grid[0].dropFirst()), values: values)
    }
}
