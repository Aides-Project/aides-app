import AidesCore
import Foundation

/// ResourceChoice is the only wire representation, including when this Mac
/// is both the user interface and the host. Never serialize picker URLs.
@MainActor
final class ComponentActivationSource: Identifiable {
    let id = UUID()
    let entry: ComponentJSON
    let revision: Int
    let draft: BindingDraft
    let requested: Set<String>
    private let installation: ComponentJSON
    private let workspace: Workspace
    private let connection: Int
    private let epoch: UUID
    private var staged = [ReadyResource]()
    private var serial = UUID()

    init?(workspace: Workspace, client: ComponentClient, item: ComponentJSON, row: ComponentJSON) {
        guard client.supportsFeatureSwitches, let area = client.area, client.project == nil,
              client.isMember(item), client.canUseComponents(for: item), client.installations.contains(item),
              let revision = client.revision, row.text("kind") == "connector",
              let entry = item["manifest"]?.items("connectors").first(where: { $0["id"] == row["entry"] })
        else { return nil }
        self.installation = item
        self.workspace = workspace
        self.connection = workspace.connectionRevision
        self.epoch = client.epoch
        self.entry = entry
        self.revision = revision
        self.requested = Set(row.strings("selected"))
        var value: BindingDraft
        if let id = row["binding"] {
            guard let existing = client.bindings.first(where: { $0["id"] == id }),
                  existing["version"] == row["version"], existing["installation"] == item["id"],
                  existing.activationKey == row.activationKey, existing.items("projects").isEmpty,
                  existing.text("area") == area.uuidString, !existing.flag("eligible"),
                  existing.flag("enabled") || (row.flag("restoring") && !requested.isEmpty) else { return nil }
            value = BindingDraft(existing: existing)
            // Only the host preview of an explicit operation selection may
            // resume a disabled source. Tickets are acquired in the editor.
            if row.flag("restoring") { value.value = value.value.updating("enabled", .bool(true)) }
        } else {
            value = BindingDraft(area: area, installation: item.fieldID, kind: "connector", entry: entry)
        }
        value.value = value.value.updating("operations", .array(requested.sorted().map(ComponentJSON.string)))
        draft = value
    }

    func cancel() {
        serial = UUID()
        for choice in staged { workspace.discardResource(choice) }
        staged.removeAll()
    }

    func current(_ client: ComponentClient) -> Bool {
        client.supportsFeatureSwitches && connection == workspace.connectionRevision &&
            epoch == client.epoch && revision == client.revision && client.installations.contains(installation) &&
            client.isMember(installation) && client.canUseComponents(for: installation)
    }

    static func selection(_ value: ComponentJSON, in intent: ComponentJSON) throws -> ComponentJSON {
        let allowed = Set(["kind","entry","installation","area","id","version","enabled","projects","eligible",
                           "expires","operations","resources","connection","githubRepository","directoryToken",
                           "fileTokens","revokeFiles","revokeDirectory","appleTicket","appleCloud"])
        guard let fields = value.objectValue, value.text("kind") == "connector", !value.text("entry").isEmpty,
              value.flag("enabled"), !value.flag("eligible"), !value.flag("appleCloud"),
              value.items("projects").isEmpty, !value.strings("operations").isEmpty else {
            throw ComponentActivationError.selection
        }
        let source = ComponentJSON.object(fields.filter { allowed.contains($0.key) })
        let key = value.text("entry")
        let choices = (intent["operations"] ?? .object([:])).updating(key, source["operations"])
        return intent.updating("operations", choices).updating("sources", .object([key: source]))
    }

