// Opt-in, copied only into an isolated checkout. Never enumerate files.
import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct OfflineMaterialsProbe {
    struct Row: Decodable {
        let id: String
        let file: String
        let sha256: String
        let ask: String
        let range: String?
        let language: String?
        let pixels: Bool?
        let library: String?
        let full: Bool?
        let peer: Bool?
    }
    struct Sample: Encodable {
        let id: String
        var window = "normal"
        var status = "readFailed"
        var text = ""
        var evidence = [String]()
        var sources = [String]()
        var coverage = [String]()
        var timing = [String: Int]()
        var library = [String]()
        var libraryParts = 0
        var citations = [String]()
        var dispatched = false
        var omitted = [String]()
        var images = 0
        var bytes = 0
        var extraCalls = 0
        var trims = 0
    }

    private func elapsed(_ date: Date) -> Int { Int(Date().timeIntervalSince(date) * 1000) }

    private func read(_ row: Row, url: URL, sample: inout Sample) async throws -> [ChatFileAttachment] {
        let raw = try ChatAttachmentFiles.read(row.file, in: url.deletingLastPathComponent(), maximumBytes: 128 << 20)
        let hash = SHA256.hash(data: raw).map { String(format:"%02x",$0) }.joined()
        try #require(hash == row.sha256)
        if row.full == true { return [] }
        if let query = row.library, raw.count <= 2_097_152 {
            let start = Date()
            let doc = LibraryDocument(binding: UUID(), name: row.file, digest: hash, version: 1)
            if let parts = try? Passage.parse(doc, bytes: raw) {
                sample.libraryParts = parts.count
                sample.library = LibrarySearch(query, in: parts).hits.map { $0.location.position + "\n" + $0.text }
            }
            sample.timing["library"] = elapsed(start)
        }
        // BEGIN NEW
        if !row.file.isEmpty {
            let options = MaterialOptions(query: row.ask, range: row.range ?? "", pixels: row.pixels == true,
                                          language: row.language ?? "en-US", contextLength: __PREVIEW_WINDOW__)
            let review = try await SelectedMaterial.read(url, options: options)
            try #require(review.digest == hash)
            sample.coverage = review.coverage
            sample.timing.merge(review.timing) { _, b in b }
            return review.files
        }
        // END NEW
        return [try ChatFileSnapshot.read(url)]
    }

    private func install(_ row: Row, root: URL, fixture f: OperationFixture,
                         registry: ComponentRegistry) async throws -> TurnSelection {
        let bytes = try ChatAttachmentFiles.read(row.file, in: root, maximumBytes: 2_097_152)
        try #require(LocalImport.digest(bytes) == row.sha256)
        let setup = try await f.service.store.update { state -> CJ in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let area = try #require(f.project.areaID)
            let key = try #require(state.installed?.keys.first)
            state.contextRevision = state.contextRevision ?? 0
            try state.bind(ComponentBinding(area: area, component: key, kind: .connector, entry: "documents"))
            let binding = try #require(state.bindings?.last)
            state.revise()
            let package = try #require(state.installed?[key])
            return .object(["action":.string("importDocuments"), "workspaceID":.id(try #require(state.workspaceID)),
                "area":.id(area), "revision":.int(state.contextRevision ?? 0), "binding":.id(binding.id),
                "version":.int(binding.version), "installation":.string(key), "entry":.string(binding.entry),
                "generation":package.generation.map(CJ.id) ?? .null,
                "files":.array([.object(["name":.string(row.file), "content":.string(bytes.base64EncodedString()),
                                            "digest":.string(row.sha256)])])])
        }
        _ = try await OperationGateway(registry: registry).importDocuments(setup, device: f.peer, service: f.service)
        let state = await f.service.store.snapshot()
        var choice = TurnSelection(revision: state.contextRevision ?? 0)
        choice.documents = [try #require(state.documents?.first?.id)]
        choice.modelID = f.model.id
        return choice
    }

    @Test func syntheticMaterials() async throws {
        let directory = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__)
        let decoder = JSONDecoder()
        let root = URL(fileURLWithPath: try decoder.decode(String.self, from: Data(contentsOf: directory.appending(path: "root.json"))))
        let cases = try decoder.decode([Row].self, from: Data(contentsOf: directory.appending(path: "input.json")))
        var output = [Sample]()
        for row in cases {
            var sample = Sample(id: row.id)
            let started = Date()
            do {
                let files = try await read(row, url: root.appending(path: row.file), sample: &sample)
                sample.timing["prepareTotal"] = elapsed(started)
                sample.status = "notAccepted"
                let f = try await OperationFixture()
                defer { f.cleanup() }
                let store = f.service.store
                let registry = ComponentRegistry(workspace: f.service.host.directory)
                if row.pixels == true { try await store.update { $0.app.models[0].supportsVision = true } }
                let selection: TurnSelection?
                if row.full == true {
                    let imported = Date()
                    selection = try await install(row, root: root, fixture:f, registry:registry)
                    sample.timing["import"] = elapsed(imported)
                } else { selection = nil }
                let input = NewMessage(text: row.ask, modelID: f.model.id, approveCloud: false,
                    cloudPreferenceRevision: nil, computerObservation: nil, attachments: files.isEmpty ? nil : files,
                    toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
                let acceptance = Date()
                _ = try await ChatProjection.$enabled.withValue(true) {
                    try await f.service.message(in: f.chat.id, input: input, deviceID: row.peer == false ? f.owner : f.peer)
                }
                let claim = try #require(try await store.claimQueuedReply())
                let state = await store.snapshot()
                sample.timing["accept"] = elapsed(acceptance)
                let pin = try #require(state.context.requests[claim.run.id])
                let model = try #require(state.app.models.first)
                let start = Date()
                sample.status = "cannotFit"
                let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
                var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                                    model: model, registry: registry, base: base)
                var plan = try session.plan(.reply, model: model)
                let shared = elapsed(start)
                sample.timing["sharedAssembly"] = shared
                let original = plan
                let offset = output.count
                for window in ["normal", "small"] {
                    let fit = Date()
                    sample.window = window
                    if window == "small" {
                        var small = model
                        small.contextLength = 4096
                        let budget = ContextBudget(model: small, purpose: .reply)
                        while !budget.accommodates(plan.input), try plan.trimOptional() { sample.trims += 1 }
                        if !budget.accommodates(plan.input) {
                            var failed = Sample(id: row.id, window: window, status: "cannotFit")
                            failed.timing = sample.timing
                            let elapsedFit = elapsed(fit)
                            failed.timing["fitValidation"] = elapsedFit
                            failed.timing["assembly"] = shared + elapsedFit
                            failed.coverage = sample.coverage
                            output.append(failed)
                            continue
                        }
                    }
                    try DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry).validate(state)
                    let elapsedFit = elapsed(fit)
                    sample.timing["fitValidation"] = elapsedFit
                    sample.timing["assembly"] = shared + elapsedFit
                    sample.text = try plan.input.reviewableText()
                    sample.evidence = plan.input.attachments.compactMap(\.text)
                    sample.images = plan.input.images.count
                    sample.sources = plan.input.attachments.map(\.name) + plan.trace.sources.map(\.label)
                    sample.omitted = plan.trace.omissions
                    sample.bytes = try plan.input.inputBytes()
                    sample.extraCalls = plan.trace.calls - 1
                    #expect(sample.bytes == plan.trace.estimatedBytes)
                    #expect(sample.evidence == files.compactMap(\.text))
                    #expect(plan.input.images == files.compactMap(\.image))
                    sample.citations = plan.trace.sources.map { $0.id + " " + $0.label }
                    sample.evidence += plan.input.blocks.filter { $0.kind == .reference }.map(\.text)
                    #expect(!sample.text.contains(root.path))
                    sample.status = "dispatchValidated"
                    output.append(sample)
                }
                let gateway = ModelGateway(host:f.service.host, store:store, chatGPT:f.service.chatGPT,
                                           localModels:f.service.localModels, client:ModelClient())
                let dispatch = Date()
                do {
                    _ = try await gateway.invoke(DispatchPolicy(claim:claim,model:model,plan:original,registry:registry))
                } catch ModelExecutionError.invalidConfiguration where !original.input.images.isEmpty {
                    // An image-capable model profile suffices for assembly. The
                    // mock transport must still refuse pixels without real MLX.
                    output[offset].status = "imageTransportUnavailable"
                    continue
                }
                output[offset].timing["fixtureDispatch"] = elapsed(dispatch)
                output[offset].dispatched = true
            } catch {
                if output.last?.id == row.id { throw error }
                print("Synthetic case", row.id, sample.status, type(of:error))
                sample.timing["total"] = elapsed(started)
                sample.text = ""
                output.append(sample)
                if sample.window == "normal" { sample.window = "small"; output.append(sample) }
            }
        }
        try JSONEncoder().encode(output).write(to: directory.appending(path: "samples.json"), options: .withoutOverwriting)
    }
}
