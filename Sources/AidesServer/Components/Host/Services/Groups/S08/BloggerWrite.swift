import AidesCore
import Foundation

/// A preview is evidence of comparison, never authorization. OperationGateway
/// still decides whether a user approved this exact write. No draft data or
/// reusable authority survives restart.
actor BloggerGate {
    static let shared = BloggerGate()
    private struct Ticket {
        let selection, snapshot: String
        let expiry: ContinuousClock.Instant
    }
    private var tickets = [String:Ticket]()
    private var writing = Set<String>()
    private var delays = [UUID:ContinuousClock.Instant]()

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        if let until = delays[generation], until > now { throw ComponentAdapterError.unavailable }
        delays[generation] = nil
    }

    func delay(_ generation: UUID, retry: Int?, now: ContinuousClock.Instant = .now) {
        delays = delays.filter { $0.value > now }
        delays[generation] = max(delays[generation] ?? now,now + .seconds(min(86400,max(5,retry ?? 60))))
    }

    func preview(selection: String, snapshot: String, now: ContinuousClock.Instant = .now) throws -> String {
        tickets = tickets.filter { $0.value.expiry > now }
        guard tickets.count < 512 else { throw ComponentAdapterError.limit }
        let key = try TaskBasis.fingerprint([UUID().uuidString,selection,snapshot])
        tickets[key] = Ticket(selection:selection,snapshot:snapshot,expiry:now + .seconds(300))
        return key
    }

    func verify(_ key: String, selection: String, now: ContinuousClock.Instant = .now) throws -> String {
        guard let ticket = tickets[key], ticket.expiry > now, ticket.selection == selection
        else { throw ComponentAdapterError.conflict }
        return ticket.snapshot
    }

    func write(_ api: BloggerAPI) async throws -> CJ {
        let intent = api.intent
        let draft = try BloggerDraft(intent.input)
        let selection = try intent.selection(draft)
        let expected = try verify(intent.version,selection:selection)
        let key = intent.blog + "/" + intent.post
        guard writing.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(key) }
        let current = try await api.snapshot()
        guard current.writable, current.site.author == intent.author, current.site.blog.domain == intent.domain,
              try current.digest() == expected,
              try verify(intent.version,selection:selection) == expected else { throw ComponentAdapterError.conflict }
        // Claim all previews of the same draft before the only network write.
        // A lost acknowledgement cannot turn another preview into a retry.
        tickets = tickets.filter { $0.value.selection != selection }
        return try await api.commit(draft,snapshot:current)
    }
}

extension BloggerIntent {
    func selection(_ draft: BloggerDraft, site: BloggerSite? = nil) throws -> String {
        try TaskBasis.fingerprint([binding,blog,post,site?.author ?? author,site?.blog.domain ?? domain,
                                   try TaskBasis.fingerprint(draft.payload)])
    }
}

struct BloggerSnapshot: Sendable {
    let site: BloggerSite
    let post: BloggerPost?
    var writable: Bool { site.writable && (post?.editable ?? true) }
    func digest() throws -> String {
        try TaskBasis.fingerprint([site.blog.id,site.blog.domain,site.author,site.role,
            post?.id ?? "",post?.author ?? "",post?.updated ?? "",post?.state ?? "",
            post?.tag ?? "",post?.published ?? "",post?.title ?? "",post?.content ?? ""] + (post?.labels ?? []))
    }
}

extension BloggerAPI {
    func snapshot() async throws -> BloggerSnapshot {
        let site = try await site()
        let post = intent.post.isEmpty ? nil : try await post(intent.post,site:site)
        return BloggerSnapshot(site:site,post:post)
    }

    func compare(_ gate: BloggerGate) async throws -> CJ {
        let draft = try BloggerDraft(intent.input)
        let current = try await snapshot()
        var extra: [String:CJ] = ["preview":.string(draft.preview),
                                  "different":.bool(current.post?.matches(draft) != true)]
        if current.writable {
            let selection = try intent.selection(draft,site:current.site)
            extra["version"] = .string(try await gate.preview(selection:selection,snapshot:current.digest()))
        }
        return result(current.post.map { [$0.row] } ?? [],site:current.site,extra:extra)
    }

    fileprivate func commit(_ draft: BloggerDraft, snapshot: BloggerSnapshot) async throws -> CJ {
        let expected: String
        let query: [URLQueryItem]
        let path: [String]
        let command: ServiceCommand
        let when = try intent.schedule(now:.now)
        switch intent.operation {
        case "create":
            guard snapshot.post == nil else { throw ComponentAdapterError.denied }
            path = posts
            query = [.init(name:"isDraft",value:"true")]
            command = .post(draft.payload)
            expected = "DRAFT"
        case "edit":
            guard snapshot.post?.editable == true else { throw ComponentAdapterError.conflict }
            path = posts + [intent.post]
            query = [.init(name:"publish",value:"false")]
            command = .patch(draft.payload)
            expected = "DRAFT"
        case "schedule","publish":
            guard snapshot.post?.matches(draft) == true else { throw ComponentAdapterError.conflict }
            path = posts + [intent.post,"publish"]
            query = when.map { [.init(name:"publishDate",value:$0)] } ?? []
            command = .bloggerPublish
            expected = when == nil ? "LIVE" : "SCHEDULED"
        default: throw ComponentAdapterError.denied
        }
        let headers = snapshot.post?.tag.map { ["If-Match":$0] } ?? [:]
        let response = try await send(command,path,query,headers)
        try response.requireSuccess()
        // Never infer identity from a matching title, or publication from
        // an acknowledgement. An ambiguous outcome needs manual inspection.
        do {
            let receipt = try Self.decode(response)
            guard let id = receipt["id"]?.stringValue, BloggerIntent.validID(id),
                  receipt["blog"]?["id"] == .string(intent.blog), intent.post.isEmpty || id == intent.post,
                  receipt["status"] == nil || receipt["status"] == .string(expected),
                  receipt["author"] == nil || receipt["author"]?["id"] == .string(intent.author)
            else { throw ComponentAdapterError.unknown }
            let current = try await site()
            guard current.metadata == snapshot.site.metadata else { throw ComponentAdapterError.unknown }
            let post = try await post(id,site:current)
            guard post.author == intent.author, post.state == expected, post.matches(draft)
            else { throw ComponentAdapterError.unknown }
            if let when {
                guard let published = post.published, let instant = BloggerPost.date(published),
                      instant.ISO8601Format() == when else { throw ComponentAdapterError.unknown }
            }
            return result([post.row],site:current)
        } catch { throw ComponentAdapterError.unknown }
    }
}
