import AidesCore
import Foundation
import Observation

extension ComponentClient {
    func usesTranslation(_ page: ComponentJSON) -> Bool {
        guard page.text("kind") == "view",
              let connector = bindings.first(where:{ $0["id"] == page["connector"] }),
              let package = installations.first(where:{ $0["id"] == page["installation"] }) else { return false }
        return TranslationSession.recognizes(package["connectors"]?[connector.text("entry")])
    }
}

/// A session holds its own inputs, exact grant and host. No page-provided
/// state, operation name, model ID, or follow-up action is evaluated.
@MainActor @Observable
final class TranslationSession {
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let epoch: UUID
    let app: () -> AppState
    let connected: () -> Bool
    var draft = TranslationDraft()
    var result: TranslationResult?
    var listing: ComponentJSON?
    var offset = 0
    var outputName = ""
    var outputFormat = "text"
    var saved: String?
    var message: String?
    private(set) var waiting: ComponentJSON?
    private(set) var busy = false
    private(set) var stopping = false
    private(set) var uncertain = false
    private(set) var saving = false
    private var running: ComponentJSON?
    private enum Resolution { case local(Bool), remote(ComponentJSON) }
    private var review: CheckedContinuation<Resolution,Never>?
    private var closed = false

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         app: @escaping () -> AppState, connected: @escaping () -> Bool) {
        self.client = client
        self.binding = binding
        self.page = page
        self.app = app
        self.connected = connected
        epoch = client.epoch
    }

    static func recognizes(_ connector: ComponentJSON?) -> Bool {
        connector?.items("operations").contains {
            $0["execution"]?.text("adapter") == "host" &&
            $0["execution"]?.text("capability") == "model" &&
            $0["execution"]?["profile"]?.text("id") == "translation"
        } == true
    }

    func label(_ key: String) -> String { page.copy.message("ui.translator." + key) ?? "—" }
    var current: Bool {
        !closed && client.epoch == epoch && connected() && client.areaEnabled &&
            client.bindings.contains(binding) && !client.pagePresentation(binding).needsReview
    }
    var models: [ModelProfile] { TranslationDraft.models(in:app()) }
    var files: [ComponentJSON] {
        listing?.items("items").filter { item in
            item.text("kind") == "external" && item.text("handle").utf8.count == 64 &&
                ["txt","docx","pdf"].contains((item.fieldName as NSString).pathExtension.lowercased())
        } ?? []
    }
    var outFile: String? {
        let name = outputName.trimmed
        let suffix = outputFormat == "docx" ? ".docx" : ".txt"
        let value = name.lowercased().hasSuffix(suffix) ? name : name + suffix
        guard !name.isEmpty, (try? ComponentFilePin.validate(value)) != nil else { return nil }
        return value
    }

    func permits(_ id: String) -> Bool {
        guard let action = page.action(id), action.text("operation") == id,
              let op = client.nativeHostOperation(action,page:binding),
              op.strings("availability") == ["view"], let execution = op["execution"] else { return false }
        let capability = execution.text("capability")
        let verb = execution.text("action")
        let profile = execution["profile"]?.text("id")
        let effects = Set(op.strings("effects"))
        switch id {
        case "translate-text", "translate-file":
            return capability == "model" && verb == "generate" && profile == "translation" &&
                effects == ["execute","outbound"] && (id == "translate-text") == op.strings("resources").isEmpty
        case "inspect-text","inspect-docx","inspect-pdf","prepare-text","prepare-docx":
            return capability == "format" && verb == (id.hasPrefix("prepare-") ? "transform" : "inspect") &&
                profile == id.split(separator:"-").last.map(String.init) && effects == ["read"]
        case "list-files": return capability == "file" && verb == "list" && profile == nil && effects == ["read"]
        case "save-copy": return capability == "file" && verb == "create" && profile == nil && effects == ["create"]
        default: return false
        }
    }

    func browse(_ start: Int) {
        launch {
            self.listing = try await self.list(start)
            self.offset = start
            self.draft.file = nil
            self.clearSegments()
        }
    }

    private func list(_ start: Int) async throws -> ComponentJSON {
        try await call("list-files", .object(["offset":.number(Double(start)),"limit":.number(100)]))
    }

    func clearSegments() {
        draft.segments = []
        draft.selected = []
        result = nil
        saved = nil
    }

    func inspect() {
        guard let file = draft.file, files.contains(file), let handle = file["handle"] else { return }
        let format = draft.format
        let pages = draft.pageNumbers ?? []
        var input = ComponentJSON.object(["handle":handle])
        if format == "pdf" {
            guard !pages.isEmpty else { return }
            input = input.updating("params",.object(["pages":.array(pages.map { .number(Double($0)) })]))
        } else if format == "docx" {
            input = input.updating("params",.object(["structure":.bool(true)]))
        }
        launch {
            self.clearSegments()
            let response = try await self.call("inspect-" + format,input)
            self.draft.segments = try TranslationSegment.inspect(response["result"] ?? .null,format:format,pages:pages)
            if self.draft.segments.isEmpty { self.message = self.page.emptyMessage ?? L10n.text("No results") }
        }
    }

    var operation: String { draft.file == nil ? "translate-text" : "translate-file" }
    var input: ComponentJSON? { draft.input(for:result?.retry ?? draft.selection,models:models) }

    func translate() {
        guard let input else { return }
        let requested = draft.selection
        launch {
            let reply = try await self.call(self.operation,input)
            var next = self.result ?? TranslationResult(units:requested)
            try next.merge(reply,source:self.draft.source,target:self.draft.target)
            self.result = next
            // A retry must not detect a new language from the failed subset.
            self.draft.source = next.detected
        }
    }

    func export() {
        guard let result, result.complete, let name = outFile, permits("save-copy"),
              permits("prepare-" + outputFormat) else { return }
        let params: ComponentJSON = outputFormat == "docx" ? .object(["blocks":.array(result.blocks)]) :
            .object(["text":.string(result.plain)])
        launch {
            self.saved = nil
            let listed = try await self.list(0)
            guard let directory = listed["directory"], directory.stringValue?.utf8.count == 64 else {
                self.message = self.label("output")
                return
            }
            let staged = try await self.call("prepare-" + self.outputFormat,.object(["name":.string(name),"params":params]))
            guard let file = staged["file"], file.text("kind") == "staged", file.fieldName == name,
                  file.text("handle").utf8.count == 64, file.text("digest").utf8.count == 64 else {
                throw ServerError.invalidResponse
            }
            let receipt = try await self.call("save-copy",.object(["name":.string(name),"handle":file,"directory":directory]))
            guard !receipt.text("receipt").isEmpty, receipt.items("items").count == 1,
                  let row = receipt.items("items").first, row["index"]?.intValue == 0,
                  row.text("status") == "ok", row.fieldName == name, row["digest"] == file["digest"] else {
                self.unconfirmed()
                return
            }
            self.saved = name
        }
    }

    func decide(_ response: ComponentJSON, allow: Bool) {
        guard waiting == response else { return }
        waiting = nil
        review?.resume(returning:.local(allow && !stopping && current))
        review = nil
    }

    func pickup(_ response: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard let result = await client.pickup(response, binding: binding, visible: {
            self.current && self.waiting == response && !self.stopping
        }, interval: interval), waiting == response else { return }
        waiting = nil
        review?.resume(returning: .remote(result))
        review = nil
    }

    func cancel() {
        guard busy, !stopping, !saving else { return }
        stopping = true
        if let waiting { decide(waiting,allow:false) }
        if let running {
            // Do not cancel the transport in place of revoking a dispatched task.
            Task {
                do {
                    let response = try await self.client.pageRequest("approve", binding: self.binding,
                        fields: ["approval": running, "cancel": .bool(true), "allow": .bool(false)])
                    guard ["denied","cancelled"].contains(response.text("status")) else { self.unconfirmed(); return }
                } catch { self.unconfirmed() }
            }
        }
    }

    func close() {
        cancel()
        closed = true
        draft = TranslationDraft()
        result = nil
        listing = nil
        outputName = ""
        saved = nil
        message = nil
    }

    private func unconfirmed() {
        guard !closed else { return }
        uncertain = true
        message = L10n.text("Stopped. Check Activity before retrying.")
    }

    private func launch(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, !uncertain, current else { return }
        busy = true
        stopping = false
        message = nil
        Task {
            defer { busy = false; running = nil; saving = false }
            do {
                try await operation()
            } catch {
                guard !closed else { return }
                if !current { close(); return }
                if case let ServerError.response(status,_) = error, [401,403,404].contains(status) {
                    close()
                    await client.refresh(force:true)
                    return
                }
                guard !stopping, !uncertain, message == nil else { return }
                if let running {
                    let status = await client.confirmedStatus(of:running,for:binding)
                    guard current else { close(); return }
                    if status != "failed" && status != "denied" { unconfirmed(); return }
                } else if saving { unconfirmed(); return }
                message = L10n.error(error.localizedDescription)
            }
        }
    }

    private func approve(_ id: ComponentJSON, _ allow: Bool) async throws -> ComponentJSON {
        try await client.pageRequest("approve",binding:binding,fields:["approval":id,"allow":.bool(allow)])
    }

    private func call(_ operation: String, _ input: ComponentJSON) async throws -> ComponentJSON {
        guard current, !stopping, permits(operation) else { throw ComponentPage.Invalid.unsupported }
        let model = operation.hasPrefix("translate-")
        guard !model || self.input == input else { throw ComponentPage.Invalid.missingValue }
        let id = ComponentJSON.string(UUID().uuidString)
        var response = try await client.pageRequest("invoke",binding:binding,fields:[
            "source":.string(operation),"operation":.string(operation),"readOnly":.bool(false),
            "requestID":id,"input":input
        ])
        if model || operation == "save-copy" {
            guard response.text("status") == "waiting", response["approval"] == id,
                  !response.text("summary").isEmpty else { throw ServerError.invalidResponse }
            if !current || stopping {
                _ = try? await approve(id,false)
                throw CancellationError()
            }
            let resolution = await withCheckedContinuation { continuation in
                review = continuation
                waiting = response
            }
            let valid = current && !stopping && permits(operation) && (!model || self.input == input)
            switch resolution {
            case .local(let allow):
                guard allow && valid else {
                    _ = try await approve(id,false)
                    if !stopping { message = L10n.text("Permission denied.") }
                    throw CancellationError()
                }
                if model { running = id } else { saving = true }
                response = try await approve(id,true)
            case .remote(let picked):
                guard valid else { throw CancellationError() }
                if let notice = picked.pickupNotice {
                    uncertain = picked.text("status") == "unknown"
                    message = notice
                    throw CancellationError()
                }
                response = picked
            }
        }
        guard current, !stopping else { throw CancellationError() }
        guard response.text("status") == "ok", let data = response["data"] else {
            if response.text("status") == "denied" { throw ServerError.response(status:403,message:"") }
            if response.text("status") == "unknown" { unconfirmed() }
            throw ServerError.invalidResponse
        }
        if operation == "save-copy", data["receipt"] != id { throw ServerError.invalidResponse }
        return data
    }
}
