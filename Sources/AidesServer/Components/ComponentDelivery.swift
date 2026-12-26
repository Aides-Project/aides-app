import AidesCore
import Foundation

/// Inject at the host boundary only. Neither the manifest nor a paired request
/// deserializes this type. The production transport never follows a redirect.
struct ComponentDelivery: Sendable {
    var conditional: ConditionalRead?
    var gitCapture: GitChatCapture?
    var transport: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = ComponentNetwork.deliver
    #if DEBUG
    var testRunnerURL: URL?
    var testHostHandler: (@Sendable (HostRequest) async throws -> CJ)?
    #endif

    static func checkDescriptor(_ verification: CJ) throws {
        guard let fields = verification.objectValue, !fields.isEmpty,
              Set(fields.keys).isSubset(of: ["status", "id", "equals"]) else { throw ComponentAdapterError.invalid }
        if let code = fields["status"], !(200...299).contains(code.intValue ?? 0) { throw ComponentAdapterError.invalid }
        if let id = fields["id"], !validPath(id.text) { throw ComponentAdapterError.invalid }
        if let matches = fields["equals"] {
            guard let pairs = matches.objectValue, (1...16).contains(pairs.count),
                  pairs.allSatisfy({ validPath($0.key) && validPath($0.value.text) }) else { throw ComponentAdapterError.invalid }
        }
    }

    private static func validPath(_ name: String) -> Bool {
        let parts = name.components(separatedBy: ".")
        return parts.count <= 8 && parts.allSatisfy { $0.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,63}/) != nil }
    }

    static func verify(_ verification: CJ, output: CJ, input: CJ) throws {
        try checkDescriptor(verification)
        func field(_ path: String, in value: CJ) -> CJ? {
            path.split(separator: ".").reduce(Optional(value)) { $0?[String($1)] }
        }
        if let status = verification["status"], status != output["status"] { throw ComponentAdapterError.unknown }
        if let path = verification["id"]?.stringValue {
            switch field(path, in: output) {
            case .string(let value) where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: break
            case let value? where (value.intValue ?? 0) > 0: break
            default: throw ComponentAdapterError.unknown
            }
        }
        for (outputPath, inputPath) in verification["equals"]?.objectValue ?? [:] {
            guard let expected = field(inputPath.text, in: input), expected != .null,
                  field(outputPath, in: output) == expected else { throw ComponentAdapterError.unknown }
        }
    }
}
