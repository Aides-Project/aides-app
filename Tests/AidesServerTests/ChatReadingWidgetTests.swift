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
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let area = try #require(f.chat.areaID)
        let token = UUID()
        try package.stage(in: registry.workspace, id: token)
        let gateway = OperationGateway(registry: registry)
        let initial = await f.service.store.snapshot()
        let installed = try await gateway.manage(.object([
            "action": .string("install"), "token": .id(token), "revision": .int(initial.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement
        ]), device: f.owner, service: f.service)
        let installation = try installed.identifier("installation")
        let revision = await f.service.store.snapshot().contextRevision ?? 0
        _ = try await gateway.manage(.object([
            "action": .string("join"), "revision": .int(revision), "area": .id(area),
            "workspaceID": .id(try #require(initial.workspaceID)), "installation": .id(installation),
            "generation": .id(try installed.identifier("generation"))
        ]), device: f.peer, service: f.service)
        return try await f.service.store.update { state in
            let key = installation.uuidString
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
        for reason in ["hide", "pause", "disable", "membership", "project", "dependency", "account", "display"] {
            var copy = state
            var settings = try #require(copy.components.settings[binding.id]?.objectValue)
            switch reason {
            case "hide": copy.components.widgetLayout = [setup.widget: .object(["hidden": .bool(true)])]
            case "pause": copy.components.pausedAreas = [binding.area]
            case "membership": copy.components.areaMembers = [:]
            case "disable":
                let index = try #require(copy.bindings?.firstIndex { $0.id == setup.widget })
                copy.bindings?[index].enabled = false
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

#if DEBUG
extension ChatReadingWidgetTests {
    @Test(arguments: [false, true])
    func realProgressDoesNotEnterTheModelOrSummary(duplicate: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let setup = try await Self.install(f, duplicate: duplicate)
        let service = f.service
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.analysisConnector = setup.connector
        let input = NewMessage(text: "Show my reading widget", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await ChatProjection.$turnEnabled.withValue(true) {
            try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let request = try #require(initial.context.requests[task])
        let registry = ComponentRegistry(workspace: service.host.directory)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(request, latest: latest, work: claim.run, model: f.model, registry: registry,
                                        base: base, componentStore: service.store, componentHost: service.host)
        let plan = try turn.plan(.reply, model: f.model)
        let prompt = try plan.input.reviewableText()
        #expect(!prompt.contains("灯塔以南"))
        #expect(!prompt.contains("hidden review"))
        #expect(!prompt.contains("Reading shelf"))
        #expect(turn.catalog.operations.isEmpty)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        let original = try #require(state.app.chats.first?.messages.first { $0.id == task })
        let id = try #require(original.presentation?.blocks.compactMap(\.componentChatID).first)
        let text = String(decoding: try AppJSON.encoder().encode(original), as: UTF8.self)
        #expect(!text.contains("灯塔以南") && !text.contains("reading-test-01") && !text.contains("hidden review"))
        #expect(state.context.chatCards[task] == nil)
        #expect(state.projectChatCards(original, device: f.owner).presentation?.blocks.contains(.componentChat(id)) != true)
        let runner = Bundle(for: ReadingRunnerBundle.self).bundleURL.deletingLastPathComponent()
            .appending(path: "AidesComponentRunner")
        try #require(FileManager.default.isExecutableFile(atPath: runner.path))
        let io = ComponentDelivery(testRunnerURL: runner)
        try await ChatProjection.$turnEnabled.withValue(true) {
            let origin = try await service.visibleChatCard(task: task, id: id, device: f.peer, delivery: io)
            let owner = try await service.visibleChatCard(task: task, id: id, device: f.owner, delivery: io)
            #expect(owner.rows == origin.rows)
            #expect(owner.rows.first?["items.title"] == .string("灯塔以南"))
            #expect(owner.rows.first?["items.progress"] == .int(43))
            #expect(owner.page == setup.view && owner.action == nil && owner.expires != nil)
            let encoded = String(decoding: try AppJSON.encoder().encode(owner), as: UTF8.self)
            #expect(!encoded.contains("reading-test-01") && !encoded.contains("hidden review"))
            if duplicate {
                #expect(owner.reading?.pins.compactMap { $0 }.isEmpty == true)
                await #expect(throws: (any Error).self) {
                    try await service.visibleChatCardDestination(task: task, id: id, device: f.owner, index: 0, delivery: io)
                }
            } else {
                #expect(owner.reading?.pins != origin.reading?.pins)
                let selection = try await service.visibleChatCardDestination(task: task, id: id, device: f.owner,
                                                                              index: 0, delivery: io)
                #expect(selection["record"] == .string("reading-test-01"))
                #expect(selection["recordVersion"] == .int(7))
                #expect(selection["operation"] == .string("browse"))
                #expect(selection["readingPin"]?.stringValue == owner.reading?.pins[0])
                let view = try state.activeBinding(setup.view)
                let pane = try await service.invokePage(.object([
                    "action": .string("invoke"), "requestID": .id(UUID()), "area": .id(view.area),
                    "binding": .id(view.id), "version": .int(view.version), "presentationVersion": .int(4),
                    "readOnly": .bool(true), "source": .string("rows"), "operation": .string("browse"),
                    "project": .id(f.project.id), "hostCapabilities": HostCapability.advertisement,
                    "input": .object(["stage": .string("reading"), "page": .int(1), "search": .string(""),
                                      "field": .string("title")])
                ]), device: f.owner, delivery: io)
                let current = try #require(pane["data"]?["items"]?.list.first)
                #expect(current["id"] == selection["record"] && current["version"] == selection["recordVersion"])
                #expect(pane["data"]?["revision"] == selection["readingRevision"])
            }
            let authority = try state.readingAuthority(task: task, id: id, device: f.owner)
            let fabricated: CJ = .object(["items": .array([.object([
                "title": .string("灯塔以南"), "language": .string("zh-Hans"), "progress": .int(44),
                "updated": .string("2026-12-01T10:00:00Z")
            ])])])
            #expect(throws: (any Error).self) { try authority.project(fabricated, in: state) }
            let unchanged = await latest()
            #expect(unchanged.components.datasets[setup.dataset]?.revision == state.components.datasets[setup.dataset]?.revision)
            #expect(unchanged.components.receipts == state.components.receipts)
            #expect(throws: (any Error).self) { try state.readingAuthority(task: task, id: id, device: UUID()) }
            #expect(throws: (any Error).self) { try state.readingAuthority(task: task, id: UUID(), device: f.owner) }
            for reason in ["scope", "dataset", "disabled", "connector", "epoch", "memberEpoch", "viewer", "account"] {
                var copy = state
                switch reason {
                case "scope": copy.app.projects[0].areaID = UUID()
                case "dataset": copy.components.datasets[setup.dataset]?.revision += 1
                case "disabled": copy.components.widgetLayout = [setup.widget: .object(["hidden": .bool(true)])]
                case "connector": copy.bindings?.removeAll { $0.id == setup.connector }
                case "epoch": copy.components.areaEpochs = [try #require(f.chat.areaID): UUID()]
                case "memberEpoch":
                    let source = try state.activeBinding(setup.connector)
                    copy.rotateComponentEpoch(source.component, in: source.area)
                case "viewer": copy.app.devices.removeAll { $0.id == f.owner }
                default: copy.components.settings[setup.connector] = .object(["connection": .id(UUID())])
                }
                #expect(throws: (any Error).self) { try copy.readingAuthority(task: task, id: id, device: f.owner) }
                let projected = copy.projectChatCards(original, device: f.owner)
                #expect(projected.presentation?.blocks.contains(.componentChat(id)) != true)
            }
            try await service.store.update { changed in
                changed.components.datasets[setup.dataset]?.records["books"] = []
                changed.components.datasets[setup.dataset]?.revision += 1
                changed.revise()
            }
            await #expect(throws: (any Error).self) {
                try await service.visibleChatCard(task: task, id: id, device: f.owner, delivery: io)
            }
            await #expect(throws: (any Error).self) {
                try await service.visibleChatCardDestination(task: task, id: id, device: f.peer, index: 0, delivery: io)
            }
        }
    }
}
#endif
