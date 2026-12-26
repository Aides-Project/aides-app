import AidesCore
import Foundation

struct JiraTransition {
    let id: String
    let target: String
    let row: CJ
    let metadata: [String:CJ]

    init(_ source: CJ, issue: JiraIssue) throws {
        id = try JiraScope.id(source["id"]?.stringValue)
        target = try JiraScope.id(source["to"]?["id"]?.stringValue)
        let name = try JiraValue.line(source["name"])
        let to = try JiraValue.line(source["to"]?["name"])
        guard let from = issue.row["state"], source["isAvailable"] != .bool(false),
              source["isConditional"] != .bool(true) || source["isAvailable"] == .bool(true),
              source["fields"]?.objectValue != nil ||
                (source["fields"] == nil && source["hasScreen"] == .bool(false))
        else { throw ComponentAdapterError.denied }
        metadata = source["fields"]?.objectValue ?? [:]
        row = .object(["id":.string(id),"title":.string(name),"from":from,"to":.string(to)])
    }

    func form(scope: JiraScope, issue: JiraIssue) throws -> JiraForm {
        guard let version = issue.row["version"] else { throw ComponentAdapterError.denied }
        return try JiraForm(scope:scope,context:[version,row,.string(target)],metadata:metadata,creating:false)
    }
}

extension JiraAPI {
    /// Jira Cloud v3 uses separate paged endpoints for issue types and their
    /// fields. Never allow a partial screen to authorize a create operation.
    private func metadata(type: String? = nil) async throws -> [CJ] {
        let path = ["issue","createmeta",scope.project,"issuetypes"] + (type.map { [$0] } ?? [])
        let key = type == nil ? "issueTypes" : "fields"
        var window = try ServiceOffsetWindow(limit:50,maxPages:8)
        var output = [CJ]()
        repeat {
            let page = try await get(path,["startAt":String(window.offset),"maxResults":"50"])
            guard page["startAt"] == .int(window.offset), let total = page["total"]?.intValue,
                  let rows = page[key]?.arrayValue ?? page["values"]?.arrayValue
            else { throw ComponentAdapterError.invalid }
            let more = try window.advance(count:rows.count,total:total)
            output.append(contentsOf:rows)
            if !more { return output }
        } while true
    }

    func types() async throws -> [CJ] {
        var seen = Set<String>()
        return try await metadata().compactMap { type -> CJ? in
            let id = try JiraScope.id(type["id"]?.stringValue)
            guard seen.insert(id).inserted else { throw ComponentAdapterError.conflict }
            // A subtask must have an authorized parent. Never silently promote
            // it to an issue or accept an unchecked parent ID.
            if type["subtask"] == .bool(true) { return nil }
            return .object(["id":.string(id),"title":.string(try JiraValue.line(type["name"]))])
        }
    }

    func createForm(_ site: JiraSite) async throws -> JiraForm {
        guard let type = try await types().first(where:{ $0["id"] == scope.input["type"] }),
              scope.route.operation != "create" || type["title"] == scope.input["typeName"]
        else { throw ComponentAdapterError.conflict }
        var fields = [String:CJ]()
        for field in try await metadata(type:scope.text("type")) {
            guard let key = field["fieldId"]?.stringValue ?? field["key"]?.stringValue, fields[key] == nil
            else { throw ComponentAdapterError.invalid }
            fields[key] = field
        }
        return try JiraForm(scope:scope,context:[.string(site.url),.string(site.key),.string(site.name),type],
                            metadata:fields,creating:true)
    }

    func transitions(_ issue: JiraIssue) async throws -> [JiraTransition] {
        let result = try await get(["issue",issue.id,"transitions"],["expand":"transitions.fields"])
        guard let choices = result["transitions"]?.arrayValue, choices.count <= 100
        else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        return try choices.filter { $0["isAvailable"] != .bool(false) }.map {
            let entry = try JiraTransition($0,issue:issue)
            guard seen.insert(entry.id).inserted else { throw ComponentAdapterError.conflict }
            return entry
        }
    }

    func selected(_ issue: JiraIssue) async throws -> JiraTransition {
        guard let entry = try await transitions(issue).first(where:{ $0.id == scope.text("transition") })
        else { throw ComponentAdapterError.conflict }
        return entry
    }

    func read() async throws -> CJ {
        let site = try await authorize()
        switch scope.route.operation {
        case "issues": return try await issues(site)
        case "types": return try await output(site,types())
        case "fields":
            let screen = try await createForm(site)
            return output(site,screen.fields.map(\.row),form:screen.version)
        default: break
        }
        let item = try await issue(scope.text("id"),site:site)
        switch scope.route.operation {
        case "detail": return output(site,[item.row])
        case "members":
            let matches = try await members(item.id,assigning:false)
            return output(site,matches,partial:matches.count == 25)
        case "comments": return try await comments(item.id,site:site)
        case "transitions": return try await output(site,transitions(item).map(\.row))
        case "form":
            let screen = try await selected(item).form(scope:scope,issue:item)
            return output(site,screen.fields.map(\.row),form:screen.version)
        default: throw ComponentAdapterError.denied
        }
    }
}
