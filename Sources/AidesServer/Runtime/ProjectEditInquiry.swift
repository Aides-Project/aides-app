import AidesCore
import Foundation

/// Persist only the reference, including the distinction between a local
/// lookup with no source and an ordinary model turn. A later edit must never
/// silently become the answer to an older question.
struct ProjectEditInquiry: Codable, Sendable {
    let source: UUID?

    enum Language: Sendable { case english, chinese }

    static func language(_ text: String) -> Language? {
        guard text.utf8.count <= 256 else { return nil }
        let query = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.?？!！ "))
        if query.wholeMatch(of: /(?:请问|请告诉我|请列出|帮我回顾一下)?[，, ]?(?:你|我们)?(?:刚才|刚刚|上次|上一轮|这次|这一轮|之前)?(?:你|我们)?(?:修改|更改|改动|编辑|改|变更)了?哪些(?:项目)?文件(?:呢|吗)?/) != nil ||
            query.wholeMatch(of: /(?:刚才|刚刚|上次|上一轮|这次|这一轮)?哪些文件被?(?:修改|更改|改动|编辑|改|变更)了(?:呢|吗)?/) != nil {
            return .chinese
        }
        if query.wholeMatch(of: /(?:please )?(?:tell me |show me |list )?(?:which|what) (?:project )?files (?:(?:did|have) (?:you|we) (?:just )?(?:change|edit|modify|update|changed|edited|modified|updated)|(?:were |have been )?(?:just )?(?:changed|edited|modified|updated))(?: just now| last time| (?:in )?(?:the )?(?:last|previous|this) turn)?/) != nil {
            return .english
        }
        return nil
    }

    func answer(_ language: Language) -> String {
        if source == nil {
            return language == .chinese ? "当前对话里没有可供核对的项目编辑记录。" :
                "There’s no project edit record I can check in this chat."
        }
        return language == .chinese ? "这里只回看本对话最近一次项目编辑请求的核验记录，未重新执行操作。" :
            "This is a read-only look at the last project edit request in this chat. Nothing was run again."
    }
}

extension ServerState {
    func editInquiryLanguage(_ run: Run) -> ProjectEditInquiry.Language? {
        guard run.handoffID == nil, run.editSeal == nil,
              let request = context.requests[run.id], request.scope.projectID != nil,
              request.basis?.recall != .selectedOnly,
              request.handoffDigest == nil, request.sensitiveReply == nil, context.mail[run.id] == nil,
              let chat = app.chats.first(where: { $0.id == run.chatID }),
              let input = try? run.acceptedInput(in: chat, request: request),
              let language = ProjectEditInquiry.language(input.message.text) else { return nil }
        return language
    }

    /// ServerState.runs is append-only. Do not skip an inaccessible or
    /// unsuccessful request in order to surface an older successful one.
    func priorEdit(for index: Int) -> UUID? {
        let question = runs[index]
        guard let request = context.requests[question.id], request.basis != nil,
              request.deviceTurn?.clarify != true, context.forgotten[question.inputMessageID] == nil,
              let source = runs.prefix(index).last(where: {
                  $0.chatID == question.chatID && ($0.editSeal != nil || context.requests[$0.id]?.editBlock != nil)
              }) else { return nil }
        let pin = context.requests[source.id]
        let intent: ProjectEditIntent
        if let save = source.weeklySave {
            guard source.status == .completed, pin == nil, save.intent.workspace == request.scope.workspaceID,
                  save.intent.project == request.scope.projectID, save.intent.area == request.scope.areaID,
                  save.intent.chat == request.scope.chatID else { return nil }
            intent = save.intent
        } else {
            guard let pin, let original = pin.editIntent, pin.scope.path == request.scope.path,
                  pin.scope.workspaceID == request.scope.workspaceID else { return nil }
            intent = original
        }
        guard request.scope.workspaceID == workspaceID, context.forgotten[source.inputMessageID] == nil,
              intent.revision == editRevisions?[intent.project],
              editFolders?[intent.project]?.binding.revision == intent.revision,
              request.deviceTurn?.target == nil || request.deviceTurn?.target == intent.target,
              let chat = app.chats.first(where: { $0.id == question.chatID }),
              let original = try? source.acceptedInput(in: chat, request: pin),
              let followUp = try? question.acceptedInput(in: chat, request: request),
              original.index < followUp.index else { return nil }
        return source.id
    }
}
