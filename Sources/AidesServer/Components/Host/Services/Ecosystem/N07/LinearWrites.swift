import AidesCore
import Foundation

extension LinearAPI {
    static let createIssue: StaticString = """
    mutation Create($input:IssueCreateInput!) {
      issueCreate(input:$input) { success issue { id } }
    }
    """
    static let editIssue: StaticString = """
    mutation Edit($id:String!, $input:IssueUpdateInput!) {
      issueUpdate(id:$id, input:$input) { success issue { id } }
    }
    """
    static let postComment: StaticString = """
    mutation PostComment($input:CommentCreateInput!) {
      commentCreate(input:$input) { success comment { id } }
    }
    """
    static let readComment: StaticString = """
    query Comment($id:String!) {
      viewer { id active app organization { id } }
      comment(id:$id) { id body issueId user { id } issue { id team { id } } }
    }
    """

    func mutate(_ document: StaticString, _ operation: String, _ id: String, _ variables: [String:CJ]) async throws {
        let result = try await send(.graphqlMutation(document, variables:.object(variables)))
        let field = operation == "commentCreate" ? "comment" : "issue"
        guard result[operation]?["success"] == .bool(true),
              result[operation]?[field]?["id"] == .string(id) else { throw ComponentAdapterError.unknown }
    }

    func choice(_ kind: String, _ value: String) async throws {
        let directory = try await directory(kind, exact:LinearScope.uuid(value))
        guard directory["items"]?.arrayValue?.count == 1,
              directory["items"]?.arrayValue?.first?["id"] == .string(value) else {
            throw ComponentAdapterError.conflict
        }
    }

    func write(_ operation: String) async throws -> CJ {
        guard input["resource"] == .string(scope.resource) else { throw ComponentAdapterError.denied }
        if operation == "create" {
            let title = try text("title", limit:250)
            guard !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  !title.contains(where: \.isNewline) else { throw ComponentAdapterError.invalid }
            let id = try LinearScope.uuid(input["newId"]?.stringValue?.lowercased())
            let state = try text("stateId")
            try await choice("states",state)
            let values: CJ = .object(["id":.string(id), "title":.string(title), "teamId":.string(scope.team),
                                       "stateId":.string(state)])
            try await mutate(Self.createIssue,"issueCreate",id,["input":values])
            let (team, row, _) = try await issue(id)
            guard row["title"] == .string(title), row["stateId"] == .string(state) else {
                throw ComponentAdapterError.unknown
            }
            return try result(team,[row],"",verified:true)
        }
        let id = try LinearScope.uuid(input["id"]?.stringValue)
        let field = try text("field")
        let value = try text("value")
        var update = [String:CJ]()
        if operation == "update" {
            switch field {
            case "assigneeId":
                if value != "unassigned" { try await choice("members",value) }
                update[field] = value == "unassigned" ? .null : .string(value)
            case "stateId":
                try await choice("states",value)
                update[field] = .string(value)
            case "priority":
                guard let priority = Int(value), (0...4).contains(priority), String(priority) == value
                else { throw ComponentAdapterError.invalid }
                update[field] = .int(priority)
            default: throw ComponentAdapterError.invalid
            }
        } else if operation != "comment" { throw ComponentAdapterError.denied }
        // Compare the approved target and old values immediately before a single dispatch.
        // Linear has no atomic expected-version field. Never retry after dispatch.
        let (team, old, _) = try await issue(id)
        guard ["version","key","stateId","assigneeId","priority"].allSatisfy({ old[$0] == input[$0] }) else {
            throw ComponentAdapterError.conflict
        }
        if operation == "comment" {
            let commentID = try LinearScope.uuid(input["newId"]?.stringValue?.lowercased())
            let body = try text("body",limit:4096)
            guard !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                throw ComponentAdapterError.invalid
            }
            let values: CJ = .object(["id":.string(commentID),"issueId":.string(id),"body":.string(body)])
            try await mutate(Self.postComment,"commentCreate",commentID,["input":values])
            let data = try await send(.graphql(Self.readComment, variables:.object(["id":.string(commentID)])))
            guard try LinearScope.subject(data) == scope.org + "/" + scope.user,
                  let comment = data["comment"], comment["id"] == .string(commentID),
                  comment["user"]?["id"] == .string(scope.user), comment["issueId"] == .string(id),
                  comment["issue"]?["id"] == .string(id), comment["issue"]?["team"]?["id"] == .string(scope.team),
                  comment["body"]?.stringValue?.utf8.elementsEqual(body.utf8) == true else {
                throw ComponentAdapterError.unknown
            }
            var receipt = old.objectValue ?? [:]
            receipt["commentId"] = .string(commentID)
            receipt["body"] = .string(body)
            return try result(team,[.object(receipt)],"",verified:true)
        }
        let expected = CJ.string(value == "unassigned" ? "" : value)
        guard old[field] != expected else { throw ComponentAdapterError.conflict }
        try await mutate(Self.editIssue,"issueUpdate",id,["id":.string(id),"input":.object(update)])
        let (latest, current, _) = try await issue(id)
        guard current[field] == expected, old["version"] != current["version"] else {
            throw ComponentAdapterError.unknown
        }
        return try result(latest,[current],"",verified:true)
    }
}
