import AidesCore
import Foundation

/// These mappings are local to the three project service forms. They never
/// invoke an operation, reuse a receipt or turn a result into user input.
enum ProjectRowSelection {
    static let lists = ["asana":"tasks", "trello":"cards", "jira":"issues"]
    private static let writes: Set<String> = ["create","move","assign","due","comment","complete","reopen","archive","transition"]
    private static let scope = ["resource","also","member","through","period","section","zone","page"]
    private static let identity = ["id","version","previous","projectResource"]
    private static let drafts = ["targetMember","targetMemberName","targetSection","targetSectionName","due","message","query"]

    private static func applies(_ binding: ComponentJSON, _ fields: ComponentJSON) -> Bool {
        binding.text("kind") == "view" && lists[binding.text("entry")] != nil &&
        fields["selected"]?.boolValue != nil && fields["version"]?.stringValue != nil &&
        fields["previous"]?.stringValue != nil && fields["resource"]?.stringValue != nil
    }

    private static func cleared(_ fields: ComponentJSON, keys: [String]) -> ComponentJSON {
        keys.reduce(fields) { values, key in
            values[key] == nil ? values : values.updating(key, .string(""))
        }
    }

    static func deselect(_ fields: ComponentJSON) -> ComponentJSON {
        var next = cleared(fields, keys: identity + drafts).updating("selected", .bool(false))
        for key in ["editComment","editDue","editAssign","editMove"] where next[key] != nil {
            next = next.updating(key,.bool(false))
        }
        return next
    }

    /// Synchronous invalidation also covers A → B → A within one UI turn.
    static func edit(_ proposed: ComponentJSON, previous: ComponentJSON, binding: ComponentJSON) -> ComponentJSON {
        guard applies(binding, previous) else { return proposed }
        if scope.contains(where: { proposed[$0] != previous[$0] }) {
            var fields = deselect(proposed)
            if previous["resource"] != proposed["resource"] {
                fields = cleared(fields, keys: ["member","section","also","title"])
                if fields["composing"] != nil { fields = fields.updating("composing", .bool(false)) }
                fields = fields.updating("page", .string("1"))
            }
            return fields
        }
        // A declarative field cannot fabricate or swap a selected row.
        return (identity + ["selected"]).reduce(proposed) { $0.updating($1, previous[$1]) }
    }

    static func reset(_ form: inout ComponentActionForm, binding: ComponentJSON) {
        guard applies(binding, form.fields) else { return }
        form.fields = deselect(form.fields)
        form.clearSubmission()
    }

    /// Called before an explicit button, never instead of the host gateway.
    static func permits(_ id: String, binding: ComponentJSON, form: inout ComponentActionForm) -> Bool {
        let fields = form.fields, profile = binding.text("entry")
        guard applies(binding, fields) else { return true }
        let multi = profile == "asana" && !fields.text("also").isEmpty
        if lists[profile] == id {
            guard !multi || fields.text("section").isEmpty else { return false }
            reset(&form, binding: binding)
            return true
        }
        if id == "sections" { return !multi }
        if id == "create", profile != "jira" {
            let expected = profile == "trello" ? "sections" : "tasks"
            guard !multi, form.actionID == expected, fields == form.submittedFields,
                  form.submittedRow == .null, let result = form.result,
                  ["ok","empty","partial"].contains(result.text("status")),
                  result["resource"] == fields["resource"],
                  result.text("projectVersion").wholeMatch(of: /[0-9a-f]{64}/) != nil else { return false }
            return true
        }
        if ["detail","subtasks","comments","assign","due","comment","complete","reopen","archive"].contains(id)
            || (profile == "asana" && id == "move") || (profile == "jira" && id == "members") {
            return !multi && fields.flag("selected") && !fields.fieldID.isEmpty && !fields.text("previous").isEmpty &&
                fields.text("version").wholeMatch(of: /[0-9a-f]{64}/) != nil &&
                (profile != "asana" || fields["projectResource"] == fields["resource"])
        }
        return true
    }

    /// Run before installing the receipt. Retain the receipt itself for
    /// readback but make the old version unusable, including after approval.
    static func received(_ form: inout ComponentActionForm, binding: ComponentJSON) {
        guard applies(binding, form.fields), let id = form.actionID, writes.contains(id) else { return }
        form.fields = deselect(form.fields)
        if id == "create" { form.fields = cleared(form.fields, keys: ["title"]) }
    }

