import AidesCore
import Foundation
import Observation

extension ComponentClient {
    /// Never forward selected material to an older server which cannot
    /// revalidate the originating page during a decision on another device.
    func selectionFields(_ source:ComponentJSON?, _ input:Payload) throws -> Payload {
        guard let source else { return input }
        guard selectionMayRetain(from:source), let connector = selectionConnector(for:source),
              let package = installations.first(where:{ $0.fieldID == source.text("installation") }),
              let workspace = catalog?["workspaceID"], let generation = package["generation"],
              let version = connector["version"], let pageVersion = source["version"]
        else { throw ComponentPage.Invalid.upgrade }
        var fields = input
        fields["selectionSource"] = .object(["workspace":workspace,"generation":generation,
            "page":.string(source.fieldID),"version":pageVersion,
            "connector":.string(connector.fieldID),"connectorVersion":version])
        return fields
    }
}

/// A one-shot lease for a specific page. The host is asked for both pages
/// again before disclosure. Only target actions go through invoke / approve.
@MainActor
struct SelectionHandoff {
    let client: ComponentClient
    let source: ComponentJSON?
    let target: SelectionTarget
    private let epoch: UUID
    private let sourceProof: ComponentJSON?
    private let connected: @MainActor () -> Bool

    init(client: ComponentClient, source: ComponentJSON?, target: SelectionTarget,
         connected: @escaping @MainActor () -> Bool) {
        self.client = client
        self.source = source
        self.target = target
        self.epoch = client.epoch
        self.sourceProof = try? client.selectionFields(source, [:])["selectionSource"]
        self.connected = connected
    }

    var current: Bool {
        guard connected(), epoch == client.epoch, client.selectionTargets(target.destination).contains(target)
        else { return false }
        guard let source else { return true }
        guard let sourceProof, (try? client.selectionFields(source, [:])["selectionSource"]) == sourceProof
        else { return false }
        return target.destination != .notes || client.selectionCanSaveNote(from: source)
    }

    func check() async throws {
        guard current else { throw CancellationError() }
        if let source {
            _ = try await client.pageRequest("page",binding:source)
            guard current else { throw CancellationError() }
        }
        let response = try await client.pageRequest("page",binding:target.page)
        guard current, let page = response["page"] else { throw CancellationError() }
        let action: String
        let operation: String
        switch target.destination {
        case .notes:
            guard page.items("actions").contains(where: {
                $0.fieldID == "create" && $0.text("operation") == "create" && $0["input"] == ComponentNoteAction.create.template
            }) else { throw ComponentPage.Invalid.upgrade }
            return
        case .dictionary: (action,operation) = ("lookup","lookup")
        case .flashcards: (action,operation) = ("selection-save","save")
        case .translator: return // ComponentTranslationPanel validates the complete page and available engines.
        }
        guard page.items("actions").contains(where:{ $0.fieldID == action && $0.text("operation") == operation })
        else { throw ComponentPage.Invalid.upgrade }
    }

    func lookUp(_ excerpt: SelectionExcerpt) async throws -> (AppleDictionaryResult, Bool) {
        guard target.destination == .dictionary, excerpt.canLookUp else { throw ServerError.invalidResponse }
        try await check()
        let response = try await client.pageRequest("invoke",binding:target.page,fields:client.selectionFields(source,[
            "source":.string("lookup"),"operation":.string("lookup"),"readOnly":.bool(false),
            "requestID":.string(UUID().uuidString),"input":.object(["text":.string(excerpt.text)])
        ]))
        guard current else { throw CancellationError() }
        if let message = response.appleGatewayNotice { throw StorageError(message) }
        guard response.text("status") == "ok", let data = response["data"], data.text("source") == "system",
              data.text("term") == excerpt.text.trimmed, let definition = data["definition"]?.stringValue,
              data["found"]?.boolValue == !definition.isEmpty, definition.utf16.count <= 8192
        else { throw ServerError.invalidResponse }
        return (AppleDictionaryResult(term:data.text("term"),definition:definition), data.flag("truncated"))
    }
}

@MainActor @Observable
final class SelectionCardReview {
    let handoff: SelectionHandoff
    private(set) var pending: ComponentJSON?
    private(set) var message: String?
    private(set) var started = false
    private(set) var busy = false
    private let request = ComponentJSON.string(UUID().uuidString)
    private var unknown: String { L10n.text("Stopped. Check the result before retrying.") }

    init(_ handoff: SelectionHandoff) { self.handoff = handoff }

    func submit(_ card: SelectionCard) async {
        guard !started, handoff.current, handoff.target.destination == .flashcards,
              let version = handoff.target.revision, let input = card.input(revision:version) else { return }
        started = true
        busy = true
        defer { busy = false }
        do {
            try await handoff.check()
            let fields = try handoff.client.selectionFields(handoff.source,[
                "source":.string("selection-save"),"operation":.string("save"),"readOnly":.bool(false),
                "requestID":request,"input":input
            ])
            let review = try await handoff.client.pageRequest("invoke",binding:handoff.target.page,fields:fields)
            guard handoff.current, review.text("status") == "waiting", review["approval"] == request,
                  !review.text("summary").isEmpty else {
                message = review.text("status") == "denied" ? L10n.text("Permission denied.") : unknown
                return
            }
            pending = review
        } catch {
            if case ServerError.response(409,_) = error { message = L10n.text("Reload before saving.") }
            else { message = unknown }
        }
    }

    func decide(_ review: ComponentJSON, allow: Bool) async {
        guard pending == review, !busy, handoff.current else { return }
        pending = nil
        busy = true
        defer { busy = false }
        do {
            if allow { try await handoff.check() }
            let reply = try await handoff.client.pageRequest("approve",binding:handoff.target.page,
                fields:["approval":request,"allow":.bool(allow)])
            complete(reply)
        } catch { message = unknown }
    }

    func pickup(_ review: ComponentJSON) async {
        guard pending == review, let result = await handoff.client.pickup(review,binding:handoff.target.page,
            visible:{ self.pending == review && self.handoff.current }), pending == review else { return }
        pending = nil
        complete(result)
    }

    private func complete(_ reply: ComponentJSON) {
        guard handoff.current else { return }
        if reply.text("status") == "ok", reply["data"]?["changed"]?.intValue == 1,
           let revision = reply["data"]?["revision"]?.intValue, revision > 0,
           revision - 1 == handoff.target.revision {
            message = L10n.text("Flashcard added.")
        } else { message = reply.pickupNotice ?? unknown }
    }
}
