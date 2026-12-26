import AidesCore
import Foundation

extension EcoE06 {
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.action != "read" else { return nil }
        if request.operation["id"] == .string("export") { return try await WorkspaceOffice.review(request) }
        guard let route = routes.first(where:{
            $0.profile == request.profile && request.operation["id"] == .string($0.operation)
        }) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        try await session.check()
        return try summary(request.input,account:session.principal().name,id:request.selector,
                           operation:route.operation,agent:route.profile == "googleslidesagent")
    }

    /// Present the proposed input, never provider text fetched in the background.
    /// Execution re-computes the review against the live file and revision.
    static func summary(_ input: CJ, account: String, id: String?, operation: String, agent: Bool) throws -> String {
        var lines = ["Google Slides · " + account.debugDescription,
                     agent ? "Local Chat · 本地对话" : "Manual · 手动"]
        if operation == "create" {
            guard id == nil, !agent, let title = input["title"]?.stringValue,
                  (1...200).contains(title.utf8.count) else { throw ComponentAdapterError.denied }
            lines.append("Create blank presentation · 新建空白演示文稿 · " + title.debugDescription)
            return lines.joined(separator:"\n")
        }
        guard operation == "commit", let id, GoogleOfficeFile.valid(id),
              let kind = input["kind"]?.stringValue, let slide = input["slide"]?.stringValue,
              let shape = input["shape"]?.stringValue, let position = input["position"]?.intValue,
              let value = input["value"]?.stringValue, (1...1000).contains(position),
              input["review"]?.text.utf8.count == 44 else { throw ComponentAdapterError.invalid }
        lines.append("File · 文件 · " + id)
        if kind != "add" {
            _ = try SlidesDeck.objectID(.object(["objectId":.string(slide)]))
            lines.append("Slide · 幻灯片 · " + slide)
        }
        switch kind {
        case "add":
            guard slide.isEmpty, shape.isEmpty, value.isEmpty else { throw ComponentAdapterError.invalid }
            lines.append("Insert blank slide at · 插入空白页至 · \(position)")
        case "move":
            guard shape.isEmpty, value.isEmpty else { throw ComponentAdapterError.invalid }
            lines.append("Move to position \(position) · 移至第 \(position) 页")
        case "text","fill":
            _ = try SlidesDeck.objectID(.object(["objectId":.string(shape)]))
            lines.append("Shape · 形状 · " + shape)
            if kind == "text" {
                guard (1...1024).contains(value.utf8.count) else { throw ComponentAdapterError.invalid }
                lines.append("Replace all text · 替换全部文字 → " + value.debugDescription)
                lines.append("Check formatting and overflow. 请检查格式及文字溢出。")
            } else {
                guard let color = ["blue":"蓝色","green":"绿色","amber":"琥珀色"][value]
                else { throw ComponentAdapterError.invalid }
                lines.append("Change fill · 更改填充色 → " + value + " · " + color)
            }
        default: throw ComponentAdapterError.invalid
        }
        lines.append("Edit the reviewed revision of the original. Google may notify collaborators. Audience unknown.")
        lines.append("仅修改已预览版本的原件。Google 可能通知协作者，人数未知。")
        return lines.joined(separator:"\n")
    }
}
