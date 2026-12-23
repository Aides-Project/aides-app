import AidesCore
import Foundation

/// Runs synchronously inside a single target-specific automation transaction.
struct NotesOperations {
    let input: NotesInput
    let scope: NotesScope
    let handles: NotesHandles
    let ae: AutomationSession

    private struct Record {
        let title: String
        let modified: Date
        let text: String
        let html: String
        let revision: String
        let writable: Bool
        let truncated: Bool
    }

    func run() throws -> ComponentJSON {
        guard scope == (try handles.scope(input.call)), input.call.operation == ae.operation else {
            throw AppleFailure.revoked
        }
        let source = try scope.verify(ae)
        switch ae.operation {
        case "list", "search":
            return try browse()
        case "create":
            guard !source.shared else { throw AppleFailure.unauthorized }
            // The first line of the HTML body supplies the Notes title.
            let note = try ae.make(.note, in: scope.folder, properties: [.body: .text(NotesText.html(input.text))]) {
                guard try !scope.verify(ae).shared else { throw AppleFailure.unauthorized }
            }
            return try verify(note, expected: input.text, previous: nil)
        case "get", "update", "append", "open":
            let id = try handles.nativeID(input)
            let note = scope.folder.child(.note, .id(id))
            guard try ae.get(.id, of: note).text() == id,
                  try !ae.get(.passwordProtected, of: note).bool() else { throw AppleFailure.unauthorized }
            if ae.operation == "open" {
                let modified = try ae.get(.modificationDate, of: note).date()
                guard try title(note) == input.title else { throw AppleFailure.conflict }
                try ae.show(note) {
                    _ = try scope.verify(ae)
                    guard try title(note) == input.title, try ae.get(.modificationDate, of: note).date() == modified
                    else { throw AppleFailure.conflict }
                }
                try ae.confirm(try ae.get(.id, of: note).text() == id &&
                    ae.get(.modificationDate, of: note).date() == modified && title(note) == input.title)
                return verified
            }
            let record = try read(note, sharedFolder: source.shared)
            if ae.operation == "get" {
                var result = summary(id: input.id, title: record.title, modified: record.modified)
                result["text"] = .string(NotesText.prefix(record.text, bytes: NotesText.limit))
                result["truncated"] = .bool(record.truncated)
                result["writable"] = .bool(record.writable)
                result["revision"] = .string(record.revision)
                return .object(result)
            }
            guard record.writable, scope.actions.contains("get") else { throw AppleFailure.unauthorized }
            guard input.revision == record.revision, input.title == record.title else { throw AppleFailure.conflict }
            let append = ae.operation == "append"
            let combined = append ? record.text + "\n" + input.text : input.text
            guard NotesText.accepts(combined) else { throw AppleFailure.tooLarge }
            guard combined != record.text else { throw AppleFailure.invalid }
            // Notes has no append command. Retain the prior, strictly plain
            // paragraph markup byte-for-byte instead of reserializing it.
            var html = append ? record.html : ""
            // Some Notes versions expose the final paragraph terminator in
            // plaintext only. Preserve that line when it becomes an interior
            // line, without doubling an existing explicit blank paragraph.
            if append, record.text.hasSuffix("\n"),
               NotesText.simple(html: html, text: String(record.text.dropLast())) {
                html += NotesText.html("")
            }
            html += NotesText.html(input.text)
            // The binding label and plain text may change during the final
            // network lease refresh, independently of the body and timestamp.
            try ae.replaceNote(note, html: html, expectedHTML: record.html, modified: record.modified) {
                guard try !scope.verify(ae).shared else { throw AppleFailure.unauthorized }
                guard try title(note) == record.title,
                      try NotesText.normalize(ae.get(.plaintext, of: note).text()).utf8.elementsEqual(record.text.utf8)
                else { throw AppleFailure.conflict }
            }
            return try verify(note, expected: combined, previous: record.modified)
        default: throw AppleFailure.unsupported
        }
    }

