import AidesCore
import Foundation

enum GroupX01: ServiceAdapter {
    static let routes = ["searchanime","animedetails"].map { name in
        ServiceRoute(profile: "anilist", operation: name, action: "read",
                     origin: "https://graphql.anilist.co", endpoint: .publicAPI("https://graphql.anilist.co"),
                     methods: [], scopes: [], callers: ["view"],
                     inputs: name == "searchanime" ? ["query","cursor"] : ["animeId"],
                     requiresResource: false, uses: [.display])
    }
    private static let searches = AnimeSelection()

    /// The distributor has no reviewed grant for this tracking product.
    /// A package, account, preference or CLI flag cannot enable network access.
    static func requireEligibility(_ transport: ServiceTransport) throws {
        #if DEBUG
        if transport.isLoopbackTest { return }
        #endif
        throw ComponentAdapterError.denied
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try requireEligibility(session.transport)
        try session.requireSelectedPurposes()
        let request = session.request
        guard request.caller == "view", request.action == "read", request.profile == "anilist",
              request.binding.kind == .connector, request.binding.entry == "anilist",
              request.binding.enabled, request.operation["id"] == .string(session.route.operation),
              request.operation["connection"] == nil, request.settings["connection"] == nil,
              request.selector == nil, request.conditional == nil, request.purposeGrant?.allowed == [.display]
        else { throw ComponentAdapterError.denied }

        // The search and detail operations have distinct purpose pins. Bind
        // selection to their common area, device and host-issued generation.
        let scope = try TaskBasis.fingerprint([request.device.uuidString, TaskBasis.fingerprint(request.binding),
                                               TaskBasis.fingerprint(request.settings)])
        return try await searches.read(operation: session.route.operation, input: request.input, scope: scope,
            check: {
                try requireEligibility(session.transport)
                try await session.check()
                try session.requireSelectedPurposes()
            }, send: { command in
                try await session.send(command, path: [], limit: 2 << 20)
            })
    }
}

/// Short-lived traversal state only. Never store labels, responses, user
/// queries, URLs or personal progress. One explicit gesture sends one POST.
actor AnimeSelection {
    private struct Search {
        let queryPin: String
        let expires: ContinuousClock.Instant
        var page = 0
        var seen = Set<Int>()
        var current = Set<Int>()
        var next: String?
    }
    private let nonce = UUID().uuidString
    private var searches = [String:Search]()
    private var busy = Set<String>()

    func read(operation: String, input: CJ, scope: String,
              check: @Sendable () async throws -> Void,
              send: @Sendable (ServiceCommand) async throws -> ServiceResponse) async throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        try Task.checkCancellation()
        guard !scope.isEmpty, let fields = input.objectValue else { throw invalid }
        guard busy.insert(scope).inserted else { throw ComponentAdapterError.unavailable }
        defer { busy.remove(scope) }
        do {
            try await check()
            searches = searches.filter { $0.value.expires > .now }
            let command: ServiceCommand, selected: Int?, number: Int
            var search: Search
            switch operation {
            case "searchanime":
                guard Set(fields.keys).isSubset(of: ["query","cursor"]),
                      let raw = fields["query"]?.stringValue, (1...200).contains(raw.utf8.count),
                      raw.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      fields["cursor"] == nil || fields["cursor"]?.stringValue != nil else { throw invalid }
                let query = raw.trimmingCharacters(in: .whitespaces)
                guard !query.isEmpty else { throw invalid }
                let pin = try TaskBasis.fingerprint([nonce,query])
                if let token = fields["cursor"]?.stringValue, !token.isEmpty {
                    guard token.utf8.count == 36, let old = searches[scope], old.next == token,
                          old.queryPin == pin, old.page < AniListPage.maximum else {
                        return AniListPage(status: "expired").result(page: 1)
                    }
                    search = old
                } else {
                    searches[scope] = nil
                    search = Search(queryPin: pin, expires: .now + .seconds(300))
                }
                selected = nil
                number = search.page + 1
                command = .aniListSearch(keyword: query, page: number, perPage: AniListPage.size)
            case "animedetails":
                guard fields.count == 1, let text = fields["animeId"]?.stringValue,
                      text.utf8.count <= 10, let id = Int(text), String(id) == text,
                      (1...2_147_483_647).contains(id) else { throw invalid }
                guard let old = searches[scope], old.current.contains(id) else {
                    return AniListPage(status: "expired").result(page: 1)
                }
                search = old
                number = old.page
                selected = id
                command = .aniListMedia(id: id)
            default: throw invalid
            }
            try Task.checkCancellation()
            let page: AniListPage
            do {
                let response = try await send(command)
                page = try AniListPage.decode(response, page: number, selected: selected, previous: search.seen)
            } catch ServiceTransportError.timeout {
                page = .init(status: "unavailable")
            } catch ServiceTransportError.connection {
                page = .init(status: "offline")
            } catch ServiceTransportError.pagination {
                searches[scope] = nil
                page = .init(status: "invalid")
            }
            try Task.checkCancellation()
            try await check()
            guard search.expires > .now else {
                searches[scope] = nil
                return AniListPage(status: "expired").result(page: 1)
            }
            if selected == nil && ["ok","empty","limit"].contains(page.status) {
                search.seen.formUnion(page.candidates)
                search.current = page.candidates
                search.page = number
                search.next = page.more ? UUID().uuidString : nil
                if searches.count >= 128, let oldest = searches.min(by: { $0.value.expires < $1.value.expires }) {
                    searches[oldest.key] = nil
                }
                searches[scope] = search
                return page.result(page: number, next: search.next)
            }
            return page.result(page: number)
        } catch {
            searches[scope] = nil
            throw error
        }
    }
}
