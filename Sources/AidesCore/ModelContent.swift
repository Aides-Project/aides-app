import CryptoKit
import Foundation

/// Classification is local and monotonic. Shortening or paraphrasing a source
/// must never lower its inherited classification.
public enum ModelContent {
    public enum Level: Int, Comparable, Sendable {
        case ordinary, sensitive, localOnly, credential
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private static let credentials = expressions([
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"(?<![a-z0-9_])(?:sk-(?:proj-|ant-)?|gh[pousr]_|github_pat_|xox[baprs]-)[a-z0-9_-]{16,}"#,
        #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#,
        #"\beyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]{8,}"#,
        #"\bhttp://127\.0\.0\.1:[0-9]{1,5}/oauth/[a-z0-9_-]+\?(?:[^\s#]*&)?(?:code|state)=[^\s&]+"#,
        #"(?:https?|imaps?)://[^\s/]+:[^\s/]+@"#,
        #"\bauthorization[\s"']*:\s*(?:bearer|basic)\s+[^\s",]+"#,
        // A scheme can follow Han text without a space. Keep it distinct
        // from the suffix of a Latin identifier, just like tokenField.
        #"(?<![a-z0-9])bearer\s+[a-z0-9._~+/-]+=*"#
    ])

    // An HTTP Basic value encodes user:password. A standalone scheme name
    // or an ordinary word after it is not evidence of a credential.
    private static let basicValue = try! NSRegularExpression(
        pattern: #"(?i)\bbasic\s+([a-z0-9+/]+={0,2})"#)

    private static func containsBasicValue(_ text: String, range: NSRange) -> Bool {
        var found = false
        basicValue.enumerateMatches(in: text, range: range) { match, _, stop in
            guard let match, let value = Range(match.range(at: 1), in: text) else { return }
            var encoded = String(text[value])
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
            if Data(base64Encoded: encoded)?.contains(0x3a) == true {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    // Check the required separator first. The full expression uses the
    // exact same rule on the same normalized string, including word boundaries.
    private static let separator = #"(?:[:=]|\bis\b|是|为)"#
    // Keep the token field distinct from a longer Latin identifier.
    // A preceding Han character or a separator is still a valid boundary.
    private static let tokenField = #"(?<![a-z0-9])(?:(?:access|refresh|id)[_ -]?)?token"#

    // A string may end at the label. In serialized text the next character
    // can be a JSON delimiter, not a value. A quoted delimiter on its own
    // is still a real value when it has a closing quote.
    private static let value = #"(?:[^\s"'“”‘’]|["'“‘](?:[^\s"'“”‘’,}\]]|[,}\]][^"'”’\r\n]*["'”’](?![\p{L}\p{N}_])))"#
    private static let assignment = expressions([
        separator,
        #"(?:password|passwd|passcode|"# + tokenField +
        #"|api[_ -]?key|(?:client[_ -]?)?secret|code[_ -]?verifier|(?:user|device)[_ -]?code|private[_ -]?key|otp|verification code|one[- ]time code|密码|口令|私钥|密钥|令牌|验证码|动态码)["'”’]?\s*"#
            + separator + #"\s*"# + value
    ])

    // Each of these rules requires at least three adjacent decimal digits.
    // Use ICU's Unicode digit class for the prerequisite as well as the match.
    private static let threeDigits = try! NSRegularExpression(pattern: #"\d{3}"#)
    private static let numericCredentials = expressions([
        #"(?:otp|verification code|security code|one[- ]time (?:code|password)|验证码|校验码|动态码)\s*\d{4,10}"#,
        #"\d{4,10}\s*(?:is your (?:verification code|otp|security code)|是您的验证码)"#
    ])
    private static let numericIdentities = expressions([
        #"(?<!\d)\d{6}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:[0-2]\d|3[01])\d{3}[\dX](?!\d)"#,
        #"(?<!\d)\d{3}-\d{2}-\d{4}(?!\d)"#,
        #"(?:passport|national[ _-]?id|identity[ _-]?card|ssn|social security|credit card|card number)(?:[ _-]?(?:number|no\.?))?[\s:="']+(?:is\s+)?[a-z0-9-]*\d{3,}"#
    ])

    // A number marker or assignment admits an all-letter identifier.
    // Without either, require a digit or hyphen in the same identifier.
    private static let identities = expressions([
        #"(?:身份证|证件|护照|社保|银行卡|信用卡)(?:件)?"#
            + #"(?:号(?:码)?[\s:="']*(?:是|为)?\s*|[\s"']*[:=是为][\s"']*|[\s"']*(?=[a-z]*[\d-]))[a-z\d-]{4,}"#
    ])

    // Only existence matters. Keeping alternatives separate lets ICU use
    // each rule's initial literal or character set on long ordinary text.
    private static func expressions(_ patterns: [String]) -> [NSRegularExpression] {
        patterns.map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }

    public static func classify(_ text: String, field: String? = nil, inherited: Level = .ordinary) -> Level {
        if inherited == .credential { return .credential }
        var level = inherited
        if let field {
            let key = field.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }
            switch key {
            case "password", "passwd", "passcode", "secret", "clientsecret", "token", "accesstoken",
                 "refreshtoken", "idtoken", "apikey", "privatekey", "otp", "verificationcode",
                 "authorization", "cookie", "setcookie", "credential", "credentials", "headers", "密码", "私钥", "验证码", "令牌", "密钥": return .credential
            case "ssn", "passport", "passportnumber", "idcard", "idnumber", "nationalid", "diagnosis",
                 "medicalrecord", "medicalhistory", "patientrecord", "patienthistory", "prescriptiondetails",
                 "病历", "病史", "病情", "医嘱", "诊断", "确诊", "处方明细", "检查报告", "化验结果", "住院记录",
                 "creditcard", "cardnumber", "身份证号", "证件号", "护照号":
                level = max(level, .sensitive)
            default: break
            }
        }
        let normalized = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"[\p{Cf}\\]"#, with: "", options: .regularExpression)
        let range = NSRange(location: 0, length: normalized.utf16.count)
        func matches(_ rule: NSRegularExpression) -> Bool {
            rule.firstMatch(in: normalized, range: range) != nil
        }
        if credentials.contains(where: matches) || assignment.allSatisfy(matches) ||
            containsBasicValue(normalized, range: range) { return .credential }
        let hasDigits = matches(threeDigits)
        if hasDigits && numericCredentials.contains(where: matches) { return .credential }
        if level == .ordinary && (identities.contains(where: matches) ||
            (hasDigits && numericIdentities.contains(where: matches))) { return .sensitive }
        return level
    }
}

/// Approval for the user's own message only. Never grants lookup, history,
/// automatic titles or permission to export any referenced source.
public struct SensitiveReplyConsent: Codable, Sendable, Equatable {
    public let id: UUID
    public let route: ChatModelRoute
    public let chatID: UUID
    private let digest: Data
    private let issued: Date

    public init(text: String, chatID: UUID, route: ChatModelRoute, now: Date = .now) {
        id = UUID()
        self.chatID = chatID
        self.route = route
        digest = Data(SHA256.hash(data: Data(text.utf8)))
        issued = now
    }

    public func matches(text: String, chatID: UUID, route: ChatModelRoute) -> Bool {
        self.chatID == chatID && self.route == route && !route.kind.isLocal &&
            digest == Data(SHA256.hash(data: Data(text.utf8)))
    }

    public func current(at now: Date = .now) -> Bool {
        (-30...300).contains(now.timeIntervalSince(issued))
    }
}
