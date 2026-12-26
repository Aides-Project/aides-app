import AidesCore
import Foundation

extension GroupX03b {
    /// Render the exact draft locally without contacting Nextcloud. The
    /// approved payload and live binding are checked again before dispatch.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{
            $0.profile == request.profile && request.operation["id"] == .string($0.operation)
        }) else { throw ComponentAdapterError.denied }
        guard route.action == "create" || route.action == "update" else { return nil }
        let session = try await route.authorize(request,transport:.init())
        try session.requireSelectedPurposes()
        let account = try session.principal()
        guard let calendar = request.selector, request.input["resource"] == .string(calendar),
              request.settings["resources"] == .array([.string(calendar)]), let endpoint = account.endpoint
        else { throw ComponentAdapterError.denied }
        try DAVRead.checkSegment(calendar)
        return try preview(route.operation,input:request.input,account:account.name,calendar:calendar,endpoint:endpoint)
    }

    static func preview(_ action: String, input: CJ, account: String, calendar: String, endpoint: String) throws -> String {
        let invalid = ComponentAdapterError.invalid
        guard let title = input["title"]?.stringValue,
              ![account,calendar,title,endpoint].contains(where:{ $0.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) })
        else { throw invalid }
        var lines = ["Nextcloud CalDAV · \(account.debugDescription) · \(endpoint)",
                     "\(calendar.debugDescription) · \(title.debugDescription)"]
        if action != "create" {
            guard let id = input["id"]?.stringValue, id.wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  let version = input["version"]?.stringValue, version.wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  let scope = input["scope"]?.stringValue, ["single","series"].contains(scope),
                  let guests = input["guests"]?.intValue, guests >= 0,
                  let notify = input["notify"]?.stringValue, notify.utf8.count <= 1024
            else { throw invalid }
            let targets = notify.components(separatedBy:", ")
            if action == "reply" {
                guard targets.count == 1, guests > 0 else { throw invalid }
            } else if guests > 0 {
                guard targets.count == guests else { throw invalid }
            }
            if guests == 0 {
                guard notify == "none" else { throw invalid }
            } else {
                guard targets.allSatisfy({ DAVSchedule.mailbox($0[...]) == $0 }) else { throw invalid }
            }
            let old = try GoogleInterval(input.field("previousStart"),input.field("previousEnd"))
            lines.append(scope == "series" ? "Entire series / 整个系列" : "One event / 单次日程")
            lines.append("Original / 原时间 · \(old.start) → \(old.end)")
            lines.append("May notify / 可能通知 · " + (guests == 0 ? "Nobody / 无" : notify))
            lines.append("Version / 版本 · \(version.prefix(12))")
        }
        switch action {
        case "create","move":
            let span = try CalDocument.interval(input)
            lines.append(action == "create" ? "Add personal event / 添加个人日程" : "Reschedule / 改期")
            lines.append("\(span.start) → \(span.end) · Exclusive end / 不含结束时间")
        case "cancel": lines.append("Mark cancelled / 标为已取消")
        case "reply":
            guard let answer = input["response"]?.stringValue,
                  let label = ["accepted":"Accept / 接受","declined":"Decline / 拒绝","tentative":"Tentative / 暂定"][answer]
            else { throw invalid }
            lines.append("Reply as the connected attendee / 以当前受邀账户回复 · " + label)
        default: throw invalid
        }
        return lines.joined(separator:"\n")
    }
}
