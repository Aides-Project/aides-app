import AidesCore
import Foundation

/// Provisioning is a host decision only. A dedicated project and AI-agent
/// desktop client require external review, deletion guarantees and a verified
/// Standard (unbilled) tier. No package, user preference or remote config
/// can opt in. Do not ship a hardcoded copy of discovered tool descriptors.
struct GmailAgentReview: Sendable {
    #if DEBUG
    @TaskLocal static var installed: Self? = registered
    #else
    static let installed: Self? = registered
    #endif

    static func available(now: Date = .now) -> Bool {
        guard let installed else { return false }
        return (try? installed.validate(now:now)) != nil
    }

    private static let registered: Self? = {
        guard let registration = TrustedOAuth.registration(.gmailagent) else { return nil }
        return Self.review(registration)
    }()

    static func review(_ registration: TrustedOAuth.Registration) -> Self? {
        guard registration.review.service == .gmailagent, registration.valid(now:.now),
              let agent = registration.agent
        else { return nil }
        let review = Self(clientID:registration.clientID, firstObtained:agent.firstObtained,
                          pins:agent.pins, quota:GmailProjectQuota(limit:agent.dailyLimit),
                          standardTier:agent.standardTier, verifiedDeletion:agent.verifiedDeletion,
                          ceiling:registration.scopes)
        guard (try? review.validate()) != nil else { return nil }
        return review
    }

    static let tools: Set<String> = ["search_threads","get_message","update_message_labels",
                                      "trash_message","untrash_message","create_draft","get_draft",
                                      "send_message","reply","forward"]
    let clientID: String
    let firstObtained: Date
    let pins: [String:String]
    let quota: GmailProjectQuota
    let standardTier: Bool
    let verifiedDeletion: Bool
    var ceiling: Set<String>?

    func validate(now: Date = .now) throws {
        let age = now.timeIntervalSince(firstObtained)
        guard clientID.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              age >= 0, age < 30 * 86_400, quota.limit > 0, standardTier, verifiedDeletion,
              Set(pins.keys) == Self.tools, Set(pins.values).count == Self.tools.count,
              pins.values.allSatisfy({ $0.wholeMatch(of:/[a-f0-9]{64}/) != nil })
        else { throw ComponentAdapterError.unavailable }
    }
}

