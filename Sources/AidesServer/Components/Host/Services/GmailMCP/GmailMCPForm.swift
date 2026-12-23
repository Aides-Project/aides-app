import AidesCore
import Foundation

struct GmailMCPConfiguration: Sendable {
    let pins: [String: String]
    let reviewedAt: Date
    let ask: @Sendable (GmailMCPForm) async throws -> String?

    var quota: GmailProjectQuota?
    var lease: (@Sendable () async throws -> Void)?

    func validate() throws {
        let age = -reviewedAt.timeIntervalSinceNow
        guard !pins.isEmpty, age >= 0, age < 30 * 86_400 else { throw ComponentAdapterError.unavailable }
    }
}

struct GmailMCPChoice: Equatable, Sendable {
    let id: String
    let label: String
}

/// Human display only. Neither the opaque continuation nor the request body
/// is included. The UI must show all labels literally without resolving links.
struct GmailMCPForm: Sendable {
    let id = UUID()
    let operationID: UUID
    let tool: String
    let message: String
    let question: String
    let choices: [GmailMCPChoice]
    let expiresAt: Date

    // This local, single-use decision precedes the Google tool call. A
    // remembered provider decision can never answer the local review.
    init(review: String, operationID: UUID, saving: Bool) throws {
        self.operationID = operationID
        tool = saving ? "Aides · Draft" : "Aides · Send"
        message = try GmailMCPScreen.text(review,limit:32_768,multiline:true)
        question = saving ? "Save this Gmail draft only? / 仅保存此草稿？" : "Send this email once? / 发送此邮件一次？"
        choices = [.init(id:"DENY_ONCE",label:"Cancel / 取消"),
                   .init(id:"ALLOW_ONCE",label:saving ? "Save draft / 存草稿" : "Send once / 发送一次")]
        expiresAt = Date.now.addingTimeInterval(300)
    }

    init(_ result: CJ, operationID: UUID, tool: String, now: Date = .now) throws {
        let field = "approval_choice"
        // Only the initial, authorized call supplies a tool and arguments.
        // A challenge can ask a question but cannot redefine that call.
        func hasOverride(_ object: CJ) -> Bool {
            object["name"] != nil || object["arguments"] != nil || object["inputResponses"] != nil
        }
        guard !hasOverride(result), result["resultType"] == .string("input_required"), result["isError"] == nil,
              result["structuredContent"] == nil, result["content"] == nil,
              let requests = result["inputRequests"]?.objectValue, requests.count == 1,
              let request = requests[field], request["method"] == .string("elicitation/create"),
              !hasOverride(request), request["requestState"] == nil,
              let params = request["params"], !hasOverride(params), params["requestState"] == nil,
              params["mode"] == .string("form"), params["url"] == nil,
              let preview = params["message"]?.stringValue, !preview.isEmpty,
              let schema = params["requestedSchema"], schema["type"] == .string("object"),
              schema["required"] == .array([.string(field)]),
              let properties = schema["properties"]?.objectValue, properties.count == 1,
              let choice = properties[field], choice["type"] == .string("string"),
              let question = choice["title"]?.stringValue, !question.isEmpty,
              let codes = choice["enum"]?.arrayValue, let labels = choice["enumNames"]?.arrayValue,
              (2...12).contains(codes.count), codes.count == labels.count, codes.contains(.string("DENY_ONCE")),
              codes.contains(.string("ALLOW_ONCE")) else { throw ComponentAdapterError.unavailable }
        self.message = try GmailMCPScreen.text(preview,limit:32_768,multiline:true)
        self.question = try GmailMCPScreen.text(question,limit:2048)
        let supported = ["DENY_ONCE","ALLOW_ONCE","ALLOW_TOOL_ALWAYS","ALLOW_AUDIENCE_ALWAYS",
                         "ALLOW_RESOURCE_ALWAYS","ALLOW_OWNER_ALWAYS"]
        var seen = Set<String>(), names = Set<String>()
        self.choices = try zip(codes,labels).map { code, name in
            guard let value = code.stringValue, supported.contains(value), seen.insert(value).inserted,
                  let label = name.stringValue, !label.trimmingCharacters(in:.whitespaces).isEmpty,
                  names.insert(label).inserted else { throw ComponentAdapterError.unavailable }
            return .init(id:value,label:try GmailMCPScreen.text(label,limit:512))
        }
        if tool == "trash_message", choices.count != 2 { throw ComponentAdapterError.unavailable }
        self.tool = tool
        self.operationID = operationID
        self.expiresAt = now.addingTimeInterval(300)
    }

    func response(_ answer: String?, now: Date = .now) throws -> CJ {
        guard now < expiresAt, let answer, answer != "DENY_ONCE", choices.contains(where:{ $0.id == answer })
        else { throw ComponentAdapterError.denied }
        return .object(["approval_choice":.object(["action":.string("accept"),
            "content":.object(["approval_choice":.string(answer)])])])
    }
}
