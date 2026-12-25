import AidesCore
import Foundation

enum CloudBoundary {
    static func validate(_ text: String) throws {
        let knownCredentialFormats = [
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
            #"(?<![a-zA-Z0-9_])(?:sk-(?:proj-|ant-)?|gh[pousr]_|github_pat_|xox[baprs]-)[a-zA-Z0-9_-]{20,}"#,
            // Device codes are meaningful only in their original, native
            // authorization flow. Avoid blocking unrelated short identifiers.
            #"(?i)\b(?:(?:access|refresh|id)[_-]?token|client[_-]?secret|code[_-]?verifier|(?:user|device)[_-]?code)\\?["']?\s*[:=：]\s*\\?["']?[a-z0-9._~-]{6,}"#,
            #"(?i)\bhttp://127\.0\.0\.1:[0-9]{1,5}/oauth/[a-z0-9_-]+\?(?:[^\s#]*&)?(?:code|state)=[^\s&]+"#,
            #"(?i)\bauthorization\s*:\s*(?:bearer|basic)\s+\S+"#,
            #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#
        ]
        for pattern in knownCredentialFormats {
            if text.range(of: pattern, options: .regularExpression) != nil {
                throw StorageError("Possible credential in the approved material. Remove it or use a local model.")
            }
        }
    }
}
