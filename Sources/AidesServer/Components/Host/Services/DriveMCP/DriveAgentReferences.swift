import AidesCore
import Foundation

/// Stored exclusively inside a single volatile MailTurn. Native IDs and
/// opaque page tokens never leave the workspace host or enter a receipt.
struct DriveAgentReferences: Sendable {
    private struct Item: Sendable {
        let file: DriveMCPFile
        let id = UUID().uuidString
        let version = UUID().uuidString

        func row(text: String? = nil) -> CJ {
            var fields: [String:CJ] = ["id":.string(id), "version":.string(version),
                                       "title":.string(file.title), "type":.string(file.folder ? "folder" : "file")]
            fields["text"] = text.map(CJ.string)
            return .object(fields)
        }
    }

    private var items = [String:Item]()
    private var query: String?
    private var continuation: (cursor:String, token:String)?
    private var seenTokens = Set<String>()
    private(set) var revision = UUID()
    private var finished = false

    mutating func run(_ operation: String, input: CJ,
                      call: (DriveMCPCommand) async throws -> DriveMCPCommand.Result) async throws -> CJ {
        let denied = ComponentAdapterError.denied
        guard !finished, let fields = input.objectValue else { throw denied }
        var output = [String:CJ]()
        if operation == "find" {
            guard Set(fields.keys).isSubset(of:["query","cursor"]), let keyword = input["query"]?.stringValue,
                  try DriveMCPCommand.keyword(keyword) == keyword, seenTokens.count < 10 else { throw denied }
            if let query {
                guard let continuation, input["cursor"] == .string(continuation.cursor),
                      query.utf8.elementsEqual(keyword.utf8) else { throw denied }
            } else if input["cursor"] != nil { throw denied }
            guard case .page(let files, let next, var partial) = try await call(.search(keyword, token:continuation?.token))
            else { throw ComponentAdapterError.invalid }
            self.query = keyword
            continuation = nil
            var rows = [CJ]()
            for file in files {
                if let prior = items.values.first(where:{ $0.file.id == file.id }) {
                    guard prior.file == file else { throw ComponentAdapterError.conflict }
                    partial = true
                    continue
                }
                let item = Item(file:file)
                items[item.id] = item
                rows.append(item.row())
            }
            if let next {
                guard seenTokens.insert(next).inserted else { throw ComponentAdapterError.conflict }
                if seenTokens.count < 10 {
                    let cursor = UUID().uuidString
                    continuation = (cursor, next)
                    output["next"] = .string(cursor)
                }
                partial = true
            }
            output["items"] = .array(rows)
            output["status"] = .string(partial ? "partial" : rows.isEmpty ? "empty" : "ok")
        } else {
            guard ["details","extract"].contains(operation), Set(fields.keys) == ["id","version"],
                  let key = input["id"]?.stringValue, let item = items[key],
                  input["version"] == .string(item.version),
                  operation != "extract" || item.file.readable else { throw denied }
            guard case .metadata = try await call(.metadata(item.file)) else { throw denied }
            if operation == "extract" {
                guard case .excerpt(let text) = try await call(.read(item.file)),
                      case .metadata = try await call(.metadata(item.file)) else { throw denied }
                output = ["status":.string("partial"), "items":.array([item.row(text:text)])]
                finished = true
            } else {
                output = ["status":.string("ok"), "items":.array([item.row()])]
            }
        }
        revision = UUID()
        return .object(output)
    }
}
