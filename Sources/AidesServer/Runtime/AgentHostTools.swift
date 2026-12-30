import AidesCore
import AidesExecution
import Foundation

/// The chat endpoint accepts no operation payload. Only an entire model response
/// in this grammar can request a step on the current attempt.
struct AgentHostAction: Sendable {
    enum Kind: String, Codable, Sendable {
        case search = "search_web", open = "open_url"
        case result = "read_result"
        case startIn = "terminal_start_in", resize = "terminal_resize", scrollback = "terminal_scrollback"
        case start = "terminal_start", read = "terminal_read", write = "terminal_write", stop = "terminal_stop"
    }
    let kind: Kind
    let value: String
    let offset: Int?
    let session: String?
    static let waitOptions = [1, 5, 15, 30]
    private(set) var waitSeconds: Int?
    struct Window: Encodable, Sendable {
        let columns: Int
        let rows: Int
        let directory: String?
        let command: String?
    }
    private(set) var window: Window?
    private(set) var reviewValue: String?


    init(_ text: String, access: AgentToolAccess) throws {
        let data = try SubagentProtocol.object(text, unsignedIntegersOnly: true, byteLimit: access.argumentLimit)
        try self.init(data, access: access)
    }

    init(_ call: ResponseFunctionCall, access: AgentToolAccess) throws {
        var data = try SubagentProtocol.object(call.arguments, unsignedIntegersOnly: true, byteLimit: access.argumentLimit)
        guard data["action"] == nil, call.name != Kind.open.rawValue || data["offset"] != nil,
              call.name != Kind.scrollback.rawValue || data["offset"] != nil,
              call.name != Kind.read.rawValue || data["waitSeconds"] != nil else {
            throw SubagentProtocol.Invalid()
        }
        data["action"] = .string(call.name)
        try self.init(data, access: access)
    }

    private init(_ data: [String: CJ], access: AgentToolAccess) throws {
        let invalid = SubagentProtocol.Invalid()
        guard let action = data["action"]?.stringValue, let kind = Kind(rawValue: action) else { throw invalid }
        func string(_ key: String, limit: Int = 3072) throws -> String {
            guard let raw = data[key]?.stringValue, !raw.isEmpty, raw.utf8.count <= limit,
                  !raw.utf8.contains(0) else { throw invalid }
            return raw
        }
        self.kind = kind
        session = data["session"]?.stringValue
        offset = kind == .open && data["offset"] == nil ? 0 : data["offset"]?.intValue
        func validSession() -> Bool {
            data["session"]?.stringValue?.wholeMatch(of: /T[1-9][0-9]?/) != nil
        }
        switch kind {
        case .result:
            guard data.count == 2, let step = data["step"]?.intValue,
                  (1...access.stepLimit).contains(step) else { throw invalid }
            value = String(step)
        case .search:
            guard access.web, data.count == 2 else { throw invalid }
            value = try string("query", limit: 512)
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw invalid }
            try CloudBoundary.validate(value)
        case .open:
            guard access.web, Set(data.keys).isSubset(of: ["action", "url", "offset"]),
                  let offset, offset >= 0 else { throw invalid }
            let url = try string("url", limit: 2048)
            guard Self.publicLink(url) else { throw invalid }
            value = url
        case .startIn, .resize:
            guard access.extended, let columns = data["columns"]?.intValue, let rows = data["rows"]?.intValue,
                  (1...1000).contains(columns), (1...1000).contains(rows) else { throw invalid }
            let dimensions: Window
            if kind == .startIn {
                guard data.count == 5 else { throw invalid }
                let directory = try string("directory", limit: 4096)
                guard directory.hasPrefix("/") else { throw invalid }
                value = try string("command", limit: access.inputLimit)
                try CloudBoundary.validate(value, local: true)
                try CloudBoundary.validate(directory, local: true)
                dimensions = Window(columns: columns, rows: rows, directory: directory, command: value)
            } else {
                guard validSession(), data.count == 4 else { throw invalid }
                value = ""
                dimensions = Window(columns: columns, rows: rows, directory: nil, command: nil)
            }
            window = dimensions
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            reviewValue = String(decoding: try encoder.encode(dimensions), as: UTF8.self)
        case .scrollback:
            guard access.extended, validSession(), Set(data.keys).isSubset(of: ["action", "session", "offset"]),
                  data["offset"] == nil || data["offset"] == .null || (offset ?? -1) >= 0 else { throw invalid }
            value = ""
        case .start:
            guard access.terminal, data.count == 2 else { throw invalid }
            value = try string("command", limit: access.inputLimit)
            try CloudBoundary.validate(value, local: true)
        case .read, .write, .stop:
            let wait = data["waitSeconds"]
            if let wait {
                guard kind == .read else { throw invalid }
                if wait != .null {
                    guard let seconds = wait.intValue, Self.waitOptions.contains(seconds) else { throw invalid }
                    waitSeconds = seconds
                }
            }
            guard access.terminal, validSession(),
                  data.count == (kind == .write || wait != nil ? 3 : 2) else { throw invalid }
            value = kind == .write ? try string("input", limit: access.inputLimit) : ""
            try CloudBoundary.validate(value, local: true)
        }
    }

    // The network implementation must also resolve, pin and validate each hop.
    static func publicLink(_ raw: String) -> Bool {
        raw.utf8.count <= 2048 && !raw.contains("<") && !raw.contains(">") &&
            (try? PublicWebURL.page(raw)) != nil
    }
}

