import AidesCore
import Foundation

/// Display-only identity of an ordinary service form. The host checks the private
/// page and connector generations against the receipt on both denial and pickup.
/// The client also pins the lease under which the page and its rows were read.
struct ComponentServiceDraft: Equatable {
    private let epoch: UUID
    private let workspace: ComponentJSON
    private let project: UUID?
    private let binding, connector, account, content, generation, purposes: ComponentJSON
    private let started: Date

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, started: Date = .now) {
        guard binding.text("kind") == "view", binding.flag("enabled"), page.editor == nil,
              client.bindings.contains(binding), !client.pagePresentation(binding).needsReview,
              let workspace = client.catalog?["workspaceID"], workspace != .null,
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = client.connections.first(where: { $0["id"] == source["connection"] }),
              account["serviceOperations"]?.arrayValue != nil,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              !item.flag("invalid"), !item.flag("incompatible"),
              let generation = item["generation"], generation != .null,
              let purposes = item["connectors"]?[source.text("entry")]?["purposeUses"] else { return nil }
        self.epoch = client.epoch
        self.workspace = workspace
        self.project = client.chatProject
        self.binding = binding
        self.connector = source
        self.account = account
        self.content = page.content
        self.generation = generation
        self.purposes = purposes
        self.started = started
    }

    // A service display grant is bounded by DataPurposePolicy, the two
    // binding expirations and the account. Never restart its clock on refusal.
    @MainActor
    func deadline(in client: ComponentClient) -> Date {
        var expiry = started.addingTimeInterval(86_400)
        for value in [binding["expires"], connector["expires"]] {
            if let seconds = value?.intValue { expiry = min(expiry, Date(timeIntervalSince1970:Double(seconds))) }
        }
        if let seconds = client.accountExpiry(for:connector) {
            expiry = min(expiry, Date(timeIntervalSince1970:Double(seconds)))
        }
        return expiry
    }

    @MainActor
    func current(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
                 online: Bool, now: Date = .now) -> Bool {
        guard online, started <= now, now < deadline(in:client),
              self == Self(client,binding:binding,page:page,started:started),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display")
        else { return false }
        if let rules = connector["resourcePurposes"], rules != .null {
            let roots = binding["configuration"]?["resource"]?.stringValue.map { [$0] } ?? connector.strings("resources")
            guard roots.allSatisfy({ rules.strings($0).contains("display") }) else { return false }
        }
        return true
    }

    @MainActor
    private func permits(_ reference: ComponentJSON, client: ComponentClient, read: Bool) -> Bool {
        let name = reference.text("operation")
        guard account.strings("serviceOperations").contains(name), purposes.strings(name).contains("display"),
              let operation = client.nativeHostOperation(reference,page:binding),
              operation.strings("availability").contains("view"),
              let execution = operation["execution"], execution.text("capability") == "service",
              HostCapability.isEcosystemProfile(execution["profile"]?.fieldID)
        else { return false }
        return !read || execution.text("action") == "read"
    }

    /// A row editor depends on its current list. Keep only independently
    /// authorized reads, never a file listing, offer, action result or ticket.
    @MainActor
    func rejecting(_ response: ComponentJSON, client: ComponentClient, binding: ComponentJSON,
                   page: ComponentPage, online: Bool, form: inout ComponentActionForm,
                   data: inout [String:ComponentJSON], now: Date = .now) -> Bool {
        guard response == .object(["status":.string("denied")]),
              current(client,binding:binding,page:page,online:online,now:now),
              let id = form.actionID, let action = page.action(id), form.fields == form.submittedFields,
              permits(action,client:client,read:false)
        else {
            form = ComponentActionForm()
            data = [:]
            return false
        }
        data = data.filter { key, value in
            guard let source = page.sources.first(where: { $0.fieldID == key }),
                  permits(source,client:client,read:true) else { return false }
            return Self.displayOnly(value,now:now)
        }
        form.discardSubmission(on:page,binding:binding)
        return true
    }

    private static func displayOnly(_ value: ComponentJSON, now: Date) -> Bool {
        if let values = value.arrayValue { return values.allSatisfy { displayOnly($0,now:now) } }
        guard let fields = value.objectValue else { return true }
        for (key, child) in fields {
            switch key.lowercased() {
            case "handle","digest","token","ticket","approval","receipt","directory","transfer","preview",
                 "contentpreview","recordoffers","servicelink","access_token","refresh_token": return false
            case "expires","expiresat":
                let deadline = child.intValue.map { Date(timeIntervalSince1970:Double($0)) } ??
                    child.stringValue.flatMap { ISO8601DateFormatter().date(from:$0) }
                guard let deadline, deadline > now else { return false }
            default:
                if !displayOnly(child,now:now) { return false }
            }
        }
        return true
    }
}
