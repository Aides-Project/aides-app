import AidesCore
import Foundation
import Observation

/// A visible card can ask its workspace host for the in-memory aggregate
/// once. No MCP, OAuth, provider fallback, timer refresh or delegated action.
@MainActor @Observable
final class HubSpotTileSession {
    private var receipt: HubSpotTileReceipt?
    private var grant: HubSpotTileAccess?
    private var request = UUID()
    private(set) var failure: String?
    private(set) var busy = false

    var deadline: Date? { receipt?.deadline }

    func current(_ access: HubSpotTileAccess?, now: Date = .now) -> HubSpotTileReceipt? {
        guard access == grant, let receipt, receipt.current(at:now) else { return nil }
        return receipt
    }

    func clear() {
        request = UUID()
        receipt = nil
        grant = nil
        failure = nil
        busy = false
    }

    func expire(at deadline: Date) {
        if self.deadline == deadline { clear() }
    }

    func load(_ client: ComponentClient, widget: ComponentJSON, access: () -> HubSpotTileAccess?) async {
        guard !Task.isCancelled else { return }
        clear()
        guard let scope = access(), scope.lease.matches(client,widget:widget) else { return }
        let id = request
        let expiry = min(scope.expires,scope.lease.deadline(started:.now))
        busy = true
        defer { if id == request { busy = false } }
        func valid() -> Bool { !Task.isCancelled && id == request && access() == scope && Date.now < expiry }
        do {
            let loaded = try await client.pageRequest("page",binding:widget)
            guard valid() else { return }
            let item = client.installations.first { $0["id"] == widget["installation"] }
            let page = try ComponentPage(loaded["page"] ?? .null, assets:loaded["assets"]?.objectValue ?? [:],
                                         tables:item?["locales"]?.objectValue ?? [:], preferences:client.componentPreferences)
            guard page.content["presentationVersion"] == .number(4), page.content.text("target") == "hubspot", page.editor == nil, page.content["refresh"] == nil,
                  page.content["state"] == nil, page.content.items("actions").isEmpty, page.sources.count == 1,
                  let source = page.sources.first, source.fieldID == "due", source.text("operation") == "due",
                  source["input"] == .object(["resource":.string("$state.resource")]) else {
                throw ComponentPage.Invalid.unsupported
            }
            let output = try await client.pageRequest("invoke",binding:widget,fields:[
                "operation":.string("due"),"source":.string("due"),"readOnly":.bool(true),
                "requestID":.string(id.uuidString),"input":.object(["resource":.string(scope.portal)])
            ])
            guard valid() else { return }
            guard output.text("status") == "ok", let data = output["data"],
                  let value = HubSpotTileReceipt(data,portal:scope.portal,accessDeadline:expiry) else {
                throw ExternalServiceState.notice(output) ?? .unavailable
            }
            grant = scope
            receipt = value
        } catch {
            guard valid(), !(error is CancellationError) else { return }
            failure = ExternalServiceState.operationError(error)
        }
    }
}