/// This is the sole source of additional model blocks in the tool loop.
/// The live PTY identifiers, host login, approval and credentials never enter it.
struct AgentToolReceipt: Encodable, Sendable {
    struct Link: Encodable, Sendable {
        let title: String
        let url: String
        let snippet: String?
    }
    let action: String
    var resultNumber: Int?
    var error: String?
    var query: String?
    var command: String?
    var directory: String?
    var columns: Int?
    var rows: Int?
    var firstOffset: Int?
    var retainedEndOffset: Int?
    var fromStep: Int?
    var provider: String?
    var links: [Link]?
    var title: String?
    var url: String?
    var text: String?
    var tail: String?
    var omittedUTF8: [Int]?
    var gapOf: Int?
    var offset: Int?
    var nextOffset: Int?
    var endOffsetExclusive: Int?
    var endOfPage: Bool?
    var session: String?
    var waitSeconds: Int?
    var elapsedMilliseconds: Int?
    var newOutputBytes: Int?
    var awaitingInput: String?
    var unchangedReads: Int?
    var remainingSteps: Int?
    var running: Bool?
    var starting: Bool?
    var exitCode: Int32?
    var truncated: Bool?

    func block(_ index: Int) throws -> ContextBlock {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return ContextBlock(.progress, citation: "tool\(index)", label: "Untrusted tool result",
                            text: String(decoding: try encoder.encode(self), as: UTF8.self))
    }

    static func webError(_ error: WebAccessError) -> String {
        switch error {
        case .unavailable: "service unavailable"
        case .blocked: "service refused or rate limited"
        case .timedOut: "request timed out"
        case .denied, .invalidURL: "URL denied"
        case .invalidOffset: "invalid or expired continuation"
        case .unsupported: "unsupported content"
        case .tooLarge: "response too large"
        }
    }
}

struct AgentToolSession: Sendable {
    let access: AgentToolAccess
    let web: any WebAccess
    let terminal: any TerminalAccess
    var native = false
    var original: ModelContext?
    // Once closed, no tool is offered or interpreted again on this attempt.
    var declined: AgentHostAction.Kind?
    var closedLiveSessions = false
    var seenCalls = Set<String>()
    var replay = [Int: ResponseFunctionCall]()
    var receipts = [AgentToolReceipt]()
    var touchedWeb = false
    var touchedTerminal = false
    var live = [String: UUID]()
    var starting = Set<String>()
    var interactive: [String] { live.keys.filter { !starting.contains($0) }.sorted() }
    var buffered = [String: UUID]()
    var retained = [String: UUID]()
    var blockedReplay = Set<UUID>()
    var scrollOffsets = [String: Set<Int>]()
    var control: (any TerminalSessionControl)? {
        access.extended ? terminal as? any TerminalSessionControl : nil
    }
    var sequence = 0
    var continuations = [String: Int]()
    // Only post-delivery-policy text. Never store PTY input or unapproved output.
    var originals = [Int: String]()
    var openedGaps = Set<Int>()

