import Foundation

/// Bound and filter complete lines before retaining anything. Never attempt to
/// emulate a terminal, reconstruct a split token, or emit partial credentials.
struct CommandSnippet {
    static let maximum = 4096
    private(set) var text = ""
    private(set) var redacted = false
    private(set) var truncated = false

    private static let sensitive = try? NSRegularExpression(pattern:
        #"(?i)(?:[/\\~@%]|token|bearer|cookie|session|secret|credential|private|pass(?:wd|word|phrase)?\b|auth|key|signature|sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|ASIA|AIza|eyJ|[a-z0-9_+\-]{20,}|密码|凭据|令牌|密钥)"#)

    init(_ bytes: Data, hidePath: Bool = false) {
        guard !bytes.isEmpty else { return }
        guard !hidePath, bytes.count <= 64 << 10, let input = String(data: bytes, encoding: .utf8),
              !input.localizedCaseInsensitiveContains("-----BEGIN"), let matcher = Self.sensitive else {
            redacted = true
            return
        }
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        for part in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if text.utf8.count >= Self.maximum { truncated = true; break }
            let line = String(part)
            guard line.utf8.count <= 512 else { truncated = true; continue }
            let check = line.precomposedStringWithCompatibilityMapping
            guard check.unicodeScalars.allSatisfy({ scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .privateUse, .lineSeparator, .paragraphSeparator, .unassigned: false
                default: true
                }
            }), matcher.firstMatch(in: check, range: NSRange(check.startIndex..., in: check)) == nil else {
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
