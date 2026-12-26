import AidesCore
import Foundation

enum GroupS09: ServiceAdapter {
    static let routes = MastodonAccess.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let access = try MastodonAccess(session)
        let api = MastodonAPI(access: access) { command, path, params, headers in
            try await MastodonCooldown.shared.check(access.identity)
            let response = try await session.send(command, path: path, query: params, headers: headers)
            if [400, 401, 403, 404, 410, 422, 429].contains(response.status), case .post = command {
                session.rejectSpecializedMutation()
            }
            if [429, 503].contains(response.status) {
                let wait = max(1, min(86400, response.retryAfter ?? 5))
                await MastodonCooldown.shared.delay(access.identity, seconds: wait)
                throw MastodonRate(seconds: wait)
            }
            return response
        }
        return try await run(api) {
            try await session.check()
            let request = session.request
            let state = await request.store.snapshot()
            let reviewer = try BotOutboxPage.reviewer(state.components.receipts[request.id], operation: access.operation,
                origin: request.device, area: request.binding.area, binding: request.binding.id,
                generation: request.binding.generation, version: request.binding.version, now: .now)
            try state.requirePairedDevice(reviewer)
        }
    }

    static func run(_ api: MastodonAPI, beforeWrite: @Sendable () async throws -> Void) async throws -> CJ {
        let access = api.access
        let read = routes.contains(where: { $0.operation == access.operation && $0.action == "read" })
        do {
            let actor = try await api.verifyActor()
            switch access.operation {
            case "home", "bookmarks": return try await api.list()
            case "detail", "bookmark", "unbookmark": return try await api.selected(beforeWrite: beforeWrite)
            case "preview", "post": return try await api.publish(actor: actor, beforeWrite: beforeWrite)
            default: throw ComponentAdapterError.denied
            }
        } catch let rate as MastodonRate {
            guard read else { throw ComponentAdapterError.unavailable }
            return access.output([], status: "rateLimited", retry: rate.seconds)
        } catch let failure as ServiceTransportError where read && [.timeout, .connection].contains(failure) {
            return access.output([], status: "offline")
        }
    }

    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where: { request.operation["id"] == .string($0.operation) }) else {
            throw ComponentAdapterError.denied
        }
        if route.action == "read" { return nil }
        let access = try await MastodonAccess(route.authorize(request, transport: .init()))
        let header = "Mastodon · https://" + access.site.endpoint.host + " · #" + access.owner + "\n"
        let input = access.input
        if route.operation == "post" {
            let draft = try MastodonDraft(input)
            guard input["mentions"] == .string(draft.mentions), input["review"]?.uuid != nil else {
                throw ComponentAdapterError.conflict
            }
            return header + """
            Publish now / 立即发布 · \(draft.visibility) · \(draft.audience)
            May notify / 可能通知 · \(draft.mentions)
            Language / 语言 · \(draft.language) · \(draft.authorship)
            Content warning / 内容警告 · \(draft.warning.debugDescription)
            Body / 正文 · \(draft.body.debugDescription)
            Confirm rights and site rules. Disclose AI. / 确认发布权、实例规则与 AI 披露。
            mastodon.social and mastodon.online prohibit primarily AI accounts. / 这两站禁止主要发布 AI 内容的账号。
            """
        }
        let id = try input.field("id")
        let author = try MastodonAccess.checked(input.field("author"), bytes: 320)
        guard MastodonAccess.numeric(id), input["version"]?.text.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw ComponentAdapterError.invalid
        }
        let change = route.operation == "bookmark" ? "Add private bookmark / 加入本人收藏" : "Remove private bookmark / 移除本人收藏"
        return header + change + " · #" + id + " · " + author.debugDescription
    }

    /// Called only when the gateway constructs its own durable receipt.
    /// Never journal a post body, a bookmark, a timeline or a remote URL.
    static func stamp(_ row: inout [String: CJ], entry: String, input: CJ, result: CJ?) {
        guard entry == "mastodon", row["operation"] == .string("post"), row["source"] == .string("view"),
              let key = input["review"]?.uuid else { return }
        row["mastodonSubmission"] = .id(key)
        guard row["status"] == .string("ok"), let item = result?["items"]?.list.first,
              let id = item["id"]?.stringValue, MastodonAccess.numeric(id), let link = item["link"]?.stringValue,
              let url = URLComponents(string: link, encodingInvalidCharacters: false),
              let host = url.host, let resource = input["resource"]?.stringValue,
              resource.hasPrefix("mastodon." + host + "."), MastodonAccess.numeric(String(resource.dropFirst(host.count + 10))),
              url.path.wholeMatch(of: #//@[a-zA-Z0-9_]{1,64}/[1-9][0-9]{0,19}/#) != nil,
              url.path.hasSuffix("/" + id), link == "https://" + host + url.path else { return }
        row["mastodonStatus"] = .string(id)
        row["mastodonLink"] = .string(link)
    }
}
