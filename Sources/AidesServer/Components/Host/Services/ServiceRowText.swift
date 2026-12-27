/// Fallback display fields for existing component layouts. Build from the
/// individual values, never by splitting provider text or editing wire IDs.
enum ServiceRowText {
    static func details(_ fields: [String]) -> String {
        fields.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func fileDetails(_ modified: String, bytes: Int?) -> String {
        details([modified, bytes.map { "\($0) B" } ?? ""])
    }
}
