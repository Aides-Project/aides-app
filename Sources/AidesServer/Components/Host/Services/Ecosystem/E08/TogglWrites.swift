import AidesCore
import Foundation

/// Held only in memory. A restart invalidates previews. Serialize account-wide
/// transitions even when two Areas use separate connections to the same user.
actor TogglGuard {
    static let shared = TogglGuard()
    private var busy = Set<Int>()
    private var deadlines = [Int:ContinuousClock.Instant]()
    private var reviews = [String:(digest:String, deadline:ContinuousClock.Instant)]()

    func perform(user: Int, change: @Sendable () async throws -> CJ) async throws -> CJ {
        guard busy.insert(user).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(user) }
        return try await change()
    }

    func check(user: Int) throws {
        if let until = deadlines[user], until > .now { throw ComponentAdapterError.unavailable }
    }

    func wait(user: Int, seconds: Int) {
        deadlines = deadlines.filter { $0.value > .now }
        let limit = ContinuousClock.now.advanced(by: .seconds(min(3600, max(1,seconds))))
        deadlines[user] = max(deadlines[user] ?? limit, limit)
    }

    func issue(_ digest: String) throws -> String {
        reviews = reviews.filter { $0.value.deadline > .now }
        guard reviews.count < 512 else { throw ComponentAdapterError.limit }
        let pin = UUID().uuidString
        reviews[pin] = (digest, ContinuousClock.now.advanced(by:.seconds(300)))
        return pin
    }

    func consume(_ pin: String, digest: String) throws {
        guard let review = reviews.removeValue(forKey: pin), review.deadline > .now, review.digest == digest
        else { throw ComponentAdapterError.conflict }
    }
}

struct TogglChange: Sendable {
    let mode: String
    let entry: String
    let title: String
    let tags: [String]?
    let start: Date?
    let stop: Date?

    init(mode: String, input: CJ, now: Date) throws {
        guard ["start","manual","stop","edit"].contains(mode) else { throw ComponentAdapterError.invalid }
        self.mode = mode
        entry = input["entry"]?.stringValue ?? ""
        if mode == "edit" || mode == "stop" { _ = try TogglScope.id(entry) }
        else if !entry.isEmpty { throw ComponentAdapterError.invalid }
        title = input["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard title.utf8.count <= 512, title.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw ComponentAdapterError.invalid
        }
        let list = input["tags"]?.stringValue ?? ""
        if list.isEmpty { tags = nil }
        else if mode == "edit", list == "-" { tags = [] }
        else {
            let names = list.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) }
            guard names.count <= 12, Set(names.map { $0.lowercased() }).count == names.count,
                  names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 && $0.rangeOfCharacter(from:.controlCharacters) == nil })
            else { throw ComponentAdapterError.invalid }
            tags = names.sorted()
        }
        let begin = input["start"]?.stringValue ?? "", end = input["stop"]?.stringValue ?? ""
        if mode == "manual" || (mode == "edit" && (!begin.isEmpty || !end.isEmpty)) {
            let a = try TogglClock.parse(begin, input:true), b = try TogglClock.parse(end, input:true)
            guard a < b, b <= now, b.timeIntervalSince(a) <= 31 * 86400 else { throw ComponentAdapterError.invalid }
            start = a
            stop = b
        } else {
            guard begin.isEmpty, end.isEmpty else { throw ComponentAdapterError.invalid }
            start = nil
            stop = nil
        }
        if mode == "stop", !title.isEmpty || tags != nil { throw ComponentAdapterError.invalid }
    }

    func patch(existing: TogglEntry?) throws -> [String:CJ] {
        var fields = [String:CJ]()
        if !title.isEmpty, title != existing?.title { fields["description"] = .string(title) }
        if let tags, tags != existing?.tags { fields["tags"] = .array(tags.map(CJ.string)) }
        if let start, let stop, start != existing?.start || stop != existing?.stop {
            guard existing == nil || existing?.stop != nil else { throw ComponentAdapterError.conflict }
            fields["start"] = .string(start.ISO8601Format())
            fields["stop"] = .string(stop.ISO8601Format())
            fields["duration"] = .int(Int(stop.timeIntervalSince(start)))
        }
        if mode == "edit", fields.isEmpty { throw ComponentAdapterError.invalid }
        return fields
    }
}

