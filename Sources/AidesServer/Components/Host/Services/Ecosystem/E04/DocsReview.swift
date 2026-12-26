import AidesCore
import Foundation

extension EcoE04 {
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.action != "read" else { return nil }
        if request.operation["id"] == .string("export") { return try await WorkspaceOffice.review(request) }
        guard let route = routes.first(where:{
            $0.profile == request.profile && request.operation["id"] == .string($0.operation)
        }) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        try await session.check()
        let account = try session.principal()
        return try summary(request.input, account:account.name, id:request.selector, operation:route.operation)
    }

    /// Describe the proposed write without another pre-approval network call.
    /// No raw review value or OAuth subject is included in the approval text.
    static func summary(_ input: CJ, account: String, id: String?, operation: String) throws -> String {
        var lines = ["Google Docs · " + account.debugDescription]
        if operation == "create" {
            guard id == nil, let title = input["title"]?.stringValue, !title.isEmpty else {
                throw ComponentAdapterError.invalid
            }
            lines.append("New blank document · 新建空白文档 · " + title.debugDescription)
        } else {
            let names = ["replace":"Replace · 替换","append":"Append · 追加","bold":"Bold · 加粗",
                         "italic":"Italic · 斜体","underline":"Underline · 下划线","table":"Insert table · 插入表格"]
            guard operation == "commit", let id, DocsWorkflow.valid(id),
                  let tab = input["tab"]?.stringValue, let number = input["paragraph"]?.intValue,
                  let start = input["start"]?.intValue, let end = input["end"]?.intValue,
                  let mode = input["mode"]?.stringValue, let name = names[mode],
                  let text = input["text"]?.stringValue,
                  let rows = input["rows"]?.intValue, let cols = input["columns"]?.intValue,
                  input["review"]?.uuid != nil else { throw ComponentAdapterError.invalid }
            lines.append(id + " · " + tab.debugDescription + " · ¶ " + String(number))
            let stop = end == 0 ? "end / 末尾" : String(end)
            lines.append(name + " · UTF-16 [\(start), \(stop))")
            if mode == "table" { lines.append("\(rows) × \(cols)") }
            if !text.isEmpty { lines.append("→ " + text.debugDescription) }
            lines.append("Shared original · Google may notify collaborators. Audience unknown.")
            lines.append("将修改共享原件。Google 可能通知协作者，人数未知。")
        }
        return lines.joined(separator:"\n")
    }
}
