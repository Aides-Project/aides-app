import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Test setup uses the same paired, opaque import route as the settings page.
/// Leave the fixture's context counters unchanged for the subsequent scenario.
extension ComponentRegistry {
    func install(_ package: LocalImport, state: inout ServerState) throws {
        let token = UUID()
        try package.stage(in: workspace, id: token)
        let prior = state.contextRevision
        let revision = state.app.revision
        let device = PairedDevice(name: "Fixture installer")
        state.app.devices.append(device)
        defer {
            state.app.devices.removeAll { $0.id == device.id }
            state.contextRevision = prior
            state.app.revision = revision
        }
        if state.workspaceID == nil { state.workspaceID = UUID() }
        state.contextRevision = prior ?? 0
        var fixture = self
        fixture.testImports = true
        _ = try OperationGateway(registry: fixture).apply(.init(prior ?? 0, .install(token)), device: device.id, state: &state)
    }
}

struct ComponentTests {
    static let library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Tests/Fixtures/Components/library")

    @Test func installOnceBindTwiceAndDetectTampering() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        try registry.install(LocalImport(at: Self.library), state: &state)
        for name in ["Coding", "Learning"] {
            let area = Area(name: name, icon: .book, sortOrder: 0)
            state.app.areas.append(area)
            try state.bind(.init(area: area.id, component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents"))
        }
        let gateway = OperationGateway(registry: registry)
        let device = PairedDevice(name: "Fixture viewer")
        state.app.devices = [device]
        #expect(try gateway.inventory(state, device: device.id).packages.count == 1)
        #expect(state.bindings?.count == 2)
        var first = try #require(state.bindings?.first)
        first.enabled = false
        try state.bind(first)
        #expect(state.bindings?.filter(\.enabled).count == 1)
        let record = try #require(state.installed?.values.first)
        let file = registry.root.appending(path: record.directoryName + "/skills/review-spec/SKILL.md")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: Self.library.appending(path: "component.json"))
        let invalid = try gateway.inventory(state, device: device.id).invalid
        #expect(invalid == [record.storageKey])
        let settings = try state.componentCatalog(.object([:]),invalid:Set(invalid))
        let item = try #require(settings["installations"]?.list.first)
        #expect(item["invalid"] == .bool(true))
        #expect(Set(item["areas"]?.strings ?? []) == Set(state.app.areas.map { $0.id.uuidString }))
        let selected = try #require(state.app.areas.first)
        let scoped = try state.componentCatalog(.object(["area":.id(selected.id)]))
        #expect(scoped["installations"]?.list.first?["areas"] == .array([]))
        #expect(throws: (any Error).self) { try state.componentCatalog(.object(["area":.string("invalid")])) }
        #expect(throws: (any Error).self) { try LocalImport(at: registry.root.appending(path: record.directoryName)) }
    }
}

extension ComponentTests {
    @Test func boundedBilingualSearchAndTypedRecords() throws {
        let target = Passage(location: .init(UUID()), name: "验收标准.md", text: "断网恢复 testOfflineLaunch server_id")
        let other = Passage(location: .init(UUID()), name: "Example", text: "second")
        for query in ["验收", "断", "恢复", "offline", "server_id", "testOfflineLaunch", "验收 launch"] {
            let hits = LibrarySearch(query, in: [other, target])
            #expect(hits.hits == [target])
            #expect(!hits.degraded)
        }
        #expect(LibrarySearch("missing", in: [target]).hits.isEmpty)
        let query = RecordFilter(operation: .sum, field: "qty", equals: nil)
        #expect(try query.apply(to: "qty,name\n1,a\n2,b") == "3.0")
        #expect(throws: StorageError.self) { try query.apply(to: "total\n3") }
    }
}

extension ComponentTests {
    @Test func indexCanBeDeletedOrRebuiltWithoutChangingEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, contents: "离线启动")
        let gateway = OperationGateway(registry: f.registry)
        let store = try StateStore(directory: root, defaultState: f.state)
        let path = f.registry.file(f.first.id).appendingPathExtension("fts5")
        for _ in 0..<2 {
            try await gateway.rebuild(f.first, store: store)
            for exists in [true, false] {
                #expect(FileManager.default.fileExists(atPath: path.path) == exists)
                var turn = try await f.session()
                _ = try turn.plan(.lookup, model: f.model)
                let search = #"{"requests":[{"op":"search_resources","handle":"r1","query":"离线"}]}"#
                #expect(try await turn.consume(search, latest: fixedState(f.state)))
                #expect(turn.items.contains { $0.text == "离线启动" })
                if exists { try FileManager.default.removeItem(at: path) }
            }
        }
        try await store.update { $0.bindings = [] }
        await #expect(throws: StorageError.self) { try await gateway.rebuild(f.first, store: store) }
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }
}

import CoreText
import PDFKit

