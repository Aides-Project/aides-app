import AidesCore
import Foundation

struct MastodonDraft: Sendable {
    let body, visibility, language, warning, authorship, mentions: String

    init(_ input: CJ) throws {
        body = try MastodonAccess.checked(input.field("body"), bytes: 16_384)
        warning = try MastodonAccess.checked(input["warning"]?.text ?? "", bytes: 4096)
        visibility = try input.field("visibility")
        authorship = try input.field("authorship")
        language = try input.field("language")
        guard ["public", "unlisted", "private", "direct"].contains(visibility),
              ["self", "assisted"].contains(authorship),
              language.wholeMatch(of: /[a-z]{2}/) != nil,
              Locale.LanguageCode.isoLanguageCodes.contains(Locale.LanguageCode(language)),
              authorship == "self" || body.contains(/(?:^|\s)#AI(?:$|\s)/),
              warning.trimmingCharacters(in: .whitespacesAndNewlines) == warning,
              !warning.contains(where: \.isNewline),
              !warning.contains("@"), !warning.contains("＠"),
              !body.contains("＠") else { throw ComponentAdapterError.invalid }
        var found = [String]()
        // Reject ambiguous recipients instead of dropping them from review.
        // @ in a canonical status URL is part of its path, not a mention.
        // Avoid hiding a recipient behind an adjacent URL or its query.
        // Only @ at the beginning of a canonical post path is unambiguous.
        for url in body.matches(of: #/https?://[^\s]+/#) where url.output.contains("@") {
            guard url.output.wholeMatch(of: #/https://[A-Za-z0-9.-]+/@[A-Za-z0-9_]+/[1-9][0-9]{0,19}/#) != nil
            else { throw ComponentAdapterError.invalid }
        }
        let text = body.replacing(#/https?://[^\s]+/#, with: " ")
        let pattern = /(?:^|[\s(（])(@[A-Za-z0-9_]{1,64}(?:@[A-Za-z0-9.-]+[A-Za-z0-9])?)(?=$|[\s,!?;:()，。！？；：（）]|\.(?:\s|$))/
        for match in text.matches(of: pattern) {
            let mention = String(match.output.1)
            let pieces = mention.dropFirst().split(separator: "@")
            if pieces.count == 2 {
                let host = String(pieces[1])
                let endpoint = try ServiceInstance(bound: "https://" + host, privateNetwork: false).endpoint
                guard endpoint.host == host, host.split(separator: ".").last?.contains(where: \.isLetter) == true else { throw ComponentAdapterError.invalid }
            }
            guard mention.utf8.count <= 320 else { throw ComponentAdapterError.limit }
            found.append(mention)
        }
        guard text.filter({ $0 == "@" }).count == found.joined().filter({ $0 == "@" }).count,
              found.count <= 32, visibility != "direct" || !found.isEmpty else { throw ComponentAdapterError.invalid }
        mentions = found.isEmpty ? "none" : found.joined(separator: " ")
    }

    func payload(supportsQuotePolicy: Bool) -> CJ {
        var fields: [String: CJ] = ["status": .string(body), "visibility": .string(visibility),
            "language": .string(language), "spoiler_text": .string(warning), "sensitive": .bool(!warning.isEmpty)]
        if supportsQuotePolicy { fields["quote_approval_policy"] = .string("nobody") }
        return .object(fields)
    }

    func count(reserved: Int) -> Int {
        // Charge the entire handle for federated mentions. This upper bound
        // also avoids guessing whether an instance can resolve that mention.
        let urls = body.matches(of: #/https?://[^\s]+/#)
        return warning.count + body.count + urls.reduce(0) { total, match in
            total + max(0, reserved - match.output.count)
        }
    }

    var audience: String {
        switch visibility {
        case "public": "Public, including public feeds / 公开，含公共时间线"
        case "unlisted": "Public via profile and link / 不列入公共时间线，主页和链接仍公开"
        case "private": "Followers and mentioned accounts / 关注者和被提及账号"
        default: "Mentioned accounts only, no end-to-end encryption / 仅被提及账号，无端到端加密"
        }
    }

    func validRecipients(_ row: CJ, host: String) -> Bool {
        guard let array = row["mentions"]?.arrayValue else { return false }
        func normalized(_ name: String) -> String {
            let value = name.lowercased()
            return value.contains("@") ? value : value + "@" + host
        }
        let expected = mentions == "none" ? [] : mentions.split(separator: " ").map { normalized(String($0.dropFirst())) }
        let actual = array.compactMap { $0["acct"]?.stringValue }.map(normalized)
        return actual.count == array.count && Set(actual) == Set(expected)
    }
}

struct MastodonPreview: Sendable {
    let draft: MastodonDraft
    let payload: CJ
    let author, rules, digest: String
    let limit, count: Int

    init(_ draft: MastodonDraft, access: MastodonAccess, actor: String, instance: CJ) throws {
        guard instance["domain"] == .string(access.site.endpoint.host),
              let version = instance["version"]?.stringValue, version.utf8.count <= 128 else { throw ComponentAdapterError.denied }
        let release = version.prefix(while: { $0.isNumber || $0 == "." }).split(separator: ".", omittingEmptySubsequences: false)
        guard release.count >= 2, let major = Int(release[0]), let minor = Int(release[1]),
              major > 4 || (major == 4 && minor >= 3),
              let config = instance["configuration"]?["statuses"],
              let limit = config["max_characters"]?.intValue, (1...1_000_000).contains(limit),
              let reserved = config["characters_reserved_per_url"]?.intValue, (1...1000).contains(reserved),
              let rules = instance["rules"]?.arrayValue, rules.count <= 128 else { throw ComponentAdapterError.denied }
        self.draft = draft
        payload = draft.payload(supportsQuotePolicy: major > 4 || minor >= 5)
        self.limit = limit
        author = "@" + actor + "@" + access.site.endpoint.host
        count = draft.count(reserved: reserved)
        guard count <= limit else { throw ComponentAdapterError.limit }
        let text = try rules.map { item in
            let description = item["hint"]?.stringValue ?? ""
            return try item.field("text") + (description.isEmpty ? "" : "\n" + description)
        }.joined(separator: "\n")
        self.rules = try MastodonAccess.checked(text, bytes: 32_768)
        digest = try TaskBasis.fingerprint([access.identity, author, version, String(limit), String(reserved),
            text, draft.authorship, draft.mentions, try TaskBasis.fingerprint(payload)])
    }

    func permitsQuotePolicy(_ row: CJ) -> Bool {
        // 4.3 and 4.4 normally omit this field. On 4.5+ absence is not
        // proof of nobody. The author may still have current_user=automatic.
        guard let policy = row["quote_approval"] else { return payload["quote_approval_policy"] == nil }
        return policy["automatic"] == .array([]) && policy["manual"] == .array([])
    }

    func item(_ token: String) -> CJ {
        .object(["id": .string("preview"), "title": .string(author), "author": .string(author),
                 "body": .string(draft.body), "visibility": .string(draft.visibility), "language": .string(draft.language),
                 "warning": .string(draft.warning), "mentions": .string(draft.mentions), "review": .string(token),
                 "limit": .int(limit), "count": .int(count), "rules": .string(rules)])
    }
}

// Opaque, single-use and RAM-only. A second client cannot consume a grant
// twice. Restart, expiry or any changed field requires a new preview.
actor MastodonReviews {
    static let shared = MastodonReviews()
    private var live = [String: (digest: String, expires: Date)]()

    func create(_ preview: MastodonPreview, now: Date = .now) throws -> String {
        live = live.filter { $0.value.expires > now }
        guard live.count < 1024 else { throw ComponentAdapterError.limit }
        let token = UUID().uuidString
        live[token] = (preview.digest, now.addingTimeInterval(300))
        return token
    }

    func consume(_ token: String, preview: MastodonPreview, now: Date = .now) throws {
        guard let grant = live[token], grant.expires > now, grant.expires <= now.addingTimeInterval(300),
              grant.digest == preview.digest else { throw ComponentAdapterError.conflict }
        // Every device can hold its own preview of this exact scoped draft.
        // Retire the whole set atomically before dispatch, even if the reply
        // is lost. A later explicit preview creates a new user decision.
        live = live.filter { $0.value.digest != grant.digest && $0.value.expires > now }
    }
}
