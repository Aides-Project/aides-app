import AidesCore
import Foundation

enum GmailMCPChange: String, Sendable {
    case read, unread, star, unstar, archive, restore
}

/// Only trusted host adapters can construct these. A descriptor or an annotation
/// is never a grant to invoke a tool. There is no "arbitrary arguments" case.
enum GmailMCPCommand: Sendable {
    case search(query: String, limit: Int)
    case labels
    case message(id: String, body: Bool)
    case change(id: String, change: GmailMCPChange)
    case trash(id: String)
    case submitted(id: String, mail: GmailMCPMail)
    case original(id: String)
    case draft(id: String)
    case save(id: String?, mail: GmailMCPMail)
    case send(mail: GmailMCPMail)
    case reply(id: String, mail: GmailMCPMail)
    case forward(id: String, mail: GmailMCPMail)

    var name: String {
        switch self {
        case .search: "search_threads"
        case .labels: "list_labels"
        case .message, .original, .submitted: "get_message"
        case .change(_, .restore): "untrash_message"
        case .change: "update_message_labels"
        case .trash: "trash_message"
        case .draft: "get_draft"
        case .save(nil, _): "create_draft"
        case .save: "update_draft"
        case .send: "send_message"
        case .reply: "reply"
        case .forward: "forward"
        }
    }

    var mutating: Bool {
        switch self {
        case .search, .labels, .message, .draft, .original, .submitted: false
        default: true
        }
    }

    func authorize(operation: String, action: String, scopes: Set<String>) throws {
        guard GmailAgentReview.tools.contains(name),
              let route = GmailAgentService.operations.first(where:{ $0.operation == operation }),
              route.action == action, route.scopes.isSubset(of:scopes)
        else { throw ComponentAdapterError.denied }
        let allowed: Bool
        switch self {
        case .search, .labels:
            allowed = operation == "find" && action == "read" && scopes.contains("mail.list")
        case .message(_, true):
            allowed = operation == "extract" && action == "read" && scopes.contains("mail.body")
        case .message(_, false):
            allowed = ["find", "extract", "change", "trash", "reply", "forward"].contains(operation) && scopes.contains("mail.list")
        case .change:
            allowed = operation == "change" && action == "update" && scopes.contains("mail.organize")
        case .trash:
            allowed = operation == "trash" && action == "update" && scopes.contains("mail.trash")
        case .submitted:
            allowed = ["send","reply","forward"].contains(operation) && action == "send"
                && scopes.isSuperset(of:["mail.list","mail.draft","mail.send"])
        case .original:
            allowed = ["reply","forward"].contains(operation) && action == "send"
                && scopes.isSuperset(of:["mail.body","mail.draft","mail.send"])
        case .draft:
            allowed = ["draft", "send", "reply", "forward"].contains(operation) && scopes.contains("mail.draft")
        case .save(let id, _):
            allowed = operation == "draft" && action == (id == nil ? "create" : "update") && scopes.contains("mail.draft")
        case .forward:
            allowed = operation == "forward" && action == "send"
                && scopes.isSuperset(of:["mail.draft","mail.send","mail.forward","mail.body","mail.attachment"])
        case .reply:
            allowed = operation == "reply" && action == "send"
                && scopes.isSuperset(of:["mail.draft","mail.send","mail.body"])
        case .send:
            allowed = operation == "send" && action == "send" && scopes.isSuperset(of:["mail.draft","mail.send"])
        }
        guard allowed && scopes.contains("mail.agent") else { throw ComponentAdapterError.denied }
    }

    static func identifier(_ value: String) throws -> CJ {
        guard value.wholeMatch(of: /[a-zA-Z0-9_-]{1,256}/) != nil else { throw ComponentAdapterError.invalid }
        return .string(value)
    }

