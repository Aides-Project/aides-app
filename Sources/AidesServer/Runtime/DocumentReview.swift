import AidesCore
import Foundation

/// Attempt-local inbox for explicitly delegated document checks.
/// Only the host can bind a job to one source and account for a dispatch.
/// The analyst may identify passages, never add facts or instructions.
struct DocumentReview: Sendable {
    struct Job: Sendable, Equatable {
        let id: UUID
        let document: UUID
        let version: Int
    }

    private struct Hit: Sendable {
        let source: SourceLocation
        let line: Int
        let text: String
    }

    private let owner: AttemptToken
    private let model: UUID
    private let jobs: [Job]
    private var callsByJob = [UUID: UUID]()
    private var findings = [UUID: [Hit]]()
    private var labels = [UUID: Set<String>]()

    private static func field(_ text: String) -> (name: String, value: String)? {
        guard let split = text.firstIndex(where: { ":：=".contains($0) }) else { return nil }
        let name = text[..<split].trimmingCharacters(in: .whitespaces)
        let value = text[text.index(after: split)...].trimmingCharacters(in: .whitespaces)
        guard name.utf8.count <= 64, name.contains(where: \.isLetter), !value.isEmpty else { return nil }
        return (name, value)
    }

    /// A verbatim location alone cannot establish a cross-source comparison.
    /// Flag a skipped counterpart when the same field is present here but
    /// the two analysts pointed at entirely different fields.
    var uncheckedComparisons: Set<UUID> {
        let selected = findings.mapValues { rows in Set(rows.compactMap { Self.field($0.text)?.name }) }
        return Set(selected.compactMap { id, fields in
            guard !fields.isEmpty, let available = labels[id] else { return nil }
            return selected.contains(where: { other, names in
                id != other && fields.isDisjoint(with: names) && !available.isDisjoint(with: names)
            }) ? id : nil
        })
    }

    init(owner: AttemptToken, model: UUID, jobs: [Job]) throws {
        guard AnalysisWorkerProgress.supportedCounts.contains(jobs.count),
              Set(jobs.map(\.id)).count == jobs.count, Set(jobs.map(\.document)).count == jobs.count
        else { throw ObsoleteAttempt() }
        self.owner = owner
        self.model = model
        self.jobs = jobs
    }

    enum Outcome { case matched, noMatch, invalid }

    /// Bound by the host at the lookup boundary, before any returned lines
    /// are collected. Two originals can contain exactly the same evidence.
    mutating func bind(_ call: UUID, to job: Job) throws {
        guard jobs.contains(job), findings[job.id] == nil, callsByJob[job.id] == nil,
              !callsByJob.values.contains(call) else { throw ObsoleteAttempt() }
        callsByJob[job.id] = call
    }

    /// A failed or malformed result closes only its own slot. An obsolete or
    /// duplicate envelope must never advance progress or replace a finding.
    @discardableResult
    mutating func collect(_ id: UUID, call: UUID?, note: String?, calls: [UUID: ModelCallRecord],
                          items: [ContextItem]) throws -> Outcome {
        guard let job = jobs.first(where: { $0.id == id }), findings[id] == nil,
              callsByJob[id] == call else { throw ObsoleteAttempt() }
        if let call {
            guard let receipt = calls[call], receipt.taskID == owner.taskID, receipt.attemptID == owner.attemptID,
                  receipt.modelID == model, receipt.purpose == .lookup, receipt.dispatchedAt != nil,
                  receipt.receivedAt != nil else { throw ObsoleteAttempt() }
        } else if note != nil { throw ObsoleteAttempt() }

        findings[id] = []
        guard let note, note.utf8.count <= 1024 else { return .invalid }
        if note == "[]" { return .noMatch }
        let quotes = note.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...2).contains(quotes.count), Set(quotes).count == quotes.count,
              quotes.allSatisfy({ !$0.isEmpty }) else { return .invalid }
        var hits = [Hit]()
        var keys = Set<String>()
        let parts = items.filter { $0.required && $0.kind == .reference && $0.source.id == job.document }
        var cutStart = false
        for (offset, item) in parts.enumerated() {
            guard item.source.version == job.version else { throw ObsoleteAttempt() }
            try Task.checkCancellation()
            let cuts = offset + 1 < parts.count ? Passage.splitRows(between: item, and: parts[offset + 1])
                : (end: false, start: false)
            let lines = item.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, line) in lines.enumerated() {
                if index == 0 && cutStart || index == lines.count - 1 && cuts.end { continue }
                let text = line.trimmingCharacters(in: .whitespaces)
                if keys.count < 128, let label = Self.field(text)?.name { keys.insert(label) }
                guard quotes.contains(where: { $0.utf8.elementsEqual(text.utf8) }) else { continue }
                // A repeated line, including an overlapping page slice, is
                // not a unique location. Keep the original references only.
                guard !hits.contains(where: { $0.text == text }) else { return .invalid }
                hits.append(.init(source: item.source, line: index + 1, text: text))
            }
            cutStart = cuts.start
        }
        guard hits.count == quotes.count else { return .invalid }
        labels[id] = keys
        findings[id] = hits
        return .matched
    }

    /// Use the parent's citations, never a child-local key. No model text
    /// or document content is copied into this navigation hint.
    func summary(_ sources: [ContextCitation]) throws -> String {
        guard findings.count == jobs.count else { throw ObsoleteAttempt() }
        let unchecked = uncheckedComparisons
        var pointers = [String]()
        var fields = [String: [(document: UUID, value: String)]]()
        var differs = false
        for job in jobs {
            let citations = sources.filter {
                $0.kind == .reference && $0.location.id == job.document && $0.location.version == job.version
            }
            guard let first = citations.first, let hits = findings[job.id] else { throw ObsoleteAttempt() }
            if hits.isEmpty { pointers.append("No verified match for document starting at " + first.id) }
            if unchecked.contains(job.id) {
                pointers.append("Unconfirmed comparison for " + first.id + ". Recheck the corresponding field in the original")
            }
            for hit in hits {
                let matches = citations.filter { $0.location == hit.source }
                guard matches.count == 1, let key = matches.first?.id else { throw ObsoleteAttempt() }
                pointers.append("\(key) line \(hit.line)")
                // Only compare literal key/value rows. Similar labels or
                // differing values alone never decide which source applies.
                guard let (name, value) = Self.field(hit.text) else { continue }
                if fields[name]?.contains(where: { $0.document != job.document && $0.value != value }) == true {
                    differs = true
                }
                fields[name, default: []].append((job.document, value))
            }
        }
        let warning = differs ? " Matching labels have different values. Check scope and time before choosing." : ""
        return "Check the originals. Count lines within each reference, including blanks. " +
            pointers.joined(separator: "; ") + "." + warning
    }
}
