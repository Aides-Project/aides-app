import Foundation

extension CanvasDocument {
    /// Defense in depth for accidental free-text disclosures in labels,
    /// embedded source and results. Never use this screen to authorize data.
    package static func containsSensitiveText(_ text: String) -> Bool {
        let pattern =
            #"file:/{1,3}|/(?:Users|Volumes|private|home|var|tmp|etc)/|~/|\b[a-z]:\\\\|-----BEGIN [A-Z ]*PRIVATE KEY-----|\bbearer\s+[a-z0-9._~-]+|\b(?:gh[pousr]_|github_pat_|sk-)[a-z0-9_-]{12,}|\b(?:password|api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret)\\?["']?\s*[:=]"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    package func validatePortable() throws {
        guard isIndependentExample else { throw CocoaError(.coderInvalidValue) }
        let normalized = String(decoding: try encoded(validators: .standard), as: UTF8.self)
        guard !Self.containsSensitiveText(normalized) else { throw CocoaError(.coderInvalidValue) }
    }
}
