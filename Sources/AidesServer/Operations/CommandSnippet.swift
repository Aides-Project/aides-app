import AidesCore
import Foundation

/// A field name is not a value. Match assignments, label/value pairs and
/// credential formats, never an arbitrary occurrence inside another word.
enum OutputPrivacy: String, Codable, Sendable {
    case clear, pending, armored, singleQuoted, doubleQuoted

    private static let sensitive = try! NSRegularExpression(pattern:
        #"(?i)(?:-----BEGIN|[/\\~@%:=]|[a-z0-9_+\-]{20,}|[\w-]{22,}|(?:\d{1,3}\.){3}\d{1,3}|(?:\d[ -]?){8}"# +
        #"|(?<![a-z0-9])(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|ASIA|AIza|eyJ)[a-z0-9_+\-]+"# +
        #"|(?<![a-z0-9])(?:(?:api|access|private|client|refresh)[_ -]?)?(?:token|bearer|basic|cookie|session|secret|credentials?|private|pass(?:wd|word|phrase|code|port)?|auth(?:orization)?|key|signature|headers?|connection[_ -]?string|dsn|data source|user(?:name|id)?|e-?mail|address|phone|mobile|ssn|name|customer|recipient|sender|contact|otp|ip|uid)(?:\s+\S|[_"'.,\-]+\w|\d)"# +
        #"|(?:验证码|密码|凭据|电话|地址|姓名|邮箱|手机|密钥|用户|令牌|证件|身份证|护照)[\s"'、_-]*\w)"#)

    static func hides(_ normalized: String) -> Bool {
        guard !normalized.isEmpty else { return false }
        return sensitive.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil ||
            ModelContent.classify(normalized) != .ordinary
    }

    private static let unfinished = try! NSRegularExpression(pattern: #"(?i)(?:[:=]\s*(?:(?:bearer|basic)|("[^"]*)|('[^']*))?|\\)$"#)

    /// A dangling assignment or authorization scheme owns the next value,
    /// even if a display limit or an append divides the two records.
    mutating func consumes(_ normalized: String) -> Bool {
        let field = normalized.trimmingCharacters(in: .whitespaces)
        if self == .armored {
            if field.localizedCaseInsensitiveContains("-----END") { self = .clear }
            return true
        }
        if let start = field.range(of:"-----BEGIN", options:[.backwards, .caseInsensitive]),
           field[start.upperBound...].range(of:"-----END", options:.caseInsensitive) == nil {
            self = .armored
            return true
        }
        if self == .doubleQuoted || self == .singleQuoted {
            let mark: Character = self == .doubleQuoted ? "\"" : "'"
            if field.last == mark { self = .clear }
            return true
        }
        let pending = self == .pending
        if field.isEmpty { return pending }
        let range = NSRange(field.startIndex..., in: field)
        guard let match = Self.unfinished.firstMatch(in: field, range: range) else {
            self = .clear
            return pending
        }
        if match.range(at: 1).location != NSNotFound { self = .doubleQuoted }
        else if match.range(at: 2).location != NSNotFound { self = .singleQuoted }
        else { self = .pending }
        return true
    }
}

/// Bound and filter complete lines before retaining anything. Never attempt to
/// emulate a terminal, reconstruct a split token, or emit partial credentials.
struct CommandSnippet {
    static let maximum = 4096
    private(set) var text = ""
    private(set) var redacted = false
    private(set) var truncated = false

    init(_ bytes: Data, hidePath: Bool = false) {
        guard !bytes.isEmpty else { return }
        guard !hidePath, bytes.count <= 64 << 10, let input = String(data: bytes, encoding: .utf8),
              !input.localizedCaseInsensitiveContains("-----BEGIN") else {
            redacted = true
            return
        }
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        var privacy = OutputPrivacy.clear
        for part in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if text.utf8.count >= Self.maximum { truncated = true; break }
            let line = String(part)
            let check = line.precomposedStringWithCompatibilityMapping
            let withheld = privacy.consumes(check)
            guard line.utf8.count <= 512 else { truncated = true; continue }
            guard check.unicodeScalars.allSatisfy({ scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .privateUse, .lineSeparator, .paragraphSeparator, .unassigned: false
                default: true
                }
            }), !withheld, !OutputPrivacy.hides(check) else {
                redacted = true
                continue
            }
            let prefix = text.isEmpty ? "" : "\n"
            guard text.utf8.count + prefix.utf8.count + line.utf8.count <= Self.maximum else {
                truncated = true
                break
            }
            text += prefix + line
        }
    }
}
