import AidesCore
import Foundation

/// Dictionary Services returns presentation-only content. The model may
/// learn that the lookup ran, never the matched term or definition.
enum DictionaryChat {
    static let profile = "apple.dictionary"
    static let notice = CJ.object(["status": .string(
        "Lookup completed. System dictionary results are for local display only. Do not infer the result. Label any independent explanation as AI-generated."
    )])

    static func matches(_ execution: CJ?) -> Bool {
        AppleHost.matches(execution) && execution?["profile"]?["id"] == .string(profile)
    }

    static func permits(_ declaration: ChatSummaryDeclaration) -> Bool {
        let fields = Set(declaration.fields)
        return declaration.mode == "temporary" && declaration.layout == "text" &&
            declaration.action == nil && declaration.operation == "lookup" &&
            fields.isSubset(of: ["source", "term", "found", "definition", "truncated"]) &&
            fields.isSuperset(of: ["source", "definition"])
    }

    static func validate(_ result: CJ) throws {
        guard result.objectValue?.count == 5, result["source"] == .string("system"),
              let term = result["term"]?.stringValue, (1...256).contains(term.utf16.count),
              let definition = result["definition"]?.stringValue, definition.utf16.count <= 8192,
              result["found"] == .bool(!definition.isEmpty), result["truncated"]?.boolValue != nil
        else { throw ComponentAdapterError.invalid }
    }

    /// Bind a display to this host-authorized call, without fingerprinting
    /// any dictionary content in the ordinary trace.
    static func location(binding: ComponentBinding, key: String) throws -> SourceLocation {
        let digest = try TaskBasis.fingerprint([profile, key])
        return SourceLocation(binding.id, version: binding.version, position: "operation/lookup/-1/" + digest)
    }
}
