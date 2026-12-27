import AidesCore
import Foundation

/// A screen belongs to one explicit, authenticated read. Keep the issue and
/// transition labels beside the request, never in the package's editable state.
struct JiraFields: Equatable {
    struct Choice: Identifiable, Equatable {
        let id, title: String

        init?(_ id: String, _ title: String) {
            guard JiraFields.numeric(id), JiraFields.line(title) else { return nil }
            self.id = id
            self.title = title
        }
        var label: String { title + " (#" + id + ")" }
    }

    struct Target: Equatable {
        let resource, site, project: String

        init?(_ result: ComponentJSON, resource: String) {
            let site = result.text("site"), project = result.text("project")
            guard JiraFields.validResource(resource), result.text("resource") == resource,
                  site.wholeMatch(of: #/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net/#) != nil,
                  JiraFields.line(project) else { return nil }
            self.resource = resource
            self.site = site
            self.project = project
        }
    }

    struct Issue: Identifiable, Equatable {
        let id, key, title, state, version: String

        init?(_ row: ComponentJSON) {
            guard JiraFields.numeric(row.fieldID), JiraFields.line(row.text("title"), bytes: 1024),
                  JiraFields.line(row.text("state")), JiraFields.version(row.text("version")),
                  row.text("key").wholeMatch(of: /[A-Z][A-Z0-9_]{0,63}-[1-9][0-9]{0,18}/) != nil else { return nil }
            id = row.fieldID
            key = row.text("key")
            title = row.text("title")
            state = row.text("state")
            version = row.text("version")
        }

        var label: String { key + "  " + title }
    }

    struct Field: Identifiable, Equatable {
        enum Kind: String { case text, day, option, options, unsupported }
        let id, title: String
        let required: Bool
        let kind: Kind
        let choices: [Choice]

        init?(_ row: ComponentJSON) {
            guard row.fieldID.wholeMatch(of: /[A-Za-z][A-Za-z0-9_.:-]{0,127}/) != nil,
                  JiraFields.line(row.text("title")), let required = row["required"]?.boolValue,
                  let kind = Kind(rawValue: row.text("kind")), let raw = row["choices"]?.stringValue,
                  raw.utf8.count <= 8192 else { return nil }
            var choices = [Choice]()
            if kind == .option || kind == .options {
                for line in raw.components(separatedBy: "\n") {
                    guard let delimiter = line.range(of: " · "),
                          let choice = Choice(String(line[..<delimiter.lowerBound]), String(line[delimiter.upperBound...])),
                          choices.count < 100, !choices.contains(where: { $0.id == choice.id }) else { return nil }
                    choices.append(choice)
                }
            } else if !raw.isEmpty { return nil }
            self.id = row.fieldID
            self.title = row.text("title")
            self.required = required
            self.kind = kind
            self.choices = choices
        }

        func accepts(_ value: String) -> Bool {
            if value.isEmpty { return !required }
            switch kind {
            case .unsupported: return false
            case .text: return JiraFields.line(value, bytes: 4096)
            case .day: return Self.date(value) != nil
            case .option, .options:
                let ids = value.components(separatedBy: ",")
                return (kind == .options || ids.count == 1) && Set(ids).count == ids.count &&
                    Set(ids).isSubset(of: choices.map(\.id))
            }
        }

        static func date(_ text: String) -> Date? {
            guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
                  let date = try? Date(text + "T00:00:00Z", strategy: .iso8601),
                  day(date) == text else { return nil }
            return date
        }

        static func day(_ date: Date) -> String { String(date.ISO8601Format().prefix(10)) }

        func display(_ value: String) -> String {
            guard kind == .option || kind == .options else { return value }
            let ids = Set(value.components(separatedBy: ","))
            return choices.filter { ids.contains($0.id) }.map(\.label).joined(separator: ", ")
        }
    }

    enum Read: Equatable {
        case types(String)
        case transitions(Target, Issue)
        case fields(Target, Choice)
        case form(Target, Issue, Choice, String)

        var action: String {
            switch self {
            case .types: "types"
            case .transitions: "transitions"
            case .fields: "fields"
            case .form: "form"
            }
        }

        var input: ComponentJSON {
            switch self {
            case .types(let resource): .object(["resource": .string(resource)])
            case .transitions(let target, let issue):
                .object(["resource": .string(target.resource), "id": .string(issue.id)])
            case .fields(let target, let type):
                .object(["resource": .string(target.resource), "type": .string(type.id)])
            case .form(let target, let issue, let transition, _):
                .object(["resource": .string(target.resource), "id": .string(issue.id), "transition": .string(transition.id)])
            }
        }

