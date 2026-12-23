import AidesCore
import Foundation

/// The signed field list is the maximum disclosure, even when the provider
/// includes additional account data or reflects an authorization header.
enum OAuthReadProjection {
    static let maximumResponse = 256 << 10

    static func decode(_ response: ServiceResponse, fields: [String], secret: HostAccountSecret) throws -> CJ {
        try response.requireSuccess()
        guard response.body.count <= maximumResponse else { throw ComponentAdapterError.limit }
        guard response.status == 200, OAuthStandardService.isJSON(response) else {
            throw ComponentAdapterError.invalid
        }
        guard (1...32).contains(fields.count), Set(fields).count == fields.count,
              let object = try? ComponentJSONDocument.decode(response.body, path: "service", maxDepth: 16).objectValue
        else { throw ComponentAdapterError.invalid }
        let credentials = [secret.access, secret.refresh].compactMap { $0 }
        var allowed = [String: CJ]()
        for field in fields {
            // Swift dictionary lookup accepts canonically equivalent names.
            // Only the exact signed field is authorized for disclosure.
            guard let index = object.index(forKey: field), object[index].key.utf8.elementsEqual(field.utf8) else {
                throw ComponentAdapterError.invalid
            }
            let value = object[index].value
            switch value {
            case .string(let text):
                guard text.utf8.count <= 8 << 10 else { throw ComponentAdapterError.limit }
                guard ComponentContentText.safe(text) else { throw ComponentAdapterError.invalid }
                guard !credentials.contains(where: { text.range(of: $0, options: .literal) != nil }) else {
                    throw ComponentAdapterError.denied
                }
            case .number(let number):
                guard abs(number) <= 9_007_199_254_740_991 else { throw ComponentAdapterError.invalid }
                guard !credentials.contains(where: { Double($0) == number }) else { throw ComponentAdapterError.denied }
            case .bool: break
            default: throw ComponentAdapterError.invalid
            }
            allowed[field] = value
        }
        let result = CJ.object(allowed)
        guard try JSONEncoder().encode(result).count <= 32 << 10 else { throw ComponentAdapterError.limit }
        return result
    }
}