extension ComponentTests {
    @Test func extractsPageNumbersFromLocalPDFTextLayer() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        let output = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 250)
        let consumer = try #require(CGDataConsumer(data: output))
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in ["First page", "Offline recovery"] {
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x: 20, y: 150)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text))
            CTLineDraw(line, pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let doc = LibraryDocument(binding: UUID(), name: "Fixture.pdf", digest: LocalImport.digest(output as Data), version: 1)
        let file = registry.file(doc.id)
        try LocalImport.makeDirectory(file.deletingLastPathComponent())
        try (output as Data).write(to: file)
        let attachmentURL = root.appending(path: "small.pdf")
        try (output as Data).write(to: attachmentURL)
        let snapshot = try ChatFileSnapshot.read(attachmentURL)
        #expect(snapshot.text?.contains("Page 2") == true)
        #expect(snapshot.text?.contains("Offline recovery") == true)
        let search = LibrarySearch("recovery", in: try Passage.parse(doc, bytes: output as Data))
        #expect(search.hits.first?.location.position.hasPrefix("p. 2 ") == true)
    }
}

extension ComponentTests {
    @Test func legacyEditsCannotOverwriteDatasetsOrRetainRetiredConnections() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        let gateway = OperationGateway(registry: registry)
        let area = Area(name: "Test", icon: .book, sortOrder: 0)
        let device = PairedDevice(name: "Legacy")
        var state = ServerState()
        state.contextRevision = 0
        state.app.areas = [area]
        state.app.devices = [device]
        try registry.install(LocalImport(at: Self.library), state: &state)
        let key = try #require(state.installed?.keys.first)
        let binding = ComponentBinding(area: area.id, component: key, kind: .connector, entry: "documents")
        let dataset = ComponentDataset(id: binding.id, area: area.id, name: "Ledger",
            definition: .object(["id": .string("ledger")]), manager: UUID(uuidString: key),
            records: ["entries": [.object(["id": .string("unchanged")])]])
        state.components.datasets[dataset.id] = dataset
        var copy = state
        #expect(throws: (any Error).self) {
            try gateway.apply(.init(0, .bind(binding)), device: device.id, state: &copy)
        }
        // Replay an already inconsistent workspace. Both sets of data must
        // survive the older uninstall path with independent identities.
        try state.bind(binding)
        let doc = LibraryDocument(binding: binding.id, name: "Sample.md", digest: "fixture", version: 1)
        state.documents = [doc]
        let account = UUID(), other = UUID()
        state.components.connections[account] = .object(["installation": .string(key)])
        state.components.connections[other] = .object(["installation": .id(UUID())])
        _ = try gateway.apply(.init(0, .uninstall(key, [area.id])), device: device.id, state: &state)
        #expect(state.components.datasets[dataset.id]?.records == dataset.records)
        #expect(state.components.datasets[dataset.id]?.manager == nil)
        #expect(state.components.connections[account] == nil)
        #expect(state.components.connections[other] != nil)
        let detached = try #require(state.documents?.first?.binding)
        #expect(detached != dataset.id)
        #expect(state.components.datasets[detached]?.documentIDs == [doc.id])
        #expect(throws: (any Error).self) {
            try gateway.apply(.init(1, .deleteDocument(doc.id)), device: device.id, state: &state)
        }
    }
}

extension ComponentTests {
    @Test func actionsNeedTheDeclaredConnectorEvenWithoutDataSources() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        let area = Area(name: "Test", icon: .book, sortOrder: 0)
        state.app.areas.append(area)
        let manifest = #"""
        {"id":"demo","name":"Test","version":"1.0.0","minAidesVersion":"0.5.0","schemaVersion":1,
        "connectors":[{"id":"first","name":"First","entry":"connector/first.json"},
        {"id":"other","name":"Other","entry":"connector/other.json"}],
        "views":[{"id":"check","name":"Check","entry":"views/check.json","requires":["connector:first"]}]}
        """#
        let view = #"""
        {"title":"Test","layout":[{"type":"button","action":"show"}],"actions":[{"id":"show","operation":"inspect"}]}
        """#
        let operation = #"""
        {"operations":[{"id":"inspect","name":"Inspect","effects":["read","execute"],"availability":["view"],
        "input":{"type":"object"},"output":{"type":"object"},"execution":{"adapter":"cli","program":"/bin/pwd","arguments":["-P"]}}]}
        """#
        try registry.install(LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/first.json":Data(operation.utf8),"connector/other.json":Data(operation.utf8),
            "views/check.json":Data(view.utf8)]),state:&state)
        let key = try #require(state.installed?.keys.first)
        var page: [String:CJ] = ["kind":.string("view"),"entry":.string("check"),
                                  "installation":.string(key),"area":.id(area.id)]
        var draft = state
        #expect(throws: (any Error).self) { try draft.saveBinding(.object(page),registry:registry) }
        for name in ["other","first"] {
            try state.bind(.init(area:area.id,component:key,kind:.connector,entry:name))
            page["connector"] = .id(try #require(state.bindings?.last?.id))
            draft = state
            if name == "other" {
                #expect(throws: (any Error).self) { try draft.saveBinding(.object(page),registry:registry) }
            } else {
                try draft.saveBinding(.object(page),registry:registry)
                let saved = try #require(draft.bindings?.last)
                #expect(try draft.pageConnector(saved).entry == "first")
            }
        }
    }
}
