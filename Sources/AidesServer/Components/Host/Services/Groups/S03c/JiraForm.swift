import AidesCore
import Foundation

enum JiraValue {
    static func date(_ text: String) throws -> String {
        guard text.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date(text + "T00:00:00Z",strategy:.iso8601),
              date.ISO8601Format().hasPrefix(text) else { throw ComponentAdapterError.invalid }
        return text
    }

    static func line(_ value: CJ?, limit: Int = 512) throws -> String {
        guard let text = value?.stringValue, text.utf8.count <= limit,
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              text.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil
        else { throw ComponentAdapterError.invalid }
        return text
    }

    static func document(_ text: String) throws -> CJ {
        guard text.utf8.count <= 16384, text.count <= 4096,
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        else { throw ComponentAdapterError.invalid }
        let lines = text.components(separatedBy:"\n")
        guard lines.count <= 128 else { throw ComponentAdapterError.limit }
        let blocks: [CJ] = try lines.map { line in
            guard line.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil
            else { throw ComponentAdapterError.invalid }
            let content: [CJ] = line.isEmpty ? [] : [.object(["type":.string("text"),"text":.string(line)])]
            return .object(["type":.string("paragraph"),"content":.array(content)])
        }
        return .object(["type":.string("doc"),"version":.int(1),"content":.array(blocks)])
    }
}

/// Build a closed set from the authenticated screen. User input is plain
/// text, never raw JSON or an update operation supplied by the component.
struct JiraForm {
    struct Field {
        let id: String
        let required: Bool
        let rich: Bool
        let kind: String
        let options: [String]
        let row: CJ

        init(_ id: String, _ source: CJ) throws {
            let name = try JiraValue.line(source["name"])
            guard id.wholeMatch(of:/[A-Za-z][A-Za-z0-9_.:-]{0,127}/) != nil,
                  let required = source["required"]?.boolValue,
                  source["key"] == nil || source["key"] == .string(id)
            else { throw ComponentAdapterError.invalid }
            let schema = source["schema"]
            let custom = id.wholeMatch(of:/customfield_[1-9][0-9]*/) != nil
            let type = schema?["type"]?.text
            let plugin = schema?["custom"]?.text ?? ""
            let settable = source["operations"]?.strings.contains("set") == true
            let rich = ["description","environment"].contains(id) || plugin.hasSuffix(":textarea")
            var kind = "unsupported", labels = [String](), ids = [String]()
            if settable {
                if let options = source["allowedValues"]?.arrayValue, !options.isEmpty,
                   ["priority","resolution","components","fixVersions","versions"].contains(id) ||
                    (custom && (type == "option" || schema?["items"] == .string("option"))) {
                    for option in options where option["disabled"] != .bool(true) && option["archived"] != .bool(true) {
                        guard let value = option["id"]?.stringValue, (try? JiraScope.id(value)) != nil,
                              let title = try? JiraValue.line(option["name"] ?? option["value"]),
                              !ids.contains(value), ids.count < 100 else {
                            ids.removeAll(); labels.removeAll(); break
                        }
                        ids.append(value)
                        labels.append(value + " · " + title)
                    }
                    if !ids.isEmpty { kind = type == "array" ? "options" : "option" }
                } else if source["allowedValues"] == nil {
                    if id == "duedate" || (custom && type == "date") { kind = "day" }
                    if rich || (custom && type == "string" && plugin.hasSuffix(":textfield")) { kind = "text" }
                }
            }
            let choices = labels.joined(separator:"\n")
            guard choices.utf8.count <= 8192 else { throw ComponentAdapterError.limit }
            self.id = id
            self.options = ids
            self.kind = kind
            self.required = required
            self.rich = rich
            self.row = .object(["id":.string(id),"title":.string(name),"required":.bool(required),
                                "kind":.string(kind),"choices":.string(choices)])
        }

        func encode(_ raw: String) throws -> CJ {
            switch kind {
            case "day": return .string(try JiraValue.date(raw))
            case "text":
                let value = try JiraValue.line(.string(raw),limit:4096)
                return try rich ? JiraValue.document(value) : .string(value)
            case "option","options":
                let ids = raw.components(separatedBy:",")
                guard kind == "options" || ids.count == 1, Set(ids).count == ids.count,
                      Set(ids).isSubset(of:options) else { throw ComponentAdapterError.invalid }
                let selected = ids.map { CJ.object(["id":.string($0)]) }
                return kind == "options" ? .array(selected) : selected[0]
            default: throw ComponentAdapterError.denied
            }
        }
    }

    let fields: [Field]
    let version: String

    init(scope: JiraScope, context: [CJ], metadata: [String:CJ], creating: Bool) throws {
        guard metadata.count <= 200 else { throw ComponentAdapterError.limit }
        var screen = metadata
        if creating {
            guard screen["summary"]?["operations"]?.strings.contains("set") == true
            else { throw ComponentAdapterError.denied }
            for id in ["summary","project","issuetype"] { screen[id] = nil }
        }
        fields = try screen.sorted(by:{ $0.key < $1.key }).map { try Field($0.key,$0.value) }
        version = try scope.version(context + [.object(metadata)])
    }

    func encode(_ input: String, approved: String) throws -> [String:CJ] {
        guard approved == version else { throw ComponentAdapterError.conflict }
        guard input.count <= 4096 else { throw ComponentAdapterError.limit }
        var output = [String:CJ]()
        for line in input.split(separator:"\n") {
            let pair = line.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            guard pair.count == 2, let field = fields.first(where:{ $0.id == pair[0] }),
                  output[field.id] == nil else { throw ComponentAdapterError.invalid }
            output[field.id] = try field.encode(String(pair[1]))
        }
        guard fields.allSatisfy({ !$0.required || output[$0.id] != nil })
        else { throw ComponentAdapterError.invalid }
        return output
    }
}
