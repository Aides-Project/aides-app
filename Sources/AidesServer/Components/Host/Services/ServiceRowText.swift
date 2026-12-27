/// Fallback display fields for existing component layouts. Build from the
/// individual values, never by splitting provider text or editing wire IDs.
enum ServiceRowText {
    /// A picker or source line can have only one label. Keep the entire
    /// distinguishing value, including across separately paginated choices.
    static func qualified(_ name: String, by qualifier: String) -> String {
        if name.isEmpty { return qualifier }
        return qualifier.isEmpty ? name : "\(name) (\(qualifier))"
    }

    static func details(_ fields: [String]) -> String {
        fields.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func fileDetails(_ modified: String, bytes: Int?) -> String {
        details([modified, bytes.map { "\($0) B" } ?? ""])
    }
}