    private func local(_ url: URL, scope: ResourceScope, nonce: UUID) async throws -> ReadyResource {
        guard workspace.isLocalMode, let session = ChatSession(workspace), session.device == scope.target,
              serial == nonce, connection == workspace.connectionRevision else { throw ComponentActivationError.changed }
        let response = try await workspace.resourceChoice(scope.request("start"), session: session, target: scope.target)
        let id = try scope.check(response, requester: scope.target)
        do {
            guard let prompt = ResourcePrompt(response, host: scope.target) else { throw ComponentActivationError.access }
            let root = try await workspace.componentHandoff().appending(path: "Context")
            guard serial == nonce, session == ChatSession(workspace), connection == workspace.connectionRevision else {
                throw ComponentActivationError.changed
            }
            let token = UUID()
            let stagedURL = try prompt.stage(url, ticket: token, root: root)
            defer { try? FileManager.default.removeItem(at: stagedURL) }
            let request = ComponentJSON.object(["op": .string("select"), "id": .string(id.uuidString),
                                                "ticket": .string(token.uuidString)])
            let reply = try await workspace.resourceChoice(request, session: session, target: scope.target)
            guard serial == nonce, connection == workspace.connectionRevision else { throw ComponentActivationError.changed }
            let choice = try ReadyResource(reply, scope: scope, requester: scope.target, expected: id)
            staged.append(choice)
            return choice
        } catch {
            workspace.cancelResource(id: id, target: scope.target, session: session)
            throw error
        }
    }

    private func attach(_ value: ComponentJSON, files: ComponentFileChoices, directory: URL?) async throws -> ComponentJSON {
        let nonce = serial
        var selected = value
        if let directory {
            guard let host = workspace.files.board.host else { throw ComponentActivationError.access }
            let ticket = try await local(directory, scope: ResourceScope(target: host, binding: value), nonce: nonce)
            selected = selected.updating("directoryToken", .string(ticket.id.uuidString))
        }
        if files.changed {
            var choices = files
            for (role, pin) in files.pins {
                guard let host = workspace.files.board.host, files.remote[role] == nil else { throw ComponentActivationError.access }
                let scope = ResourceScope(target: host, binding: value, purpose: role, folder: pin.name == nil,
                                          actions: role == "output" ? ["create"] : files.actions,
                                          metric: role == "source" ? files.metric : nil)
                let url = pin.name.map { pin.root.appending(path: $0) } ?? pin.root
                try pin.withParent { _ in }
                let ticket = try await local(url, scope: scope, nonce: nonce)
                try pin.withParent { _ in }
                choices.pins[role] = nil
                choices.accept(ticket)
            }
            selected = try choices.applyRemote(to: selected, host: workspace.files.board.host, device: workspace.deviceID)
            selected = selected.updating("revokeFiles", .array(choices.removed.sorted().map(ComponentJSON.string)))
        }
        return selected
    }

    func editor(client: ComponentClient, item: ComponentJSON, target: ComponentSetupTarget, intent: ComponentJSON,
                pending: [ComponentJSON]?, confirm: @escaping @MainActor (ComponentActivationReview) async throws -> Void) -> ComponentSourceReview {
        ComponentSourceReview(requested: requested, preview: { [self] value, files, directory in
            cancel()
            let nonce = serial
            do {
                guard current(client), target.valid(in: workspace), client.isMember(item) else { throw ComponentActivationError.changed }
                let selected = try await attach(value, files: files, directory: directory)
                guard current(client), nonce == serial else { throw ComponentActivationError.changed }
                let proposal = try Self.selection(selected, in: intent)
                let review = try await ComponentActivationReview.preview(client, target: target, intent: proposal)
                let rows = review.plan.items("entries")
                guard nonce == serial, ComponentFeatureChoices.unresolved(rows, intent: proposal).isEmpty,
                      let row = rows.first(where: { $0.activationKey == selected.activationKey }),
                      row.text("status") == "ready", Set(row.strings("operations")) == Set(selected.strings("operations"))
                else { throw ComponentActivationError.selection }
                let summary = ComponentActivationCopy.confirmation(rows, item: item, workspace: workspace, client: client,
                                                                   source: selected, pending: pending)
                return ComponentConfirmation(title: ccText("Enable selected access?", "启用所选权限？"),
                    summary: summary, button: ccText("Enable", "启用")) { [self] in
                    guard nonce == serial, current(client), target.valid(in: workspace), review.supported(by: client) else { throw ComponentActivationError.changed }
                    try await confirm(review)
                }
            } catch {
                cancel()
                if let failure = error as? ComponentActivationError { throw failure }
                throw ComponentActivationError.selection
            }
        }, cancel: { [self] in cancel() })
    }
}