    static func matches(_ action: ComponentJSON, profile: String) -> Bool {
        let operation = action.fieldID
        guard let list = lists[profile], operation == action.text("operation") else { return false }
        var keys = ["resource"]
        switch operation {
        case list:
            keys += ["period","member","zone","page","through"]
            if profile != "jira" { keys.append("section") }
            if profile == "asana" { keys.append("also") }
        case "detail": keys.append("id")
        case "members" where profile != "asana":
            if profile == "jira" { keys += ["id","query"] }
        case "sections" where profile != "jira": break
        default: return false
        }
        var expected = Dictionary(uniqueKeysWithValues: keys.map { ($0,ComponentJSON.string("$state." + $0)) })
        if profile == "asana", operation == "detail" { expected["resource"] = .string("$state.projectResource") }
        return action["input"] == .object(expected)
    }

    /// Only an originally requested, individually granted Asana project may
    /// own the row. The server versions each task against that exact project.
    static func resources(profile: String, fields: ComponentJSON) -> Set<String>? {
        let resource = fields.text("resource")
        var result: Set<String> = [resource]
        switch profile {
        case "asana":
            guard resource.wholeMatch(of: /asana\.[1-9][0-9]{0,23}\.[1-9][0-9]{0,23}/) != nil else { return nil }
            if !fields.text("also").isEmpty {
                let ids = fields.text("also").components(separatedBy: ",")
                guard ids.count <= 2, fields.text("section").isEmpty else { return nil }
                let workspace = resource.components(separatedBy: ".")[1]
                for id in ids {
                    guard id.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil,
                          result.insert("asana." + workspace + "." + id).inserted else { return nil }
                }
            }
        case "jira":
            let parts = resource.components(separatedBy: ".")
            guard parts.count == 3, parts[0] == profile,
                  UUID(uuidString: parts[1])?.uuidString.lowercased() == parts[1],
                  parts[2].wholeMatch(of: /[1-9][0-9]{0,18}/) != nil else { return nil }
        case "trello":
            guard resource.wholeMatch(of: /trello\.[0-9a-f]{24}\.[0-9a-f]{24}/) != nil else { return nil }
        default: return nil
        }
        return result
    }

    /// Rows are taken from the live result by index and compared to the
    /// rendered value, so a delayed click cannot select a replacement row.
    static func fill(_ form: inout ComponentActionForm, binding: ComponentJSON, action: ComponentJSON,
                     granted: Set<String>, index: Int, row: ComponentJSON) -> Bool {
        let profile = binding.text("entry"), operation = action.fieldID, fields = form.fields
        guard applies(binding, fields), matches(action, profile: profile),
              form.actionID == operation, form.submittedFields == fields, form.submittedRow == .null,
              let requested = resources(profile: profile, fields: fields), requested.isSubset(of: granted),
              let result = form.result, result["resource"] == fields["resource"],
              ["ok","partial"].contains(result.text("status")) else { return false }
        let rows = result.items("items")
        guard rows.indices.contains(index), rows[index] == row,
              Set(rows.map(\.fieldID)).count == rows.count, !row.fieldID.isEmpty, !row.text("title").isEmpty else { return false }
        var next = fields
        switch operation {
        case "members":
            guard fields.flag("selected"), requested.count == 1 else { return false }
            next = fields.updating("targetMember",row["id"]).updating("targetMemberName",row["title"])
            if next["editAssign"] != nil { next = next.updating("editAssign",.bool(true)) }
        case "sections":
            guard requested.count == 1, profile == "asana" ? fields.flag("selected") : fields.flag("composing") else { return false }
            next = fields.updating("targetSection",row["id"]).updating("targetSectionName",row["title"])
            if next["editMove"] != nil { next = next.updating("editMove",.bool(true)) }
        default:
            guard row.text("version").wholeMatch(of: /[0-9a-f]{64}/) != nil else { return false }
            let detail = operation == "detail"
            if detail {
                guard rows.count == 1, fields.flag("selected"), row.fieldID == fields.fieldID,
                      requested.count == 1 else { return false }
            }
            next = deselect(fields)
            switch profile {
            case "asana":
                let resource = detail ? result.text("resource") : row.text("projectResource")
                guard row.fieldID.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil, requested.contains(resource),
                      !detail || fields["projectResource"] == result["resource"],
                      row["projectResource"] == nil || row["projectResource"] == .string(resource) else { return false }
                if requested.count > 1 {
                    next = cleared(next,keys:["member","section","also","title"])
                        .updating("page",.string("1")).updating("resource",.string(resource))
                }
                next = next.updating("projectResource",.string(resource))
            case "trello":
                guard row.fieldID.wholeMatch(of: /[0-9a-f]{24}/) != nil else { return false }
            case "jira":
                guard row.fieldID.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil else { return false }
            default: return false
            }
            if next["composing"] != nil { next = next.updating("composing", .bool(false)) }
            next = next.updating("id",row["id"]).updating("previous",row["title"])
                .updating("version",row["version"]).updating("selected",.bool(true))
        }
        form.fields = next
        form.clearSubmission()
        return true
    }
}
