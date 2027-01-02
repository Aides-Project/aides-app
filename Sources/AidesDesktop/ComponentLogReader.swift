import AidesCore
import AppKit
import Observation

struct ComponentLogFilter: Equatable {
    static let levels = ["all", "trace", "debug", "info", "warn", "error", "fatal"]
    var level = "all"
    var keyword = ""
    var source = ""
    var from = ""
    var to = ""
    var limit = 50

    var valid: Bool {
        guard Self.levels.contains(level), (1...100).contains(limit),
              [source, keyword, from, to].allSatisfy({
                  $0.utf8.count <= 128 && ComponentContentText.safe($0, multiline: false)
              }) else { return false }
        func timestamp(_ text: String, fallback: Date) -> Date? {
            if text.isEmpty { return fallback }
            guard text.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)/) != nil else {
                return nil
            }
            return try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
        }
        guard let start = timestamp(from, fallback: .distantPast), let end = timestamp(to, fallback: .distantFuture)
        else { return false }
        return start <= end
    }

    func input(handle: String, mode: String, cursor: String?) -> ComponentJSON {
        ComponentJSON.object(["handle": .string(handle), "mode": .string(mode), "limit": .number(Double(limit)),
            "level": .string(level), "keyword": .string(keyword), "source": .string(source),
            "from": .string(from), "to": .string(to)]).updating("cursor", cursor.map(ComponentJSON.string))
    }
}

/// File names and redacted messages are display-only. Handles and references
/// never become view IDs, template inputs, accessibility strings or Chat data.
@MainActor @Observable
final class ComponentLogReader {
    struct File: Identifiable {
        let id = UUID()
        let name: String
        fileprivate let handle: String
    }

    struct Row: Identifiable {
        let id = UUID()
        let line: Int
        let time, level, source, message: String
        fileprivate var reference: String?
        var canCopy: Bool { reference != nil }
    }

    enum Failure: String { case unavailable, rotated, truncated }
    enum Read { case list, first, tail, next, resume }

    private(set) var ticket = UUID()
    private(set) var pending: Read?
    private(set) var session: ComponentLogSession?
    private(set) var page: ComponentPage?
    private(set) var files = [File]()
    private(set) var offset = 0
    private(set) var nextOffset: Int?
    private(set) var rows = [Row]()
    private(set) var summary: ComponentJSON?
    private(set) var copied: UUID?
    private(set) var more = false
    private(set) var partial = false
    private(set) var failure: Failure?
    private(set) var following = false
    private var cursor: String?

    var selected: UUID? { didSet { if oldValue != selected { resetRows() } } }
    var filter = ComponentLogFilter() { didSet { if oldValue != filter { resetRows() } } }
    static func window(in binding: ComponentJSON) throws -> Int {
        guard let configured = binding["configuration"]?["window"] else { return 100 }
        guard let value = configured.intValue, (1...200).contains(value) else { throw ServerError.invalidResponse }
        return value
    }

    var loaded: Bool { cursor != nil }
    var canRead: Bool { selected != nil && filter.valid && pending == nil }
    var paused: Bool { following && pending == nil }
    var busy: Bool { pending != nil && (!following || cursor == nil) }

    /// Changing a filter or selection invalidates even a late answer for A → B → A.
    private func resetRows() {
        pause()
        cursor = nil
        rows = []
        copied = nil
        more = false
        partial = false
        following = false
    }

    func pause() {
        ticket = UUID()
        pending = nil
    }

    func reset(_ next: ComponentLogSession? = nil, offset: Int = 0) {
        selected = nil
        resetRows()
        filter = ComponentLogFilter()
        session = next
        page = nil
        files = []
        self.offset = offset
        nextOffset = nil
        summary = nil
        failure = nil
        if next != nil { pending = .list }
    }

    func start(_ read: Read) {
        guard canRead, session?.widget == false else { return }
        switch read {
        case .list: return
        case .first, .tail:
            resetRows()
            following = read == .tail
        case .next:
            guard !following, more, loaded else { return }
        case .resume:
            guard paused else { return }
        }
        pending = read
        ticket = UUID()
    }

    /// Keep the pasteboard local to this Mac. The host separately checks
    /// expiry, the exact file version, model selection and approval on use.
    @discardableResult
    func copy(_ id: UUID, current: ComponentLogSession?, to board: NSPasteboard = .general) -> Bool {
        guard let current, current == session,
              let reference = rows.first(where: { $0.id == id })?.reference else { return false }
        board.prepareForNewContents(with: .currentHostOnly)
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        guard board.setString(reference, forType: .string) else { return false }
        copied = id
        return true
    }

