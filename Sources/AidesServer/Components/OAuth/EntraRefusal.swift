import AidesCore

/// Advisory UI hints only. Never forward provider error text or treat a hint
/// as authority to change consent, switch client or retry the grant.
enum EntraRefusal: String, Error {
    case adminConsentRequired
    case organizationPolicy

    var reply: CJ { .object(["denied": .bool(true), "entraRefusal": .string(rawValue)]) }

    private static func category(_ code: Int) -> Self? {
        switch code {
        case 90094: .adminConsentRequired
        case 53003, 530032, 530035: .organizationPolicy
        default: nil
        }
    }

    static func token(_ body: CJ) -> Self? {
        guard body["error"]?.stringValue?.isEmpty == false,
              let codes = body["error_codes"]?.arrayValue else { return nil }
        return codes.compactMap { $0.intValue.flatMap(category) }.first
    }

    static func callback(path: String, fields: [String: String]) -> Self? {
        let graph = EcosystemGraphOAuth.Product.allCases.contains { path == "/oauth/" + $0.rawValue }
        guard graph || path == "/oauth/outlook" || path == "/oauth/onedrive",
              fields["error"]?.isEmpty == false, fields["code"] == nil,
              let description = fields["error_description"],
              let diagnostic = description.prefixMatch(of: /^AADSTS([0-9]{5,6}):/),
              let number = Int(diagnostic.1) else { return nil }
        return category(number)
    }
}