    func review(_ action: AgentHostAction, claim: ClaimedReply, model: ModelProfile) -> AgentActionPrompt? {
        switch action.kind {
        case .start, .startIn, .resize, .write: guard access.reviewEachAction || touchedWeb else { return nil }
        case .search, .open: guard access.reviewEachAction || touchedTerminal else { return nil }
        case .read, .stop, .result, .scrollback: return nil
        }
        return AgentActionPrompt(task: claim.run.id, action: action.kind.rawValue, value: action.reviewValue ?? action.value,
                                 offset: action.offset, session: action.session, offer: access.grant.offer, modelID: model.id)
    }

    mutating func execute(_ action: AgentHostAction, local: Bool,
                          authorize: @escaping @Sendable () async throws -> Void) async throws -> AgentToolReceipt {
        var receipt = AgentToolReceipt(action: action.kind.rawValue)
        do {
            try Task.checkCancellation()
            switch action.kind {
            case .result:
                guard let n = Int(action.value), let omitted = gap(n), openedGaps.insert(n).inserted else {
                    throw WebAccessError.invalidOffset
                }
                receipt.gapOf = n
                receipt.offset = omitted.start
                receipt.text = omitted.text
            case .search:
                touchedWeb = true
                receipt.query = action.value
                receipt.provider = access.grant.offer.searchProvider
                let hits = try await web.search(query: action.value)
                receipt.links = hits.prefix(6).compactMap { hit in
                    guard AgentHostAction.publicLink(hit.url) else { return nil }
                    return .init(title: String(hit.title.prefix(240)), url: hit.url, snippet: String(hit.snippet.prefix(512)))
                }
                if !hits.isEmpty && receipt.links?.isEmpty == true { receipt.error = "no safe result links" }
                receipt.truncated = hits.count != receipt.links?.count
            case .open:
                guard let start = action.offset, start == 0 || continuations[action.value] == start else {
                    throw WebAccessError.invalidOffset
                }
                touchedWeb = true
                let page = try await web.open(url: action.value, offset: start)
                let (end, overflow) = start.addingReportingOverflow(page.text.utf8.count)
                guard AgentHostAction.publicLink(page.url), !overflow, page.text.utf8.count <= 6144,
                      page.nextOffset.map({ $0 == end && $0 > start }) ?? true else { throw WebAccessError.denied }
                continuations[action.value] = nil
                continuations[page.url] = page.nextOffset
                receipt.title = String(page.title.prefix(240))
                receipt.url = page.url
                receipt.text = page.text
                receipt.offset = start
                receipt.nextOffset = page.nextOffset
                receipt.endOffsetExclusive = end
                receipt.endOfPage = page.nextOffset == nil
                receipt.truncated = page.nextOffset != nil
            case .scrollback:
                guard let control, let name = action.session, let id = retained[name],
                      !blockedReplay.contains(id), canRun(action) else { throw TerminalAccessError.missing }
                let page = try await control.scrollback(id: id, offset: action.offset)
                guard page.firstOffset >= 0, page.offset >= page.firstOffset,
                      page.nextOffset <= page.endOffset, page.nextOffset >= page.offset,
                      page.nextOffset - page.offset == page.text.utf8.count,
                      page.text.utf8.count <= TerminalOutput.frameBytes,
                      action.offset == nil || action.offset == page.offset else { throw TerminalAccessError.failed }
                receipt.session = name
                receipt.text = page.text
                receipt.firstOffset = page.firstOffset
                receipt.offset = page.offset
                receipt.endOffsetExclusive = page.nextOffset
                receipt.retainedEndOffset = page.endOffset
                receipt.nextOffset = page.nextOffset < page.endOffset ? page.nextOffset : nil
                receipt.truncated = page.offset > 0 || page.nextOffset < page.endOffset
                var cursors = Set((scrollOffsets[name] ?? []).filter { $0 >= page.firstOffset })
                cursors.insert(page.firstOffset)
                if let next = receipt.nextOffset { cursors.insert(next) }
                scrollOffsets[name] = cursors
            case .resize:
                guard let control, let name = action.session, !starting.contains(name), let id = live[name],
                      let window = action.window else { throw TerminalAccessError.missing }
                try await control.resize(id: id, columns: window.columns, rows: window.rows)
                receipt.session = name
                receipt.columns = window.columns
                receipt.rows = window.rows
            case .start, .startIn, .read, .write, .stop:
                touchedTerminal = true
                let began = ContinuousClock.now
                let frame: TerminalFrame
                let name: String
                let terminal = self.terminal
                if action.kind == .start || action.kind == .startIn {
                    guard starting.isEmpty else { throw TerminalAccessError.busy }
                    if action.kind == .startIn {
                        guard let control, let window = action.window, let directory = window.directory else {
                            throw TerminalAccessError.invalid
                        }
                        frame = try await terminal.monitoredFrame(authorize: authorize) {
                            try await control.start(command: action.value, directory: directory,
                                                    columns: window.columns, rows: window.rows)
                        }
                        receipt.directory = directory
                        receipt.columns = window.columns
                        receipt.rows = window.rows
                    } else {
                        frame = try await terminal.monitoredFrame(authorize: authorize) {
                            try await terminal.start(command: action.value)
                        }
                    }
                    sequence += 1
                    name = "T\(sequence)"
                    if (try? CloudBoundary.validate(action.value)) != nil {
                        receipt.command = action.value
                    }
                } else {
                    guard let handle = action.session,
                          let id = live[handle] ?? (action.kind == .read ? buffered[handle] : nil)
                    else { throw TerminalAccessError.missing }
                    name = handle
                    switch action.kind {
                    case .read:
                        if let seconds = action.waitSeconds {
                            receipt.waitSeconds = seconds
                            frame = try await terminal.monitoredFrame(authorize: authorize) {
                                try await terminal.read(id: id, waitSeconds: seconds)
                            }
                        } else {
                            frame = try await terminal.read(id: id)
                        }
                    case .write:
                        guard !starting.contains(name) else { throw TerminalAccessError.busy }
                        frame = try await terminal.write(id: id, input: action.value)
                    case .stop: frame = try await terminal.stop(id: id)
                    default: throw TerminalAccessError.invalid
                    }
                    guard frame.id == id else { throw TerminalAccessError.failed }
                }
                live[name] = frame.running ? frame.id : nil
                if frame.running && frame.starting {
                    starting.insert(name)
                    receipt.starting = true
                } else { starting.remove(name) }
                buffered[name] = !frame.running && frame.truncated ? frame.id : nil
                if let control, action.kind == .start || action.kind == .startIn {
                    let kept = await control.retainedIDs()
                    retained = retained.filter { kept.contains($0.value) }
                    if kept.contains(frame.id) {
                        retained[name] = frame.id
                        scrollOffsets[name] = [0]
                    }
                }
                receipt.session = name
                receipt.fromStep = receipts.firstIndex(where: { $0.session == name }).map { $0 + 1 } ?? receipts.count + 1
                receipt.text = frame.text
                receipt.running = frame.running
                receipt.exitCode = frame.exitCode
                receipt.truncated = frame.truncated
                if access.extended {
                    let elapsed = began.duration(to: .now).components
                    receipt.elapsedMilliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
                    receipt.newOutputBytes = frame.text.utf8.count
                    receipt.awaitingInput = frame.running && !frame.starting ? "unknown" : nil
                    receipt.remainingSteps = max(0, access.stepLimit - receipts.count - 1)
                    if action.kind == .read && frame.running && frame.text.isEmpty {
                        let preceding = receipts.last { $0.session == name }
                        receipt.unchangedReads = (preceding?.unchangedReads ?? 0) + 1
                    }
                }
            }
            try Task.checkCancellation()
            // Check the whole visible receipt before projecting or shortening it.
            if (try? CloudBoundary.validate(receipt.block(1).text, local: local)) == nil {
                // Never reconstruct suppressed output by reading a different
                // slice of the same terminal buffer on a later step.
                if let name = receipt.session, let id = retained.removeValue(forKey: name) {
                    blockedReplay.insert(id)
                    scrollOffsets.removeValue(forKey: name)
                }
                return .init(action: receipt.action, error: "result withheld by model delivery policy")
            }
        } catch is CancellationError { throw CancellationError() }
        catch let lost as ApprovalExpired { throw lost }
        catch let lost as ObsoleteAttempt { throw lost }
        catch let issue as WebAccessError {
            receipt.error = AgentToolReceipt.webError(issue)
        } catch let issue as TerminalAccessError {
            switch issue {
            case .missing, .closed: receipt.error = "session not running"
            case .busy: receipt.error = "terminal busy"
            case .invalid:
                if action.kind == .scrollback {
                    receipt.error = "scrollback offset no longer retained; request the current tail with null"
                } else {
                    receipt.error = "invalid terminal input"
                }
            case .failed: receipt.error = "terminal outcome unknown"
            }
        } catch { receipt.error = "tool failed, outcome unknown" }
        return receipt
    }
}
