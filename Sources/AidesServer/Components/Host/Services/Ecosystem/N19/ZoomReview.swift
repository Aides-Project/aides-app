import AidesCore
import Foundation

extension EcoN19 {
    /// A read-free preview. Only the account and exact signed request are
    /// available before approval. Re-read the target just before mutation.
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.action != "read" else { return nil }
        guard let route = routes.first(where:{
            $0.profile == request.profile && request.operation["id"] == .string($0.operation)
        }), request.selector == "me", request.input["resource"] == .string("me") else {
            throw ComponentAdapterError.denied
        }
        let session = try await route.authorize(request,transport:.init())
        try await session.check()
        let owner = try ZoomOwner(session.principal().subject)
        return try preview(request.input,owner:owner,op:route.operation,now:.now)
    }

    static func preview(_ input: CJ, owner: ZoomOwner, op: String, now: Date) throws -> String {
        let zone = try input.field("zone")
        let topic = try ZoomMeeting.safe(input.field("topic"),limit:op == "create" ? 200 : 512)
        var lines = ["Zoom · " + owner.account + " / " + owner.user, topic.debugDescription]
        if op == "create" {
            let date = try ZoomTime.proposed(input.field("start"),zone:zone,from:nil,now:now)
            guard let minutes = Int(try input.field("minutes")), (1...1440).contains(minutes) else {
                throw ComponentAdapterError.invalid
            }
            lines.append("Create · 新建 · " + date.ISO8601Format() + " · " + zone + " · " + String(minutes) + " min")
            lines.append("Waiting room · 等候室 · No calendar or email · 不写日历，不发邮件")
        } else {
            let id = try ZoomMeeting.number(input["id"])
            let occurrence = input["occurrence"]?.stringValue ?? ""
            let series = input["scope"] == .string("series")
            let kind = input["kind"]?.intValue
            let start = try ZoomTime.parse(input.field("start"))
            guard input["host"] == .string(owner.user), start > now,
                  series ? (kind == 8 && occurrence.isEmpty && op != "shift") :
                    (kind == 2 && occurrence.isEmpty || kind == 8 && occurrence.wholeMatch(of: /[0-9]{1,24}/) != nil)
            else { throw ComponentAdapterError.denied }
            lines.append(id + " · " + (series ? "Entire series · 整个系列" : "One date · 单场 " + occurrence))
            let old = start.ISO8601Format()
            if op == "cancel" {
                lines.append("Cancel · 取消 · " + old + " · " + zone)
                lines.append("Request cancellation notices · 请求发送取消通知")
            } else {
                let new = try ZoomTime.proposed(input.field("move"),zone:zone,from:start,now:now)
                lines.append(old + " → " + new.ISO8601Format() + " · " + zone)
                lines.append("Zoom may notify participants · Zoom 可能通知参会人")
            }
        }
        return lines.joined(separator:"\n")
    }
}