    /// SwiftUI owns the sole task. A disabled, hidden or changed lease
    /// cannot start a new read or commit a pending one, even after a pause.
    func run(_ token: UUID, client: ComponentClient, binding: ComponentJSON,
             current: () -> ComponentLogSession?,
             sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        guard ticket == token, let active = session, let request = pending else { return }
        func check() throws {
            try Task.checkCancellation()
            guard ticket == token, current() == active, client.displayEpoch(binding) == active.epoch else { throw CancellationError() }
        }
        func invoke(_ target: ComponentJSON, input: ComponentJSON, automatic: Bool) async throws -> ComponentJSON {
            try check()
            let response = try await client.pageRequest("invoke", binding: binding, fields: [
                "operation": .string(target.text("operation")), "source": .string(target.fieldID),
                "input": input, "readOnly": .bool(automatic), "requestID": .string(UUID().uuidString)
            ])
            try check()
            guard response.text("status") == "ok", let data = response["data"] else { throw ServerError.invalidResponse }
            return data
        }
        do {
            try check()
            if request == .list {
                let response = try await client.pageRequest("page", binding: binding)
                try check()
                let item = client.installations.first { $0["id"] == binding["installation"] }
                let loaded = try ComponentPage(response["page"] ?? .null,
                    tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
                guard active.accepts(loaded), let source = loaded.sources.first else { throw ServerError.invalidResponse }
                let window = try Self.window(in: binding)
                let input: ComponentJSON = active.widget ? .object(["window": .number(Double(window))]) :
                    .object(["offset": .number(Double(offset)), "limit": .number(100)])
                let result = try await invoke(source, input: input, automatic: true)
                if active.widget {
                    guard result.items("items").count == 1, let row = result.items("items").first,
                          let count = row["errors"]?.intValue, (0...window).contains(count),
                          let date = try? Date.ISO8601FormatStyle().parse(row.text("asOf"))
                    else { throw ServerError.invalidResponse }
                    summary = .object(["items": .array([.object([
                        "errors": .number(Double(count)), "asOf": .string(date.ISO8601Format())
                    ])])])
                } else {
                    try loadFiles(result)
                }
                page = loaded
                pending = nil
                return
            }
            guard let action = page?.content.items("actions").first,
                  let file = files.first(where: { $0.id == selected }) else { throw ServerError.invalidResponse }
            repeat {
                let mode = cursor == nil ? (following ? "tail" : "first") : "next"
                let data = try await invoke(action, input: filter.input(handle: file.handle, mode: mode, cursor: cursor),
                                            automatic: false)
                if let stop = Failure(rawValue: data.text("status")) {
                    reset()
                    failure = stop
                    return
                }
                try receive(data)
                if !following { pending = nil; return }
                try await sleep(.seconds(2))
                try check()
            } while true
        } catch {
            guard token == ticket else { return }
            reset()
            if !Task.isCancelled && current() == active { failure = .unavailable }
        }
    }

    private static func token(_ text: String) -> Bool {
        guard (1...2048).contains(text.utf8.count), let bytes = Data(base64Encoded: text) else { return false }
        return bytes.base64EncodedString() == text
    }

    private func loadFiles(_ response: ComponentJSON) throws {
        guard let items = response["items"]?.arrayValue, items.count <= 100,
              let next = response["offset"]?.intValue, next == offset + items.count,
              let more = response["more"]?.boolValue, !more || (items.count == 100 && next <= 10_000)
        else { throw ServerError.invalidResponse }
        files = try items.map { file in
            let name = file.text("name"), handle = file.text("handle")
            guard !name.isEmpty, !name.contains("/"), ComponentContentText.safe(name, multiline: false),
                  Self.token(handle) else { throw ServerError.invalidResponse }
            return File(name: name, handle: handle)
        }
        nextOffset = more ? next : nil
    }

    private func receive(_ response: ComponentJSON) throws {
        guard response.text("status") == "ok", let items = response["items"]?.arrayValue,
              items.count <= filter.limit, Self.token(response.text("cursor")),
              let more = response["more"]?.boolValue, let partial = response["partial"]?.boolValue
        else { throw ServerError.invalidResponse }
        let batch = try items.map { item -> Row in
            guard let number = item["line"]?.intValue, number >= 0,
                  ["time","level","source","message"].allSatisfy({ key in
                      guard let text = item[key]?.stringValue else { return false }
                      return text.utf8.count <= 4096 && ComponentContentText.safe(text, multiline: false)
                  }) else { throw ServerError.invalidResponse }
            let text = item.text("message"), ref = item.text("reference")
            let valid = number > 0 && !text.isEmpty && text != "[redacted]" && text.utf8.count <= 2048 && Self.token(ref)
            return Row(line: number, time: item.text("time"), level: item.text("level"),
                       source: item.text("source"), message: text, reference: valid ? ref : nil)
        }
        if following {
            if !batch.isEmpty {
                // Appended data changes the file version, expiring earlier references.
                for index in rows.indices { rows[index].reference = nil }
                copied = nil
                rows = Array((rows + batch).suffix(300))
            }
        } else {
            rows = batch
            copied = nil
        }
        cursor = response.text("cursor")
        self.more = more
        self.partial = partial || (following && self.partial)
    }
}