    private func browse() throws -> ComponentJSON {
        let query = input.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if ae.operation == "search" && query.isEmpty { return .object(["items": .array([])]) }
        let count = try ae.count(.note, of: scope.folder)
        guard count <= 1_000_000 else { throw AppleFailure.tooLarge }
        let end = min(count, input.offset + input.limit)
        var rows = [ComponentJSON]()
        var seen = Set<String>()
        for i in min(end, input.offset)..<end {
            let indexed = scope.folder.child(.note, .index(i + 1))
            let id = try ae.get(.id, of: indexed).text()
            guard !id.isEmpty, seen.insert(id).inserted else { throw AppleFailure.conflict }
            let note = scope.folder.child(.note, .id(id))
            if try ae.get(.passwordProtected, of: note).bool() { continue }
            let modified = try ae.get(.modificationDate, of: note).date()
            let title = try title(note)
            if !query.isEmpty && !title.localizedCaseInsensitiveContains(query) {
                let plain = try ae.get(.plaintext, of: note).text()
                if !plain.localizedCaseInsensitiveContains(query) { continue }
            }
            guard try ae.get(.modificationDate, of: note).date() == modified,
                  try ae.get(.id, of: indexed).text() == id else { throw AppleFailure.conflict }
            let handle = try handles.handle(id, for: input.call)
            rows.append(.object(summary(id: handle, title: title, modified: modified)))
        }
        var result: [String: ComponentJSON] = ["items": .array(rows)]
        if end < count { result["next"] = .number(Double(end)) }
        return .object(result)
    }

    private func summary(id: String, title: String, modified: Date) -> [String: ComponentJSON] {
        ["id": .string(id), "title": .string(title), "modified": .string(modified.ISO8601Format())]
    }

    private func title(_ note: AEObject) throws -> String {
        let name = try ae.get(.name, of: note).text()
        return NotesText.prefix(name.components(separatedBy: .controlCharacters).joined(separator: " "), bytes: 1024)
    }

    private func read(_ note: AEObject, sharedFolder: Bool) throws -> Record {
        let modified = try ae.get(.modificationDate, of: note).date()
        let title = try title(note)
        let text = try NotesText.normalize(ae.get(.plaintext, of: note).text())
        let truncated = text.utf8.count > NotesText.limit
        var html = ""
        var writable = false
        // Do not even request HTML for known read-only notes.
        if !truncated, !sharedFolder, !scope.actions.isDisjoint(with: ["append", "update"]),
           try !ae.get(.shared, of: note).bool(), try ae.count(.attachment, of: note) == 0 {
            do { html = try ae.get(.body, of: note).text() }
            catch AppleFailure.tooLarge { html = "" }
            writable = NotesText.simple(html: html, text: text)
        }
        guard try ae.get(.modificationDate, of: note).date() == modified else { throw AppleFailure.conflict }
        let revision = try NotesHandles.digest([input.id, modified.ISO8601Format(), title, text, html])
        return Record(title: title, modified: modified, text: text, html: html, revision: revision,
                      writable: writable, truncated: truncated)
    }

    private var verified: ComponentJSON { .object(["status": .string("verified"), "readBack": .bool(true)]) }

    private func verify(_ note: AEObject, expected: String, previous: Date?) throws -> ComponentJSON {
        guard let id = note.id, !id.isEmpty, note.parent == scope.folder,
              try ae.get(.id, of: note).text() == id, try !scope.verify(ae).shared,
              try !ae.get(.shared, of: note).bool() else { throw AppleFailure.unknown }
        let timestamp = try ae.get(.modificationDate, of: note).date()
        let observed = try NotesText.normalize(ae.get(.plaintext, of: note).text())
        // Notes may include a final line ending after a closing paragraph.
        try ae.confirm(try (observed == expected || observed == expected + "\n") &&
            timestamp >= (previous ?? .distantPast) && ae.get(.modificationDate, of: note).date() == timestamp)
        return verified
    }
}