extension TogglTrack {
    /// A fresh fetch at commit time must reconstruct the exact proposal.
    /// Track has no conditional transaction between this read and its write.
    func change(_ mode: String, input: CJ, name: String, authority: String, preview: Bool,
                gate: TogglGuard = .shared, now: Date = .now) async throws -> CJ {
        let change = try TogglChange(mode:mode, input:input, now:now)
        let old: TogglEntry?
        switch mode {
        case "start":
            guard case .idle = try await timer() else { throw ComponentAdapterError.conflict }
            old = nil
        case "manual":
            guard let from = change.start, let until = change.stop else { throw ComponentAdapterError.invalid }
            let rows = try await entries(from, until)
            guard !rows.contains(where: { $0.start == from && $0.stop == until }) else {
                throw ComponentAdapterError.conflict
            }
            old = nil
        case "edit": old = try await get(change.entry)
        case "stop":
            guard case let .running(active) = try await timer(), active.id == change.entry else {
                throw ComponentAdapterError.conflict
            }
            old = active
        default: throw ComponentAdapterError.denied
        }
        let patch = try change.patch(existing: old)
        var review = old?.fields(scope) ?? [:]
        review["source"] = .string(scope.account)
        review["name"] = .string(name)
        review["mode"] = .string(mode)
        review["entry"] = .string(change.entry)
        review["nextTitle"] = .string(change.title.isEmpty ? old?.title ?? "" : change.title)
        review["nextTags"] = .string((change.tags ?? old?.tags ?? []).joined(separator:", "))
        review["nextStart"] = .string((change.start ?? old?.start)?.ISO8601Format() ?? "")
        review["nextStop"] = .string((change.stop ?? old?.stop)?.ISO8601Format() ?? "")
        let digest = try TaskBasis.fingerprint(CJ.object(["review":.object(review), "patch":.object(patch),
                                                          "authority":.string(authority)]))
        if preview {
            review[mode + "Pin"] = .string(try await gate.issue(digest))
            return .object(review)
        }
        guard let pin = input["pin"]?.stringValue else { throw ComponentAdapterError.denied }
        try await gate.consume(pin, digest:digest)
        if let old {
            let draft = SyncDraft(id:old.id, baseVersion:input["version"]?.stringValue ?? "", content:.object(patch))
            try draft.compare(remote:.object(old.fields(scope)), version:old.version).requireUnchanged()
        }
        let root = scope.root + ["time_entries"]
        let reply: CJ
        var liveStart: Date?
        if mode == "stop" {
            reply = try await fetch(root + [change.entry,"stop"], command:.patch(.object([:])))
        } else if mode == "edit" {
            reply = try await fetch(root + [change.entry], command:.replace(.object(patch)))
        } else {
            var body = patch
            body["created_with"] = .string("Aides")
            body["workspace_id"] = .int(scope.workspace)
            body["project_id"] = scope.project == 0 ? .null : .int(scope.project)
            if mode == "start" {
                let instant = Date(timeIntervalSince1970:floor(Date.now.timeIntervalSince1970))
                body["start"] = .string(instant.ISO8601Format())
                body["duration"] = .int(-1)
                liveStart = instant
            }
            reply = try await fetch(root, command:.post(.object(body)))
        }
        do {
            let accepted = try TogglEntry(reply, in:scope)
            guard old == nil || accepted.id == old?.id else { throw ComponentAdapterError.unknown }
            let saved = try await get(accepted.id)
            guard accepted == saved, saved.version != old?.version,
                  saved.title == review["nextTitle"]?.stringValue,
                  saved.tags == (change.tags ?? old?.tags ?? []),
                  saved.start == (liveStart ?? change.start ?? old?.start),
                  mode == "stop" ? saved.stop != nil : saved.stop == (change.stop ?? old?.stop)
            else { throw ComponentAdapterError.unknown }
            var receipt = saved.fields(scope)
            receipt["source"] = .string(scope.account)
            return .object(receipt)
        } catch { throw ComponentAdapterError.unknown }
    }
}
