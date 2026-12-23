import AidesCore
import Foundation

/// Provisioning is a host decision only. A dedicated project and AI-agent
/// desktop client require external review, deletion guarantees and a verified
/// Standard (unbilled) tier. No package, user preference or remote config
/// can opt in. Do not ship a hardcoded copy of discovered tool descriptors.
struct GmailAgentReview: Sendable {
    static let installed: Self? = nil
    static let tools: Set<String> = ["search_threads","get_message","update_message_labels",
                                      "trash_message","untrash_message","create_draft","get_draft",
                                      "send_message","reply","forward"]
    let clientID: String
    let firstObtained: Date
    let pins: [String:String]
    let quota: GmailProjectQuota
    let standardTier: Bool
    let verifiedDeletion: Bool

    func validate(now: Date = .now) throws {
        let age = now.timeIntervalSince(firstObtained)
        guard clientID.wholeMatch(of:/[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              age >= 0, age < 30 * 86_400, standardTier, verifiedDeletion,
              Set(pins.keys) == Self.tools,
              pins.values.allSatisfy({ $0.wholeMatch(of:/[a-f0-9]{64}/) != nil })
        else { throw ComponentAdapterError.unavailable }
    }
}

/// One actor per reviewed project, not per connection, device or account.
/// Local rolling limit supplements the provider's authoritative quota.
actor GmailProjectQuota {
    private let limit: Int
    private var calls = [ContinuousClock.Instant]()
    private var blockedUntil: ContinuousClock.Instant?
    private(set) var throttles = 0

    init(limit: Int) { self.limit = min(limit, 5000) }

    func reserve(now: ContinuousClock.Instant = .now) throws {
        calls.removeAll { $0.duration(to:now) >= .seconds(86_400) }
        guard calls.count < limit, blockedUntil.map({ $0 <= now }) ?? true else {
            throw GmailMCPError.rateLimited(nil)
        }
        calls.append(now)
    }

    func throttle(_ seconds: Int?, now: ContinuousClock.Instant = .now) {
        throttles += 1
        let next = now.advanced(by:.seconds(max(1,min(seconds ?? 60,86_400))))
        blockedUntil = max(blockedUntil ?? now,next)
    }
}

enum GmailAgentOAuth {
    static let origin = "https://gmailmcp.googleapis.com"
    static let scopes: Set<String> = ["mail.agent","mail.list","mail.body","mail.organize",
                                      "mail.trash","mail.local","mail.cloud","mail.draft","mail.send",
                                      "mail.forward","mail.attachment"]
    private static let email = "https://www.googleapis.com/auth/userinfo.email"
    static func requested(_ selected: Set<String>) throws -> Set<String> {
        guard selected.isSubset(of:scopes), selected.isSuperset(of:["mail.agent","mail.list"]),
              !selected.isDisjoint(with:["mail.local","mail.cloud"]) else { throw ComponentAdapterError.denied }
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

    static func profile(_ review: GmailAgentReview?) throws -> OAuthProvider {
        guard let review else { throw ComponentAdapterError.unavailable }
        try review.validate()
        return try OAuthProvider(id:"gmailagent",origin:origin,declaration:"gmailagent",
            authorize:"https://accounts.google.com/o/oauth2/v2/auth",
            token:"https://oauth2.googleapis.com/token",revoke:"https://oauth2.googleapis.com/revoke",
            issuer:"https://accounts.google.com",client:.registered(review.clientID),scopes:scopes,rotating:false,
            parameters:["access_type":"offline","include_granted_scopes":"false","prompt":"select_account consent"],
            requested:{ selected in
                try review.validate()
                return try requested(selected)
            }, granted:{ response,_ in
                let granted = try response.field("scope").components(separatedBy:" ").map { $0 == "email" ? email : $0 }
                guard Set(granted).count == granted.count else { throw ComponentAdapterError.denied }
                return Set(granted)
            }, verify:{ proof in
                try review.validate()
                let info = try await identity(proof.access,transport:proof.transport,beforeWrite:proof.check)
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
