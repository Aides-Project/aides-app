import AidesCore
import Foundation

extension ComponentContextRead {
    struct SchemaPage {
        let text: String
        let end: Int
        let total: Int
    }

    /// Page the allowed projection, never the underlying operation. A byte
    /// offset must not bypass field privacy or split a UTF-8 scalar.
    func schemaPage(offset: Int, local: Bool) throws -> SchemaPage {
        let full: String
        if projectedList {
            full = "input {" + parameters + "}" + listMenuFields
        } else {
            let input = descriptor["input"] ?? .null
            let safe = try local ? AgentProjection.localResult(input) : AgentProjection.publicResult(input)
            guard safe == input else { throw LookupFailure.invalidResponse }
            let schema = String(decoding: try JSONEncoder.sortedComponent(input), as: UTF8.self)
            let detail = descriptor["description"]?.text ?? ""
            let fields = descriptor["output"]?["properties"]?.objectValue ?? [:]
            let names = CJ.object(fields.mapValues { _ in .null })
            let projected = try local ? AgentProjection.localResult(names) : AgentProjection.publicResult(names)
            let outputs = projected.objectValue?.keys.sorted().joined(separator: ",") ?? ""
            // A storage list's filter and output columns come from the
            // allowed collection, not the generic connector output object.
            let columns = ReadConditions.list(self) ? listMenuFields : ""
            full = detail + " input " + schema + " output {" + outputs + "}" + columns
        }
        try CloudBoundary.validate(full, local: local)
        let bytes = full.utf8
        guard offset >= 0, offset < bytes.count else { throw LookupFailure.invalidResponse }
        var end = min(bytes.count, offset + 1600)
        while end < bytes.count && bytes[bytes.index(bytes.startIndex, offsetBy: end)] & 0xc0 == 0x80 {
            end -= 1
        }
        return try SchemaPage(text: TurnReadingPages.bytes(full, in: offset..<end), end: end, total: bytes.count)
    }
}
