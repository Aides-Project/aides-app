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
    private(set) var waitSeconds: Int?
    private(set) var waitForExit: Bool?
    struct Window: Encodable, Sendable {
        let columns: Int
        let rows: Int
        let directory: String?
        let command: String?
    }
    private(set) var window: Window?
    private(set) var reviewValue: String?

    // A pending launch is still the same command if its observation time or
    // initial PTY dimensions change. The literal directory is part of the job.
    var launchKey: String { Host.digest((window?.directory ?? "") + "\0" + value) }

    var hasSideEffect: Bool {
        switch kind {
        case .start, .startIn, .resize, .write, .stop: true
        case .search, .open, .read, .scrollback, .result: false
        }
    }

    /// Fingerprint only the parsed operation. The owner, attempt, destination
    /// and model are checked separately by the action review. Never persist
    /// raw commands, PTY input or provider arguments in the journal.
    func fingerprint() throws -> String {
        struct Parameters: Encodable {
            let kind: Kind
            let value: String
            let session: String?
            let offset, waitSeconds: Int?
            let waitForExit: Bool?
        }
        // A different observation time cannot turn a completed launch into
        // a new command when recovering after an interrupted attempt.
        return try TaskBasis.fingerprint(Parameters(kind: kind, value: reviewValue ?? value, session: session,
                                                   offset: offset, waitSeconds: kind == .read ? waitSeconds : nil,
                                                   waitForExit: kind == .read && waitForExit == true ? true : nil))
    }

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

    private init(_ fields: [String: CJ], access: AgentToolAccess) throws {
        let invalid = SubagentProtocol.Invalid()
        guard let action = fields["action"]?.stringValue, let kind = Kind(rawValue: action) else { throw invalid }
        var data = fields
        if let mode = data.removeValue(forKey: "waitForExit") {
            guard access.extended, kind == .start || kind == .startIn || kind == .read,
                  let enabled = mode.boolValue else { throw invalid }
            waitForExit = enabled
        }
        func string(_ key: String, limit: Int = 3072) throws -> String {
            guard let raw = data[key]?.stringValue, !raw.isEmpty, raw.utf8.count <= limit,
                  !raw.utf8.contains(0) else { throw invalid }
            return raw
        }
        self.kind = kind
        let wait = data["waitSeconds"]
        if let wait {
            guard kind == .read || (access.extended && (kind == .start || kind == .startIn)) else { throw invalid }
            if wait != .null {
                guard let seconds = wait.intValue else { throw invalid }
                waitSeconds = seconds
            }
        }
        guard TerminalWait.valid(waitSeconds, waitForExit: waitForExit == true) else { throw invalid }
        session = data["session"]?.stringValue
        offset = kind == .open && data["offset"] == nil ? 0 : data["offset"]?.intValue
        func validSession() -> Bool {
            guard let name = data["session"]?.stringValue, let number = Int(name.dropFirst()),
                  number > 0 else { return false }
            return name == "T\(number)"
        }
        func command() throws -> String {
            let raw = try string("command", limit: access.inputLimit)
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
            try CloudBoundary.validate(raw, local: true)
            return raw
        }
        switch kind {
        case .result:
            guard data.count == 2, let step = data["step"]?.intValue, step > 0,
                  access.stepLimit.map({ step <= $0 }) ?? true else { throw invalid }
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
                guard data.count == (wait == nil ? 5 : 6) else { throw invalid }
                let directory = try string("directory", limit: 4096)
                guard directory.hasPrefix("/") else { throw invalid }
                value = try command()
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
            guard access.terminal, data.count == (wait == nil ? 2 : 3) else { throw invalid }
            value = try command()
        case .read, .write, .stop:
            guard access.terminal, validSession(),
                  data.count == (kind == .write || wait != nil ? 3 : 2) else { throw invalid }
            value = kind == .write ? try string("input", limit: access.inputLimit) : ""
            if kind == .stop { reviewValue = session }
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
    var outcomeUnknown: Bool?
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
    var linksRemaining: Int?
    var cached: Bool?
    var unchangedSinceStep: Int?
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
    var waitForExit: Bool?
    var elapsedMilliseconds: Int?
    var newOutputBytes: Int?
    var awaitingInput: String?
    var unchangedReads: Int?
    var remainingSteps: Int?
    var running: Bool?
    var starting: Bool?
    var exitCode: Int32?
    var truncated: Bool?

    func fingerprint() throws -> String { try TaskBasis.fingerprint(self) }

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
    // Once a write has no trustworthy receipt, only observation of the
    // existing work remains possible. A new call ID is not a retry right.
    var effectsPaused = false
    var closedLiveSessions = false
    var seenCalls = Set<String>()
    var replay = [Int: ResponseFunctionCall]()
    var receipts = [AgentToolReceipt]()
    var touchedWeb = false
    var touchedTerminal = false
    var live = [String: UUID]()
    var starting = [String: String]() // alias to pending launch key
    var interactive: [String] { live.keys.filter { starting[$0] == nil }.sorted() }
    var buffered = [String: UUID]()
    var retained = [String: UUID]()
    var blockedReplay = Set<UUID>()
    var scrollOffsets = [String: Set<Int>]()
    var control: (any TerminalSessionControl)? {
        access.extended ? terminal as? any TerminalSessionControl : nil
    }
    var timedLaunch: (any TerminalLaunchWait)? { control as? any TerminalLaunchWait }
    var exitWait: (any TerminalExitWait)? { control as? any TerminalExitWait }
    var sequence = 0
    var continuations = [String: Set<Int>]()
    // Only the authorized, not-yet-shown suffix of a search. Each step with
    // linksRemaining offers read_result; it never repeats the search.
    var linkRemainders = [Int: ArraySlice<AgentToolReceipt.Link>]()
    var webResults = [String: (step: Int, digest: String)]()
    // Only post-delivery-policy text. Never store PTY input or unapproved output.
    var originals = [Int: String]()
    var openedGaps = Set<Int>()

    func review(_ action: AgentHostAction, claim: ClaimedReply, model: ModelProfile) -> AgentActionPrompt? {
        switch action.kind {
        case .start, .startIn, .resize, .write: guard access.reviewEachAction || touchedWeb else { return nil }
        case .search, .open: guard access.reviewEachAction || touchedTerminal else { return nil }
        case .stop: guard access.reviewEachAction else { return nil }
        case .read, .result, .scrollback: return nil
        }
        return AgentActionPrompt(task: claim.run.id, action: action.kind.rawValue, value: action.reviewValue ?? action.value,
                                 offset: action.offset, session: action.session, offer: access.grant.offer,
                                 modelID: model.id, attempt: claim.owner.attemptID)
    }

    private struct AuthorizationFailure: Error {
        let cause: any Error
    }

    mutating func execute(_ action: AgentHostAction, local: Bool,
                          authorize: @escaping @Sendable () async throws -> Void) async throws -> AgentToolReceipt {
        try Task.checkCancellation()
        guard canRun(action) else {
            return .init(action: action.kind.rawValue, error: "Unavailable action. No operation performed.")
        }
        // A revoked grant or obsolete attempt must escape the tool loop even
        // if the authorization callback throws the same error as an adapter.
        let monitored = action.kind == .start || action.kind == .startIn || action.waitSeconds != nil
        if !monitored { try await authorize() }
        let check: @Sendable () async throws -> Void = {
            do { try await authorize() }
            catch { throw AuthorizationFailure(cause: error) }
        }
        var receipt = AgentToolReceipt(action: action.kind.rawValue)
        var outputID: UUID?
        do {
            try Task.checkCancellation()
            switch action.kind {
            case .result:
                guard let n = Int(action.value) else { throw WebAccessError.invalidOffset }
                if let links = linkRemainders.removeValue(forKey: n) {
                    receipt.fromStep = n
                    receipt.links = Array(links)
                } else {
                    guard let omitted = gap(n) else { throw WebAccessError.invalidOffset }
                    openedGaps.insert(n)
                    receipt.gapOf = n
                    receipt.offset = omitted.start
                    receipt.text = omitted.text
                }
                receipt.cached = true
            case .search:
                touchedWeb = true
                receipt.query = action.value
                receipt.provider = access.grant.offer.searchProvider
                let hits = try await web.search(query: action.value)
                receipt.links = try hits.compactMap { hit in
                    try Task.checkCancellation()
                    guard AgentHostAction.publicLink(hit.url) else { return nil }
                    return .init(title: MwmblSearch.clipped(hit.title, to: 240), url: hit.url,
                                 snippet: MwmblSearch.clipped(hit.snippet, to: 768))
                }
                if !hits.isEmpty && receipt.links?.isEmpty == true { receipt.error = "no safe result links" }
                receipt.truncated = hits.count != receipt.links?.count
            case .open:
                guard let start = action.offset else { throw WebAccessError.invalidOffset }
                touchedWeb = true
                let page = try await web.open(url: action.value, offset: start)
                let (end, overflow) = start.addingReportingOverflow(page.text.utf8.count)
                guard AgentHostAction.publicLink(page.url), !overflow, page.text.utf8.count <= 6144,
                      page.nextOffset.map({ $0 == end && $0 > start }) ?? true else { throw WebAccessError.denied }
                if start == 0 {
                    continuations[action.value] = nil
                    continuations[page.url] = nil
                }
                if page.cached { receipt.cached = true }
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
                      !blockedReplay.contains(id) else { throw TerminalAccessError.missing }
                let page = try await control.scrollback(id: id, offset: action.offset)
                guard page.firstOffset >= 0, page.offset >= page.firstOffset,
                      page.nextOffset <= page.endOffset, page.nextOffset >= page.offset,
                      page.nextOffset - page.offset == page.text.utf8.count,
                      page.text.utf8.count <= TerminalOutput.frameBytes,
                      page.nextOffset == page.endOffset || page.nextOffset > page.offset,
                      action.offset.map({ $0 == page.offset }) ?? (page.nextOffset == page.endOffset)
                else { throw TerminalAccessError.failed }
                receipt.session = name
                receipt.text = page.text
                outputID = id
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
                guard let control, let name = action.session, starting[name] == nil, let id = live[name],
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
                let exitWait = self.exitWait
                receipt.waitForExit = action.waitForExit
                if action.kind == .start || action.kind == .startIn {
                    guard !starting.values.contains(action.launchKey) else { throw TerminalAccessError.busy }
                    if let seconds = action.waitSeconds {
                        guard let timedLaunch else { throw TerminalAccessError.invalid }
                        let window = action.window
                        receipt.waitSeconds = seconds
                        receipt.directory = window?.directory
                        receipt.columns = window?.columns
                        receipt.rows = window?.rows
                        frame = try await terminal.monitoredFrame(authorize: check) {
                            if let exitWait, let enabled = action.waitForExit {
                                return try await exitWait.start(command: action.value, directory: window?.directory,
                                                                columns: window?.columns ?? 100, rows: window?.rows ?? 32,
                                                                waitSeconds: seconds, waitForExit: enabled)
                            }
                            return try await timedLaunch.start(command: action.value, directory: window?.directory,
                                                               columns: window?.columns ?? 100, rows: window?.rows ?? 32,
                                                               waitSeconds: seconds)
                        }
                    } else if action.kind == .startIn {
                        guard let control, let window = action.window, let directory = window.directory else {
                            throw TerminalAccessError.invalid
                        }
                        frame = try await terminal.monitoredFrame(authorize: check) {
                            try await control.start(command: action.value, directory: directory,
                                                    columns: window.columns, rows: window.rows)
                        }
                        receipt.directory = directory
                        receipt.columns = window.columns
                        receipt.rows = window.rows
                    } else {
                        frame = try await terminal.monitoredFrame(authorize: check) {
                            try await terminal.start(command: action.value)
                        }
                    }
                    guard !live.values.contains(frame.id), !buffered.values.contains(frame.id),
                          !retained.values.contains(frame.id), !blockedReplay.contains(frame.id)
                    else { throw TerminalAccessError.failed }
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
                            frame = try await terminal.monitoredFrame(authorize: check) {
                                if let exitWait, let enabled = action.waitForExit {
                                    return try await exitWait.read(id: id, waitSeconds: seconds, waitForExit: enabled)
                                }
                                return try await terminal.read(id: id, waitSeconds: seconds)
                            }
                        } else {
                            frame = try await terminal.read(id: id)
                        }
                    case .write:
                        guard starting[name] == nil else { throw TerminalAccessError.busy }
                        frame = try await terminal.write(id: id, input: action.value)
                    case .stop: frame = try await terminal.stop(id: id)
                    default: throw TerminalAccessError.invalid
                    }
                    guard frame.id == id, !frame.running || buffered[name] == nil,
                          !frame.starting || starting[name] != nil else { throw TerminalAccessError.failed }
                    if buffered[name] != nil,
                       let previous = receipts.last(where: { $0.session == name && $0.exitCode != nil }),
                       previous.exitCode != frame.exitCode { throw TerminalAccessError.failed }
                }
                // Do not adopt a handle, exit status, or data from a malformed
                // frame. Stopping can be acknowledged without a known code.
                guard frame.text.utf8.count <= TerminalOutput.frameBytes,
                      !frame.starting || frame.running,
                      action.kind == .stop ? !frame.running : frame.running == (frame.exitCode == nil)
                else { throw TerminalAccessError.failed }
                live[name] = frame.running ? frame.id : nil
                if frame.running && frame.starting {
                    if action.kind == .start || action.kind == .startIn { starting[name] = action.launchKey }
                    receipt.starting = true
                } else { starting[name] = nil }
                buffered[name] = !frame.running && frame.truncated ? frame.id : nil
                if let control, action.kind == .start || action.kind == .startIn {
                    let kept = await control.retainedIDs()
                    retained = retained.filter { kept.contains($0.value) }
                    scrollOffsets = scrollOffsets.filter { retained[$0.key] != nil }
                    if kept.contains(frame.id) {
                        retained[name] = frame.id
                        scrollOffsets[name] = [0]
                    }
                }
                receipt.session = name
                outputID = frame.id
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
                    receipt.remainingSteps = access.stepLimit.map { max(0, $0 - receipts.count - 1) }
                    if action.kind == .read && frame.running && frame.text.isEmpty {
                        let preceding = receipts.last { $0.session == name }
                        receipt.unchangedReads = (preceding?.unchangedReads ?? 0) + 1
                    }
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch let failure as AuthorizationFailure { throw failure.cause }
        catch let lost as ApprovalExpired { throw lost }
        catch let lost as ObsoleteAttempt { throw lost }
        catch let issue as WebAccessError where !action.hasSideEffect {
            if issue == .invalidOffset && action.kind == .open { continuations[action.value] = nil }
            receipt.error = AgentToolReceipt.webError(issue)
        } catch let issue as TerminalAccessError {
            switch issue {
            case .missing: receipt.error = "session not running"
            case .notStarted where action.kind == .start || action.kind == .startIn:
                // Only failure before posix_spawn returned a child has this
                // guarantee. Missing receipts after dispatch remain unknown.
                receipt = .init(action: receipt.action, error: "Could not start the terminal command. No process launched.")
            case .closed, .failed, .notStarted:
                receipt = .init(action: receipt.action, error: "terminal outcome unknown",
                                outcomeUnknown: action.hasSideEffect ? true : nil)
            case .busy: receipt.error = "terminal busy"
            case .invalid:
                if action.kind == .scrollback {
                    receipt.error = "scrollback offset no longer retained; request the current tail with null"
                } else {
                    receipt.error = "invalid terminal input"
                }
            }
        } catch {
            receipt = .init(action: receipt.action, error: "tool failed, outcome unknown",
                            outcomeUnknown: action.hasSideEffect ? true : nil)
        }
        try Task.checkCancellation()
        if !monitored {
            do { try await authorize() }
            catch is SteeringChanged where access.reviewEachAction {
                // An ordinary action already completed. The loop journals this
                // receipt, then checks steering again before using any output.
            }
        }
        // Check the whole visible receipt before projecting or shortening it.
        if outputID.map(blockedReplay.contains) == true ||
            (try? CloudBoundary.validate(receipt.block(1).text, local: local)) == nil {
            // Never reconstruct suppressed output by reading a different
            // slice of the same terminal buffer on a later step.
            if let name = receipt.session, let id = outputID {
                blockedReplay.insert(id)
                retained.removeValue(forKey: name)
                scrollOffsets.removeValue(forKey: name)
            }
            receipt = .init(action: receipt.action, error: "result withheld by model delivery policy",
                            outcomeUnknown: action.hasSideEffect ? true : nil)
        }
        // A URL or cursor in a withheld receipt must not enter a later menu.
        if action.kind == .open, let url = receipt.url, let next = receipt.nextOffset {
            continuations[url, default: []].insert(next)
        }
        if (action.kind == .search || action.kind == .open), receipt.error == nil {
            // Compare the same authorized query or exact URL and byte offset.
            // Identical text at a different cursor is a distinct observation.
            let key = try action.fingerprint()
            let digest = try receipt.fingerprint()
            if let earlier = webResults[key], earlier.step <= receipts.count, earlier.digest == digest {
                receipt.unchangedSinceStep = earlier.step
            }
            webResults[key] = (receipts.count + 1, digest)
        }
        if receipt.outcomeUnknown == true { effectsPaused = true }
        return receipt
    }
}
