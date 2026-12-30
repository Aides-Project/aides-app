#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Real paired service, task queue, runner, in-scope files, check and journal.
/// The synthetic model can propose replacements and display types. It does
/// not choose file paths, provide chart values or issue operation receipts.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_BOOKS"] != nil))
struct ReadingIntegratedTests {
    struct Change: Decodable, Sendable {
        let path, before, after: String
    }
    private struct Cover: Decodable { let name, png: String }
    static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/ReadingBaseline")

    static func read<T: Decodable>(_ name: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: samples.appending(path: name + ".json")))
    }

    private static func images(in root: URL) throws -> [ChatFileAttachment] {
        let covers: [Cover] = try read("covers")
        return try covers.enumerated().map { index, cover in
            let dir = root.appending(path: "cover-\(index)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appending(path: cover.name)
            try Data(base64Encoded: cover.png)?.write(to: file, options: .withoutOverwriting)
            var attachment = try ChatFileSnapshot.read(file)
            attachment.keepSnapshot = true
            attachment.showImageInReply = true
            return attachment
        }
    }

    private static func library(_ f: OperationFixture, registry: ComponentRegistry,
                                variant: ReadingVariant?) async throws -> [LibraryDocument] {
        try await f.service.store.update { state in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let documents = try ["week.csv", "notes.md", "unselected.md"].map { name in
                var data = try name == "unselected.md" ? Data("UNSELECTED-CONTENT".utf8)
                    : Data(contentsOf: samples.appending(path: name))
                if let variant, name == "week.csv" { data = try variant.records(data) }
                let doc = LibraryDocument(binding: connector.id, name: name, digest: LocalImport.digest(data), version: 3)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try data.write(to: registry.file(doc.id), options: .withoutOverwriting)
                return doc
            }
            state.documents = documents
            state.revise()
            return documents
        }
    }

    private static func project(_ f: OperationFixture, changes: [Change], sender: UUID,
                                failing: Bool, variant: ReadingVariant?) async throws -> ProjectIntent {
        try await f.registerResourceHost()
        let service = f.service
        for change in changes {
            let file = f.folder.appending(path: change.path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(change.before.utf8).write(to: file, options: .withoutOverwriting)
        }
        let area = try #require(f.project.areaID)
        let previous = try #require(await service.store.snapshot().checkFolders?[f.project.id]?.binding.id)
        let script = try String(contentsOf: samples.appending(path: "check.sh"), encoding: .utf8)
        let selected = failing ? script.replacingOccurrences(of: "expected_weekend=110", with: "expected_weekend=109") : script
        try Data((variant?.script(selected) ?? selected).utf8).write(to: f.folder.appending(path: "check.sh"))
        let choice = ProjectFolderChoice(project: f.project.id, area: area, device: f.owner, folder: f.folder,
                                         platform: .trustedMac, canReport: false, previous: previous)
        let ticket = try choice.stage(in: service.host.directory)
        _ = try await service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
        let app = try await service.setApproval(f.chat.id,
            change: .init(mode: .full, previous: nil, confirmed: true), device: f.owner)
        let check = try #require(app.projects.first?.checkBinding)
        let access = ProjectEditAccess(mode: .direct, recursive: true)
        let request = try await f.chooseResource([
            "op": .string("start"), "purpose": .string("projectEditFolder"), "target": .id(f.owner),
            "area": .id(area), "project": .id(f.project.id), "access": try .encoding(access)
        ], device: sender).identifier("id")
        let registry = ComponentRegistry(workspace: service.host.directory)
        try LocalImport.makeDirectory(registry.data)
        let token = UUID()
        let file = registry.data.appending(path: token.uuidString + ".directory")
        let pin = try ComponentFilePin.choose(f.folder, directory: true)
        try JSONEncoder().encode(["path": f.folder.path, "parent": pin.identity, "request": request.uuidString,
                                  "issued": String(Date.now.timeIntervalSince1970)]).write(to: file)
        _ = try await f.chooseResource(["op": .string("select"), "ticket": .id(token), "id": .id(request)], device: f.owner)
        let grant = ProjectEditFolderChange(area: area, target: f.owner, previous: nil, ticket: request, access: access)
        let bound = try await service.setProjectEditFolder(f.project.id, change: grant, device: sender)
        try #require(bound.available && bound.binding?.access == access)
        return ProjectIntent(binding: check.id, policy: app.chats.first?.approval?.version, runCheck: true)
    }

    /// Only the metadata read by LocalModelLibrary is needed for simulated inference.
    private static func provider(_ f: OperationFixture) async throws -> LocalModelLibrary {
        let cache = f.root.appending(path: "fixture-models")
        let id = "qwen2.5-vl-3b-instruct-4bit"
        let folder = cache.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let revision = try #require(LocalModelCatalog.artifacts[id]?.revision)
        let data = Data(#"{"model_type":"qwen2_5_vl","vision_config":{},"quantization":{"bits":4}}"#.utf8)
        try data.write(to: folder.appending(path: "config.json"))
        try Data(revision.utf8).write(to: folder.appending(path: ".aides-ready"))
        let artifact = LocalModelArtifact(id: id, modelName: "Reading", repository: "fixture", revision: revision,
            architecture: "qwen2_5_vl", quantizationBits: 4, acceptsImages: true, contextLength: 32768, memoryBytes: nil,
            files: [.init("config.json", Int64(data.count), LocalImport.digest(data))])
        let library = LocalModelLibrary(directory: cache, store: f.service.store, artifacts: [id: artifact],
            transfer: { _, _, _, _ in throw CancellationError() })
        try await library.restoreProfiles()
        return library
    }

    static func generate(_ request: ModelRequest, changes: [Change], root: URL) throws -> String {
        let input = request.context
        let wire = try input.reviewableText()
        #expect(!wire.contains("UNSELECTED-CONTENT") && !wire.contains(root.path))
        #expect(!wire.contains("reading-test-01") && !wire.contains("hidden review") && !wire.contains("Reading shelf"))
        if input.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 ") {
            #expect(input.localOnly && input.history.isEmpty && input.attachments.isEmpty)
            #expect(!wire.contains("2026-12-21") && !wire.contains("海雾散了"))
            let nonce = try #require(input.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
            let block = try #require(input.blocks.first { $0.citation == "ProjectTargets" })
            let refs = try JSONDecoder().decode([[String: String]].self, from: Data(block.text.utf8))
            try #require(refs.count == changes.count)
            let items = try refs.map { row -> [String: String] in
                let change = try #require(changes.first { $0.path == row["path"] })
                #expect(row["original"] == change.before)
                return ["ref": try #require(row["ref"]), "op": "modify", "old": change.before, "new": change.after]
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["offer": String(nonce), "edits": items]),
                          as: UTF8.self)
        }
        #expect(!wire.contains("def format_summary"))
        let figures = wire.contains("2026-12-21"), note = wire.contains("海雾散了")
        if input.applicationInstructions.hasPrefix("You are a read-only document analyst.") {
            #expect(figures != note)
            #expect(input.attachments.isEmpty && !wire.contains("Verified project operations"))
            let source = try #require(input.blocks.first { $0.kind == .reference })
            let line = try #require(source.text.split(whereSeparator: \.isNewline).first {
                figures ? $0.contains("2026-12-21") : $0.contains("海雾散了")
            })
            return String(line)
        }
        #expect(figures && note && input.attachments.count == 3)
        #expect(wire.contains("Verified project operations") && wire.contains("verified=\(changes.count)"))
        let hint = try #require(input.blocks.first { $0.label == "Document review · possible matches" })
        #expect(hint.text.components(separatedBy: " line ").count == 3)
        let header = try #require(input.applicationInstructions.split(separator: "\n").first {
            $0.hasPrefix("AIDES-PRESENTATION/1 ")
        })
        let key = try #require(input.blocks.first { $0.kind == .reference && $0.text.contains("2026-12-21") }?.citation)
        return String(header) + "\n" + #"""
        {"summary":"Reading summary from the selected documents.","blocks":[
          {"kind":"weeklyReport","source":"\#(key)","fallback":"Report"},
          {"kind":"table","source":"\#(key)","fallback":"Rows"},
          {"kind":"chart","source":"\#(key)","payload":{"kind":"line","xLabel":"day","yLabel":"minutes"},"fallback":"Minutes"}
        ]}
        """#
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["zh", "en", "failedCheck", "zero", "missing"])
    func singleNaturalRequest(_ scenario: String) async throws {
        try await ChatProjection.$enabled.withValue(true) {
            try await ChatProjection.$turnEnabled.withValue(true) {
                try await ChatProjection.$projectEditEnabled.withValue(true) {
                    try await Self.exercise(scenario)
                }
            }
        }
    }

    private static func exercise(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let failing = scenario == "failedCheck"
        let variant = ReadingVariant(rawValue: scenario)
        let sender = scenario == "zh" ? f.peer : f.owner
        let service = f.service
        let reader = try await service.pair(code: service.host.createInvite(), name: "Reader")
        let viewer = reader.deviceID
        let prompts: [String: String] = try read("requests")
        let all: [Change] = try read("edits")
        let changes = all.filter { variant == nil || !$0.path.hasSuffix("cover.md") }
        let project = try await project(f, changes: changes, sender: sender, failing: failing, variant: variant)
        let local = try await provider(f)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let docs = try await library(f, registry: registry, variant: variant)
        let books = try await ChatReadingWidgetTests.install(f)
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.acceptsLocalImages })
        let catalog = try OperationGateway(registry: registry).options(.init(f.chat), device: sender, in: state)
        let widgets = state.analysisWidgetOptions(in: catalog.scope)
        let shelf = try #require(widgets.first { $0.id == books.connector })
        var selection = TurnSelection(revision: catalog.scope.revision)
        selection.modelID = model.id
        selection.documents = docs.prefix(2).map(\.id)
        selection.approved = selection.documents
        selection.analysisDocuments = selection.documents
        selection.analysisConnector = shelf.id
        selection.reportCanvas = .init(documentID: docs[0].id, version: docs[0].version, bindingID: docs[0].binding,
                                       allowExport: true)
        var invalid = selection
        invalid.approved.append(shelf.id)
        #expect(throws: (any Error).self) { try state.validateSelection(invalid, chat: f.chat, model: model) }
        let photos = try images(in: f.root)
        let question = try #require(prompts[scenario == "zh" ? "zh" : "en"])
        let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: photos, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, operation: project, componentLocale: scenario == "zh" ? "zh-Hans" : "en", requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: input, deviceID: sender)
        // Restore the previously signed edit independently of the request text.
        try await f.restoreSealedEdit(.readingBaseline)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        try #require(pin.editIntent?.needsDiscovery == true && pin.projectWork != nil)
        #expect(pin.basis?.allows(docs[2]) == false && pin.basis?.operationGrants == nil)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                ModelOutput(text: try generate(request, changes: changes, root: f.root), inputTokens: 120, outputTokens: 66)
            })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: local, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let final = await service.store.snapshot()
        try #require(status == .completed, "\(final.runs.first?.error ?? "No reply") after \(final.app.metrics.requests) calls")
        #expect(final.consumedLookups(for: task) == 3 && final.app.metrics.requests == 4)
        let bootstrap = try await service.bootstrap(deviceID: viewer)
        let chat = try #require(bootstrap.state.chats.first)
        try #require(chat.messages.map(\.role) == [.user, .assistant])
        let reply = try #require(chat.messages.last)
        let turn = try #require(reply.turnIdentity)
        #expect(turn.taskID == task && turn.attemptID == claim.owner.attemptID && turn.originMessageID == claim.origin)
        let output = try ReadingReplay(scenario: scenario)
        try await verifyReceipts(f, turn: turn, viewer: viewer, changes: changes, added: variant == nil ? 29 : 26,
                                 failures: variant != nil ? 3 : (failing ? 1 : 0), output: output)
        if let variant {
            try await variant.verify(f, turn: turn, reply: reply, reader: viewer, changes: changes)
            return
        }
        let blocks = try #require(reply.presentation?.blocks)
        let kinds = Set(blocks.map(\.kind))
        let expected = Set(["markdown", "gallery", "table", "file", "citation", "chart", "component", "canvas"])
        try #require(kinds == expected)
        #expect(reply.text == "Reading summary from the selected documents.")
        let checked = try #require(blocks.first?.text)
        #expect(checked.contains("280") && checked.contains("110") && checked.contains("40"))
        #expect(blocks.filter { $0.kind == "gallery" }.count == 3)
        try output.write(bootstrap, "bootstrap")
        if output.folder != nil {
            let home = try await service.homeSnapshot(viewer)
            #expect(home.workspaceID == bootstrap.cursor.workspaceID && home.revision == bootstrap.state.revision)
            #expect(home.conversations.isEmpty && home.items.isEmpty)
            try output.write(home, "home")
        }
        try output.write(bootstrap.state, "state")
        try output.write(viewer, "viewer")
        try output.write(task, "task")
        try output.write(turn.workspaceID, "workspace")
        try await verifySources(f, turn: turn, viewer: viewer, chat: chat, photos: photos, output: output)
        let export = try await verifyPreview(f, turn: turn, reply: reply, reader: reader, output: output)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: sender)
        try #require(try await service.store.claimQueuedReply() == nil)
        let inquiry = try await verifyInquiry(f, turn: turn, model: model.id, device: viewer, chinese: scenario == "zh",
                                              changes: changes)
        let reopened = try await AidesService(host: service.host)
        let history = try await reopened.bootstrap(deviceID: sender)
        let original = try #require(history.state.chats.first?.messages.first { $0.id == task })
        #expect(original.turnIdentity == turn)
        #expect(original.presentation?.blocks.map(\.kind) == blocks.map(\.kind))
        #expect(try await reopened.store.editHistory(inquiry, device: sender).run == task)
        let edits = try await reopened.store.routedEditResult(task, device: sender).summary
        #expect(edits.files.count == changes.count)
        for file in changes {
            #expect(try Data(contentsOf: f.folder.appending(path: file.path)) == Data(file.after.utf8), "\(file.path)")
        }
        try await verifyRevocation(reopened, turn: turn, sender: sender, viewer: viewer, document: docs[0].id, revision: export)
        try await verifyReversals(reopened, f: f, edits: edits, changes: changes)
    }
}
#endif
