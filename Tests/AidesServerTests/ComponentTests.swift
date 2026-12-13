import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentTests {
    static let library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Components/library")

    @Test func installOnceBindTwiceAndDetectTampering() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        try registry.install(LocalImport(at: Self.library), state: &state)
        for name in ["Coding", "Learning"] {
            let area = Area(name: name, icon: .book, sortOrder: 0)
            state.app.areas.append(area)
            try state.bind(.init(area: area.id, component: "library", kind: .connector, entry: "documents"))
        }
        #expect(registry.catalog(state).packages.count == 1)
        #expect(state.bindings?.count == 2)
        var first = try #require(state.bindings?.first)
        first.enabled = false
        try state.bind(first)
        #expect(state.bindings?.filter(\.enabled).count == 1)
        let file = registry.root.appending(path: "library/skills/review-spec/SKILL.md")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: Self.library.appending(path: "component.json"))
        #expect(registry.catalog(state).invalid == ["library"])
        #expect(throws: (any Error).self) { try LocalImport(at: registry.root.appending(path: "library")) }
    }
}