/// One actor per reviewed project, not per connection, device or account.
/// Local rolling limit supplements the provider's authoritative quota.
actor GmailProjectQuota {
    nonisolated let limit: Int
    private let perMinute: Int
    private var calls = [(time:ContinuousClock.Instant, daily:Int, minute:Int)]()
    private var blockedUntil: ContinuousClock.Instant?
    private var cleanup: Task<Void,Never>?
    #if DEBUG
    private(set) var throttles = 0
    #endif

    deinit { cleanup?.cancel() }

    /// Never inherit account context in the timer. No per-user usage data or
    /// failure history is kept. Expire idle project state even without traffic.
    private func scheduleExpiry() {
        guard cleanup == nil, let deadline = calls.first?.time.advanced(by:.seconds(86_400)) ?? blockedUntil
        else { return }
        cleanup = Task.detached { [weak self] in
            do { try await Task.sleep(until:deadline,clock:.continuous) }
            catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        let now = ContinuousClock.now
        cleanup = nil
        calls.removeAll { $0.time.duration(to:now) >= .seconds(86_400) }
        if let blockedUntil, blockedUntil <= now { self.blockedUntil = nil }
        scheduleExpiry()
    }

    init(limit: Int, perMinute: Int = 15_000) {
        self.limit = min(limit, 5000)
        self.perMinute = min(perMinute, 15_000)
    }

    // Apply the stricter per-user ceiling across the entire local project.
    // Count both halves of elicitation and charge discovery conservatively.
    // https://developers.google.com/workspace/gmail/api/reference/quota
    func reserve(tool: String? = nil, now: ContinuousClock.Instant = .now) throws {
        let daily = tool == "search_threads" ? 10 : 1
        let minute: Int = switch tool {
        case "search_threads": 700
        case "reply", "forward": 160
        case "send_message": 100
        case "get_message": 60
        case "get_draft": 45
        case "trash_message": 20
        case "create_draft": 10
        case "untrash_message", "update_message_labels": 5
        default: 1 // Drive and protocol requests
        }
        calls.removeAll { $0.time.duration(to:now) >= .seconds(86_400) }
        guard blockedUntil.map({ $0 <= now }) ?? true,
              calls.reduce(daily, { $0 + $1.daily }) <= limit,
              calls.reduce(minute, { $0 + ($1.time.duration(to:now) < .seconds(60) ? $1.minute : 0) }) <= perMinute
        else { throw GmailMCPError.rateLimited(nil) }
        calls.append((now,daily,minute))
        scheduleExpiry()
    }

    func throttle(_ seconds: Int?, now: ContinuousClock.Instant = .now) {
        #if DEBUG
        throttles += 1
        #endif
        let next = now.advanced(by:.seconds(max(1,min(seconds ?? 60,86_400))))
        blockedUntil = max(blockedUntil ?? now,next)
        scheduleExpiry()
    }
}

enum GmailAgentOAuth {
    static let origin = "https://gmailmcp.googleapis.com"
    static let scopes: Set<String> = ["mail.agent","mail.list","mail.body","mail.organize",
                                      "mail.trash","mail.local","mail.draft","mail.send",
                                      "mail.forward","mail.attachment"]
    private static let email = "https://www.googleapis.com/auth/userinfo.email"
    static func requested(_ selected: Set<String>) throws -> Set<String> {
        guard selected.isSubset(of:scopes), selected.isSuperset(of:["mail.agent","mail.list"]),
              selected.contains("mail.local") else { throw ComponentAdapterError.denied }
        let base = "https://www.googleapis.com/auth/gmail.messages."
        var result: Set<String> = ["openid",base + "readonly"]
        if selected.contains("mail.organize") { result.insert(base + "modify") }
        // Restore uses untrash_message. Host authorization for trash remains separate.
        if !selected.isDisjoint(with:["mail.organize","mail.trash"]) { result.insert(base + "delete") }
        let forward = selected.contains("mail.forward")
        guard !selected.contains("mail.send") || selected.contains("mail.draft"),
              selected.contains("mail.attachment") == forward,
              !forward || selected.isSuperset(of:["mail.send","mail.body"])
        else { throw ComponentAdapterError.denied }
        // Only the forward tool requires the broad modify grant. Never
        // interpret it as a grant of another Aides operation.
        if forward { return ["openid",email,"https://www.googleapis.com/auth/gmail.modify"] }
        if selected.contains("mail.draft") {
            result.insert(email)
            result.insert("https://www.googleapis.com/auth/gmail.drafts")
            if selected.contains("mail.send") { result.insert("https://www.googleapis.com/auth/gmail.send") }
        }
        return result
    }

    /// An approved read-only project must not advertise writes. Only enable
    /// forwarding with all of its separate prerequisite grants available.
    static func offered(_ ceiling: Set<String>) -> Set<String> {
        let read: Set<String> = ["mail.agent","mail.list","mail.local","mail.body"]
        func permitted(_ selected: Set<String>) -> Bool {
            (try? requested(selected).isSubset(of:ceiling)) == true
        }
        guard permitted(read) else { return [] }
        var result = read
        for scope in ["mail.organize","mail.trash","mail.draft"] where permitted(read.union([scope])) {
            result.insert(scope)
        }
        let send = read.union(["mail.draft","mail.send"])
        if result.contains("mail.draft"), permitted(send) {
            result.insert("mail.send")
            let forward = send.union(["mail.forward","mail.attachment"])
            if permitted(forward) { result.formUnion(forward) }
        }
        return result
    }

    static func profile(_ review: GmailAgentReview?) throws -> OAuthProvider {
        guard let review else { throw ComponentAdapterError.unavailable }
        let available = review.ceiling.map(offered) ?? scopes
        guard !available.isEmpty else { throw ComponentAdapterError.unavailable }
        return try adapter(client:review.clientID, available:available) { try review.validate() }
    }

    /// Reconstruct the original fingerprint even when the reviewed build has
    /// expired or narrowed its permissions. The adapter cannot escape cleanup.
    static func withdrawRetired(_ secret: HostAccountSecret, for account: HostAccount,
                                transport: ServiceTransport) async -> String {
        guard account.entry == "gmailagent", account.declaration == "gmailagent", account.origin == origin,
              let stored = secret.oauth, stored.standard == nil,
              stored.verifiedSubject.map({ $0.utf8.elementsEqual(account.subject.utf8) }) ?? true,
              stored.client.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              let provider = try? adapter(client:stored.client,available:scopes.union(["mail.cloud"]),retired:true,check:{})
        else { return "unconfirmed" }
        return await provider.withdraw(secret,for:account,transport:transport)
    }

    private static func adapter(client: String, available: Set<String>, retired: Bool = false,
                                check: @escaping @Sendable () throws -> Void) throws -> OAuthProvider {
        try check()
        return try OAuthProvider(id:"gmailagent",origin:origin,declaration:"gmailagent",
            authorize:"https://accounts.google.com/o/oauth2/v2/auth",
            token:"https://oauth2.googleapis.com/token",revoke:"https://oauth2.googleapis.com/revoke",
            issuer:"https://accounts.google.com",client:.registered(client),scopes:available,rotating:false,
            parameters:["access_type":"offline","include_granted_scopes":"false","prompt":"select_account consent"],
            requested:{ selected in
                try check()
                // Older grants could contain mail.cloud. Only this private
                // withdrawal path may reproduce their original remote mask.
                if retired && selected.contains("mail.cloud") {
                    return try requested(selected.subtracting(["mail.cloud"]).union(["mail.local"]))
                }
                return try requested(selected)
            }, granted:{ response,_ in
                let granted = try response.field("scope").components(separatedBy:" ").map { $0 == "email" ? email : $0 }
                guard Set(granted).count == granted.count else { throw ComponentAdapterError.denied }
                return Set(granted)
            }, verify:{ proof in
                try check()
                let info = try await identity(proof.access,transport:proof.transport,beforeWrite:{
                    try await proof.check()
                    try check()
                })
                try check()
                if proof.requested.contains(email) { _ = try address(info) }
                return try info.field("sub")
            })
    }

    static func identity(_ token: String, transport: ServiceTransport,
                         beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        let endpoint = try ServiceEndpoint(official:"https://openidconnect.googleapis.com/v1/userinfo")
        let response = try await transport.send(endpoint,url:endpoint.url(),method:"GET",
            headers:["Authorization":"Bearer " + token],limit:16_384,beforeWrite:beforeWrite)
        guard response.status == 200,
              response.headers["content-type"]?.lowercased().split(separator:";").first == "application/json",
              let user = try? ComponentJSONDocument.decode(response.body,path:"userinfo"),
              user["error"] == nil, let subject = user["sub"]?.stringValue,
              subject.wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil else { throw ComponentAdapterError.denied }
        return user
    }

    static func address(_ info: CJ) throws -> String {
        guard info["email_verified"] == .bool(true) else { throw ComponentAdapterError.denied }
        return try MailCompose.address(info.field("email"))
    }
}
