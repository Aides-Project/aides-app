import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HostFileSelectionTests {
    @Test func grantUsesLocalOneTimeChoiceAndHidesPath() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root.appending(path: "workspace"))
        try LocalImport.makeDirectory(registry.data)
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "files")
        let item = root.appending(path: "source.txt")
        try Data("source".utf8).write(to: item)
        let pin = try ComponentFilePin.choose(item, directory: false)
        func save(_ selection: ComponentFilePin, role: String = "source", actions: Set<String> = ["read"],
                  date: Date = .now, area: UUID? = nil) throws -> CJ {
            let grant = ComponentFileGrant(pin: selection, actions: actions, resource: "files", installation: binding.component,
                                           area: area ?? binding.area, entry: binding.entry, binding: nil, issued: date)
            let key = UUID()
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: key.uuidString + ".file-grant"))
            return .object(["fileTokens": .object([role: .id(key)])])
        }
        var values: [String:CJ] = ["resources":.array([.string("files")])]
        func edit(_ raw: CJ) throws {
            try HostFileSelection.edit(raw, prior: .object(values), binding: binding, registry: registry, fields: &values)
        }
        let raw = try save(pin)
        try edit(raw)
        #expect(throws: (any Error).self) { try edit(raw) }
        let visible = try #require(HostFileSelection.visible(.object(values)))
        #expect(visible["source"]?["name"] == .string("source.txt"))
        #expect(!String(decoding: try JSONEncoder().encode(visible), as: UTF8.self).contains(root.lastPathComponent))
        #expect(throws: (any Error).self) { try edit(save(pin, role: "output", actions: ["create"])) }
        #expect(throws: (any Error).self) { try edit(save(pin, area: UUID())) }
        #expect(throws: (any Error).self) { try edit(save(pin, date: .now.addingTimeInterval(-130))) }
        #expect(throws: (any Error).self) { try edit(save(ComponentFilePin.choose(registry.data, directory: true))) }
        let replaced = try save(pin)
        try Data("second".utf8).write(to: item, options: .atomic)
        #expect(throws: (any Error).self) { try edit(replaced) }
        let prior = CJ.object(values)
        var revoked = [String:CJ]()
        try HostFileSelection.edit(.object(["revokeFiles":.array([.string("source")])]),
                                   prior: prior, binding: binding, registry: registry, fields: &revoked)
        #expect(revoked["fileGrants"] == nil)
    }
}