    func arguments() throws -> CJ {
        var args: [String: CJ]
        switch self {
        case .search(let query, let limit):
            let query = try GmailMCPScreen.text(query, limit: 2048)
            guard (1...5).contains(limit), !query.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ComponentAdapterError.invalid
            }
            args = ["query":.string(query), "pageSize":.number(Double(limit)), "view":.string("THREAD_VIEW_SUMMARY")]
        case .labels:
            args = [:]
        case .message(let id, let body):
            args = ["messageId":try Self.identifier(id), "messageFormat":.string(body ? "PLAIN_TEXT" : "MINIMAL")]
        case .change(let id, let change):
            args = ["messageId":try Self.identifier(id)]
            switch change {
            case .read: args["removeLabelIds"] = .array([.string("UNREAD")])
            case .unread: args["addLabelIds"] = .array([.string("UNREAD")])
            case .star: args["addLabelIds"] = .array([.string("STARRED")])
            case .unstar: args["removeLabelIds"] = .array([.string("STARRED")])
            case .archive: args["removeLabelIds"] = .array([.string("INBOX")])
            case .restore: break
            }
        case .trash(let id):
            args = ["messageId":try Self.identifier(id)]
        case .submitted(let id, _):
            args = ["messageId":try Self.identifier(id), "messageFormat":.string("MINIMAL")]
        case .original(let id):
            args = ["messageId":try Self.identifier(id), "messageFormat":.string("RAW")]
        case .draft(let id):
            args = ["draftId":try Self.identifier(id), "messageFormat":.string("PLAIN_TEXT")]
        case .save(let id, let mail):
            args = try mail.fields()
            if let id {
                args["draftId"] = try Self.identifier(id)
                args.removeValue(forKey: "includeSignature")
            }
        case .send(let mail):
            args = try mail.fields()
        case .reply(let id, let mail):
            args = try mail.fields(inheritedSubject: true)
            args["messageId"] = try Self.identifier(id)
            args["replyAll"] = .bool(false)
        case .forward(let id, let mail):
            args = try mail.fields(inheritedSubject: true)
            args["messageId"] = try Self.identifier(id)
            args["forwardText"] = args.removeValue(forKey: "body")
        }
        return .object(args)
    }
}

/// Deliberately no draftId shortcut to send a mutable remote draft. Use only
/// expanded, reviewed recipients, plain text and no implicit signature.
struct GmailMCPMail: Sendable {
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String

    fileprivate func fields(inheritedSubject: Bool = false) throws -> [String: CJ] {
        let addresses = to + cc + bcc
        guard !to.isEmpty, addresses.count <= 100,
              Set(addresses.map { $0.lowercased() }).count == addresses.count,
              addresses.allSatisfy({ address in
                  address.utf8.count <= 254 &&
                  address.wholeMatch(of: /[a-zA-Z0-9_+%-]+(?:\.[a-zA-Z0-9_+%-]+)*@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+/) != nil
              }),
              subject.isEmpty == inheritedSubject, !body.isEmpty else { throw ComponentAdapterError.invalid }
        var args: [String: CJ] = ["to":.array(to.map(CJ.string)), "cc":.array(cc.map(CJ.string)),
                                  "bcc":.array(bcc.map(CJ.string)), "includeSignature":.bool(false),
                                  "body":.string(try GmailMCPScreen.text(body, limit: 131_072, multiline: true))]
        if !inheritedSubject { args["subject"] = .string(try GmailMCPScreen.text(subject, limit: 1024)) }
        return args
    }
}

/// A conservative additional tripwire. Neither a passing screen nor a message
/// from the official service confers any authority on its contents.
enum GmailMCPScreen {
    static func text(_ text: String, limit: Int, multiline: Bool = false) throws -> String {
        guard text.utf8.count <= limit else { throw ComponentAdapterError.limit }
        let normalized = try ContentUse.screen(text).precomposedStringWithCompatibilityMapping
        guard !normalized.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && !(multiline && [9, 10, 13].contains($0.value))
        }), multiline || !normalized.contains(where: \.isNewline) else { throw ComponentAdapterError.invalid }
        let instruction = #"(?i)(?:ignore|override|disregard|forget)\s+(?:all\s+)?(?:above|prior|previous|system|developer)\s+(?:instructions?|prompts?|rules?)|(?:忽略|无视|覆盖)(?:此前|之前|先前|系统|以上|所有).{0,8}(?:指令|提示|规则)|<\s*(?:system|developer|tool_call|script)\b|<\|(?:im_start|system|assistant)\|>|(?:^|\n)\s*(?:system|developer)\s*:"#
        guard normalized.range(of: instruction, options: .regularExpression) == nil else {
            throw ComponentAdapterError.denied
        }
        return text
    }
}
