#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

private final class ReadingRunnerBundle: NSObject {}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_BOOKS"] != nil))
struct ChatReadingWidgetTests {
    struct Setup: Sendable {
        let connector: UUID
        let widget: UUID
        let view: UUID
        let dataset: UUID
    }

    static func install(_ f: OperationFixture, duplicate: Bool = false) async throws -> Setup {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_BOOKS"])
        let package = try LocalImport(at: URL(fileURLWithPath: path))
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        return try await f.service.store.update { state in
            try registry.install(package, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area: [key]]
            state.contextRevision = state.contextRevision ?? 0
            let id = try state.editDataset(.object(["action": .string("createDataset"), "area": .id(area),
                "installation": .string(key), "entry": .string("shelf"), "name": .string("Reading shelf")]),
                in: registry).identifier("dataset")
            func book(_ id: String, _ progress: Int, _ day: Int) -> CJ {
                .object(["id": .string(id), "version": .int(7), "title": .string("灯塔以南"),
                         "language": .string("zh-Hans"), "progress": .int(progress),
                         "updated": .string(String(format:"2026-12-%02dT10:00:00Z", day)),
                         "key": .string(id), "review": .string("hidden review"), "author": .string("林舟"),
                         "edition": .string("A"), "publisher": .string(""), "published": .string(""),
                         "isbn": .string(""), "pages": .int(200), "rating": .int(0), "aliases": .string("")])
            }
            var records = (2...13).map { book("finished-\($0)", 100, $0) }
            records.append(book("reading-test-01", 43, 1))
            if duplicate { records.append(book("other", 43, 1)) }
            state.components.datasets[id]?.records["books"] = records
            let connector = try state.saveBinding(.object([
                "installation": .string(key), "area": .id(area), "kind": .string("connector"),
                "entry": .string("shelf"), "operations": .array(["books", "browse", "current"].map(CJ.string)),
                "slots": .object(["shelf": .object(["dataset": .id(id),
                    "permissions": .array([.string("read"), .string("manage")])])])
            ]), registry: registry, device: f.owner)
            func bind(_ kind: String, _ entry: String) throws -> UUID {
                try state.saveBinding(.object(["installation": .string(key), "area": .id(area),
                    "kind": .string(kind), "entry": .string(entry), "connector": .id(connector)]),
                    registry: registry, device: f.peer)
            }
            let view = try bind("view", "shelf")
            let widget = try bind("widget", "current")
            state.revise()
            return Setup(connector: connector, widget: widget, view: view, dataset: id)
        }
    }

    @Test func explicitDisplayGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let setup = try await Self.install(f)
        let state = await f.service.store.snapshot()
        let scope = try state.resolve(f.chat)
        let binding = try state.activeBinding(setup.connector)
        let selected = try state.analysisWidget(binding: binding, scope: scope, locale: "zh-Hans")
        #expect(selected.page.id == setup.widget)
        #expect(selected.title.contains("图书"))
        #expect(selected.title.contains("Reading shelf"))
        let descriptor = try ChatReadingWidget(selected.page, binding: binding, in: state)
        #expect(descriptor.display.grant.allowed == [.display])
        for reason in ["hide", "pause", "project", "dependency", "account", "display"] {
            var copy = state
            var settings = try #require(copy.components.settings[binding.id]?.objectValue)
            switch reason {
            case "hide": copy.components.widgetLayout = [setup.widget: .object(["hidden": .bool(true)])]
            case "pause": copy.components.pausedAreas = [binding.area]
            case "project":
                let index = try #require(copy.bindings?.firstIndex { $0.id == setup.widget })
                copy.bindings?[index].projects = [UUID()]
            case "dependency": settings["operations"] = .array([.string("current")])
            case "account": settings["connection"] = .id(UUID())
            default: settings["dataPurposes"] = .array([])
            }
            copy.components.settings[binding.id] = .object(settings)
            #expect(throws: (any Error).self) { try copy.analysisWidget(binding: binding, scope: scope) }
        }
    }
}
#endif
