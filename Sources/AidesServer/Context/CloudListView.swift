import AidesCore
import Foundation

/// Rendering, not access control. The local checkpoint, citation, digest and
/// coverage checks continue to use the exact, unmodified storage result.
enum CloudListView {
    case presence(RecordRestriction)
    case titles
    case pageField(String)
    case comparedTitles(offset: Int?)

    /// A short read instruction and a single display column can be separate
    /// clauses. Reject mixed requests, quoted examples and additional fields.
    /// This never selects a source, creates a predicate or licenses a read.
    static func asksForTitles(_ raw: String, from op: ComponentContextRead) -> Bool {
        // Some existing guides address a list whose schema is just "object".
        // The title-only instruction still applies. Projection checks every
        // returned row and yields incomplete evidence for an untyped value.
        guard raw.utf8.count <= 1024, op.listStringFields.contains("title") || op.listFieldNames.isEmpty,
              RecallPolicy.direct(raw) == raw else { return false }
        let parts = raw.lowercased().split { ".,!?;，。！？；\n".contains($0) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var found = false
        for part in parts {
            let localized = op.localTitleLabel.map { label in
                ["告诉我", "列出", "只列出", "显示"].contains { part == $0 + label }
            } ?? false
            if part.wholeMatch(of: /(?:(?:read|check) (?:both|all) pages and )?(?:show me|list|listing|give me) (?:only )?(?:(?:each|every|the|all) )?titles?(?: once)?/) != nil || localized {
                guard !found else { return false }
                found = true
            } else if let list = part.wholeMatch(of: /(?:check|read|look up) (.+)/), op.hasListName(String(list.1)) {
                continue
            } else if let name = part.wholeMatch(of: /in (.+)/), String(name.1) == op.localAreaName?.lowercased() {
                continue
            } else if let scope = part.wholeMatch(of: /在\s*(.+?)\s*的\s*(.+?)\s*里/),
                      String(scope.1) == op.localAreaName?.lowercased(), op.hasListName(String(scope.2)) {
                continue
            } else if part.wholeMatch(of: /(?:show me|read|check) (?:at most |the first )?[a-z0-9-]+ (?:rows|entries|records)(?: in total| per page| at a time)?|[只仅]?(?:看|查|读取)前[一二两三四五六七八九十0-9]+[行条]/) == nil {
                return false
            }
        }
        return found
    }

    /// Do not interpret a truncated excerpt, an unverified empty page, or
    /// missing columns as proof of absence. Never fall back to a raw preview.
    func render(_ read: VerifiedEvidence.Read, text: String, op: ComponentContextRead, planning: Bool) throws -> String {
        try block(read, text:text, label:"", op:op, planning:planning).text
    }

    /// Bind each projection to its verified predicate on the wire. Do
    /// not turn a user literal into an instruction or a storage identifier.
    func block(_ read: VerifiedEvidence.Read, text: String, label: String, op: ComponentContextRead,
               planning: Bool) throws -> (label: String, text: String) {
        guard let result = try projection(read, text:text, op:op, planning:planning)
        else { return (label, #"{"evidence":"incomplete"}"#) }
        var source = label
        // A verified existence bit also came from the exact title filter.
        // It does not establish uniqueness or say anything about substrings.
        if case .presence(let predicate) = self, predicate.resolved,
           predicate.canVerifyTitleResult(for: op.location) {
            source += " · verified exact title filter from this request"
        } else if case .presence(let predicate) = self, predicate.singleID {
            source += " · verified exact ID filter from this request"
        }
        return (source, String(decoding: try JSONEncoder.sortedComponent(result),as:UTF8.self))
    }

    func projection(_ read: VerifiedEvidence.Read, text: String, op: ComponentContextRead, planning: Bool) throws -> CJ? {
        guard !read.automatic, read.operation == .read_operation, read.target == op.location,
              let revision = op.revision, read.points.count == 1, let point = read.points.first,
              point.location == SourceLocation(op.location.id,version:op.location.version,
                  position:"operation/\(op.id)/\(revision)/\(point.digest)"),
              point == VerifiedEvidence.Point(point.location,text),
              let page = try? JSONDecoder().decode(CJ.self,from:Data(text.utf8)),
              page["revision"]?.intValue == revision, let total = page["total"]?.intValue,
              let rows = page["items"]?.arrayValue, total >= rows.count,
              rows.isEmpty ? (total == 0 && page["partial"] == .bool(false) && read.outcome == .noMatch) : read.outcome == .hit
        else { return nil }

        let result: CJ
        switch self {
        case .presence(let predicate):
            let byID = predicate.singleID && predicate.requestedColumn(for: op.location) != nil
            guard predicate.existenceCheck || predicate.exactTitleRead || byID, predicate.targets.contains(op.location),
                  try predicate.proof(for:read.fingerprint) == read.titleRestriction,
                  byID ? total <= 1 && rows.allSatisfy(predicate.verifiesID) : rows.allSatisfy(predicate.verifiesTitle),
                  page["partial"] == .bool(rows.count < total) else { return nil }
            if !rows.isEmpty, let field = predicate.requestedColumn(for: op.location) {
                guard op.listFieldNames.contains(field), rows.count == total,
                      rows.allSatisfy({ $0[field] != nil }) else { return nil }
                result = planning ? .object(["matched":.bool(true)]) :
                    .object(["items":.array(rows.compactMap { row in row[field].map { .object([field:$0]) } })])
            } else {
                guard rows.isEmpty || predicate.existenceCheck else { return nil }
                result = .object(["matched":.bool(!rows.isEmpty)])
            }
        case .pageField(let key):
            guard op.projectionKey(key) == key, rows.allSatisfy({ $0[key] != nil }) else { return nil }
            result = planning ? .object(["returned":.int(rows.count)]) :
                .object(["items":.array(rows.compactMap { row in row[key].map { .object([key:$0]) } })])
        case .titles, .comparedTitles:
            let titles = rows.compactMap { $0["title"]?.stringValue }
            guard titles.count == rows.count else { return nil }
            // A partial flag also describes a short *last* page. It cannot
            // prove the next offset. Keep planning previews free of titles.
            var fields: [String: CJ] = [:]
            if case .comparedTitles(let offset) = self {
                fields["returned"] = .int(rows.count)
                fields["total"] = .int(total)
                if let offset {
                    guard (0...(total - rows.count)).contains(offset) else { return nil }
                    fields["offset"] = .int(offset)
                    fields["hasMore"] = .bool(offset + rows.count < total)
                }
            }
            if planning { fields["returned"] = .int(rows.count) }
            else { fields["titles"] = .array(titles.map(CJ.string)) }
            result = .object(fields)
        }
        return result
    }
}
