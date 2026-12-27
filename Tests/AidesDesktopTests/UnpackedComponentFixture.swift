import AidesCore
import Foundation

/// Exercise the same package and locale validation as a desktop import.
/// Resolve declarations from that snapshot only, without probing either root.
struct UnpackedComponentFixture {
    private let files: [String: Data]
    let manifest: ComponentJSON

    init(at root: URL) throws {
        try self.init(validated: LocalImport(at: root).files)
    }

    init(files: [String: Data]) throws {
        _ = try ComponentMessages.preflight(files)
        try self.init(validated: files)
    }

    private init(validated files: [String: Data]) throws {
        self.files = files
        guard let bytes = files["component.json"] else { throw StorageError("Missing component.json") }
        manifest = try ComponentJSONDocument.decode(bytes, path: "component.json")
    }

    private func definition(_ group: String, id: String) throws -> ComponentJSON {
        let matches = manifest[group]?.arrayValue?.filter { $0["id"] == .string(id) } ?? []
        guard matches.count == 1, let path = matches.first?["entry"]?.stringValue, let data = files[path]
        else { throw StorageError("Missing or ambiguous \(group) entry: \(id)") }
        return try ComponentJSONDocument.decode(data, path: path)
    }

    func connector(_ id: String) throws -> ComponentJSON {
        try definition("connectors", id: id)
    }

    func liveWidget(_ id: String) throws -> ComponentJSON {
        try NativePresentation.livePage(definition("widgets", id: id))
    }
}