        /// Accept only the current row, retaining the original site and project
        /// through all reads, even if two sites reuse every numeric identifier.
        func matches(_ form: ComponentActionForm) -> Bool {
            form.actionID == action && form.submittedFields == form.fields &&
                form.submittedRow == input && input["resource"] == form.fields["resource"]
        }

        func choices(_ result: ComponentJSON) -> [Read] {
            guard result.text("status") == "ok", let rows = result["items"]?.arrayValue,
                  let target = Target(result, resource: input.text("resource")), rows.count <= 400,
                  Set(rows.map(\.fieldID)).count == rows.count else { return [] }
            var choices = [Read]()
            for row in rows {
                guard let choice = Choice(row.fieldID, row.text("title")) else { return [] }
                switch self {
                case .types: choices.append(.fields(target, choice))
                case .transitions(let prior, let issue):
                    guard target == prior, rows.count <= 100, row.text("from") == issue.state,
                          JiraFields.line(row.text("to")) else { return [] }
                    choices.append(.form(target, issue, choice, row.text("to")))
                default: return []
                }
            }
            return choices
        }
    }

    static func issues(_ result: ComponentJSON, resource: String, detail: Bool) -> [Issue] {
        guard Target(result, resource: resource) != nil,
              (detail ? ["ok"] : ["ok","partial"]).contains(result.text("status")),
              let rows = result["items"]?.arrayValue, rows.count <= 25, !detail || rows.count == 1,
              Set(rows.map(\.fieldID)).count == rows.count else { return [] }
        let issues = rows.compactMap(Issue.init)
        return issues.count == rows.count ? issues : []
    }

    let target: Target
    let issue: Issue?
    let choice: Choice
    let to: String
    let version: String
    let fields: [Field]
    var action: String { issue == nil ? "create" : "transition" }

    init?(_ result: ComponentJSON, for request: Read) {
        switch request {
        case .fields(let target, let type):
            self.target = target
            self.choice = type
            self.issue = nil
            self.to = ""
        case .form(let target, let issue, let transition, let to):
            self.target = target
            self.issue = issue
            self.choice = transition
            self.to = to
        default: return nil
        }
        guard result.text("status") == "ok", Target(result, resource: target.resource) == target,
              Self.version(result.text("formVersion")), let rows = result["items"]?.arrayValue,
              rows.count <= 200, Set(rows.map(\.fieldID)).count == rows.count,
              issue != nil || Set(rows.map(\.fieldID)).isDisjoint(with: ["project","issuetype","summary"]) else { return nil }
        fields = rows.compactMap(Field.init)
        guard fields.count == rows.count else { return nil }
        version = result.text("formVersion")
    }

    static func validSummary(_ value: String) -> Bool {
        value.count <= 255 && line(value, bytes: 1024)
    }

    func submission(title: String, values: [String:String]) -> ComponentJSON? {
        guard Set(values.keys).isSubset(of: fields.map(\.id)) else { return nil }
        var lines = [String]()
        for field in fields {
            let raw = values[field.id] ?? ""
            guard field.accepts(raw) else { return nil }
            if !raw.isEmpty { lines.append(field.id + "=" + raw) }
        }
        let encoded = lines.joined(separator: "\n")
        guard encoded.count <= 4096, encoded.utf8.count <= 16384 else { return nil }
        var input: [String:ComponentJSON] = [
            "resource": .string(target.resource), "formVersion": .string(version), "values": .string(encoded)
        ]
        if let issue {
            guard title.isEmpty else { return nil }
            input["id"] = .string(issue.id)
            input["version"] = .string(issue.version)
            input["previous"] = .string(issue.title)
            input["transition"] = .string(choice.id)
            input["transitionName"] = .string(choice.title)
            input["from"] = .string(issue.state)
            input["to"] = .string(to)
        } else {
            guard Self.validSummary(title) else { return nil }
            input["type"] = .string(choice.id)
            input["typeName"] = .string(choice.title)
            input["title"] = .string(title)
        }
        return .object(input)
    }

    static func validResource(_ value: String) -> Bool {
        let parts = value.components(separatedBy: ".")
        return parts.count == 3 && parts[0] == "jira" &&
            UUID(uuidString: parts[1])?.uuidString.lowercased() == parts[1] && numeric(parts[2])
    }

    private static func numeric(_ value: String) -> Bool {
        value.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil && Int(value) != nil
    }

    private static func version(_ value: String) -> Bool { value.wholeMatch(of: /[a-f0-9]{64}/) != nil }

    private static func line(_ value: String, bytes: Int = 512) -> Bool {
        value.utf8.count <= bytes && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}
