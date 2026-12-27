import AidesCore
import Foundation
import Observation

/// Only account-backed service widgets use this path. A public query, local
/// dataset or older host capability keeps its own offline and refresh rules.
enum ServiceWidgetKind { case botStatus, service }

extension ComponentClient {
    func serviceWidgetKind(_ binding: ComponentJSON) -> ServiceWidgetKind? {
        guard binding.text("kind") == "widget", healthTilePackage(binding) == nil else { return nil }
        // Claim a bot card even with missing or malformed grants. It must
        // never fall through to an ordinary service read or a form.
        if isBotWidget(binding) { return .botStatus }
        guard let id = binding["connector"],
              let source = bindings.first(where: { $0["id"] == id }),
              let package = installations.first(where: { $0["id"] == binding["installation"] }),
              let definition = package["connectors"]?[source.text("entry")] else { return nil }
        return definition.items("operations").contains { op in
            guard op["connection"] != nil, op.strings("availability").contains("widget"),
                  let execution = op["execution"], execution.text("capability") == "service" else { return false }
            return HostCapability.isEcosystemProfile(execution["profile"]?.fieldID)
        } ? .service : nil
    }
}

/// An identity for a visible read, not a credential. Host-only account
/// generations stay on the server. Rotation invalidates the catalog epoch.
struct ServiceWidgetLease: Equatable {
    let kind: ServiceWidgetKind
    private let epoch: UUID
    private let connection: Int
    private let device: UUID
    private let workspace, installationGeneration, binding, connector, account, definition: ComponentJSON
    private let expires: Date?

    enum Blocker: Error, Equatable {
        case hidden, offline, device, verification, area, paused, expired, denied
        case account(ExternalServiceState)

        var message: String {
            switch self {
            case .hidden: ""
            case .offline: ExternalServiceState.offline.message
            case .device: ccText("This Mac is not ready. Check Devices in Settings.", "这台 Mac 尚未就绪，请在设置中检查设备。")
            case .verification: ccText("Could not verify access. Review this widget in Area Settings.",
                                       "无法核实访问权限，请在领域设置中检查此小组件。")
            case .area: ccText("Components are paused in this Area.", "此领域的组件已暂停。")
            case .paused: ccText("Resume this component in Area Settings.", "请在领域设置中恢复此组件。")
            case .expired: ccText("Widget access expired. Review the source in Area Settings.",
                                  "小组件访问授权已到期，请在领域设置中检查来源。")
            case .denied: ccText("This source does not allow display. Review permissions in Area Settings.",
                                 "此来源未允许展示，请在领域设置中检查权限。")
            case .account(let issue): issue.message
            }
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, online: Bool, active: Bool, visible: Bool,
          device: UUID?, connection: Int, now: Date = .now) {
        guard let lease = try? Self(validating:client,binding:binding,online:online,active:active,visible:visible,
                                    device:device,connection:connection,now:now) else { return nil }
        self = lease
    }

    @MainActor
    init(validating client: ComponentClient, binding: ComponentJSON, online: Bool, active: Bool, visible: Bool,
         device: UUID?, connection: Int, now: Date = .now) throws(Blocker) {
        guard active, visible else { throw .hidden }
        guard online else { throw .offline }
        guard let device else { throw .device }
        guard client.areaEnabled else { throw .area }
        guard client.project == nil, client.chatProject == nil, let kind = client.serviceWidgetKind(binding),
              let workspace = client.catalog?["workspaceID"], workspace.stringValue?.isEmpty == false,
              let package = client.members.first(where: { $0["id"] == binding["installation"] }), package.canJoinArea,
              let generation = package["generation"], generation.stringValue?.isEmpty == false,
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              source["installation"] == binding["installation"], source["area"] == binding["area"],
              source["version"] == binding["connectorVersion"],
              let id = source["connection"]?.stringValue,
              let access = client.catalog?["accountAccess"]?[id],
              AccountConnectionStatus(rawValue:access.text("status")) != nil else { throw .verification }
        guard !client.isPaused(package) else { throw .paused }
        switch client.accountStatus(id) {
        case .paused: throw .account(.paused)
        case .disconnected: throw .account(.disconnected)
        case .reauthorizationRequired:
            switch client.credentialIssue(id) {
            case .expired: throw .account(.expired)
            case .notConfigured: throw .account(.notConfigured)
            case .credentialUnavailable: throw .account(.credentialUnavailable)
            case nil: throw .account(.signInRequired)
            }
        case .active: break
        }
        guard let current = try? client.visibleWidget(matching:binding),
              let account = client.connections.first(where: { $0.fieldID == id }),
              account["serviceOperations"]?.arrayValue != nil,
              let definition = package["connectors"]?[source.text("entry")],
              definition["purposeUses"]?.objectValue != nil else { throw .verification }
        guard source["dataPurposes"] == nil || source.strings("dataPurposes").contains("display")
        else { throw .denied }
        guard kind != .botStatus || client.canShowBotWidget(binding,online:online,visible:visible)
        else { throw .verification }
        var dates = [Date]()
        for value in [current["expires"], source["expires"], access["expiresAt"]] {
            guard let value else { continue }
            guard let seconds = value.intValue else { throw .verification }
            dates.append(Date(timeIntervalSince1970:Double(seconds)))
        }
        expires = dates.min()
        guard expires.map({ $0 > now }) != false else { throw .expired }
        self.kind = kind
        epoch = client.epoch
        self.device = device
        self.connection = connection
        self.workspace = workspace
        installationGeneration = generation
        // Resizing or reordering alone must not trigger a second provider read.
        self.binding = current.updating("widgetLayout",nil)
        connector = source
        self.account = account
        self.definition = definition
    }

    @MainActor
    func matches(_ client: ComponentClient, widget: ComponentJSON) -> Bool {
        epoch == client.epoch && widget.updating("widgetLayout",nil) == binding
    }

    var blogger: Bool { connector.text("entry") == "blogger" }

    func deadline(started: Date) -> Date {
        min(expires ?? .distantFuture, started.addingTimeInterval(86_400))
    }

    func permits(_ name: String, input: ComponentJSON) -> Bool {
        guard connector.strings("operations").contains(name), account.strings("serviceOperations").contains(name),
              definition["purposeUses"]?.strings(name).contains("display") == true,
              let op = definition.items("operations").first(where: { $0.fieldID == name }),
              op["connection"] == connector["entry"], op.strings("availability").contains("widget"),
              Set(op.strings("effects")) == ["read","outbound"],
              let execution = op["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1, execution.text("capability") == "service",
              execution.text("action") == "read", let profile = execution["profile"]?.fieldID,
              HostCapability.isEcosystemProfile(profile),
              profile == connector.text("entry") || profile == "oauth.v2." + connector.text("entry")
        else { return false }
        var roots = connector.strings("resources")
        if let resource = input["resource"]?.stringValue {
            guard roots.contains(where: { $0.utf8.elementsEqual(resource.utf8) }) else { return false }
            roots = [resource]
        } else if input["resource"] != nil || (!op.items("resources").isEmpty && roots.isEmpty) { return false }
        guard let rules = connector["resourcePurposes"] else { return true }
        return !roots.isEmpty && roots.allSatisfy { root in
            rules.objectValue?.first(where: { $0.key.utf8.elementsEqual(root.utf8) })?.value.arrayValue?
                .contains(.string("display")) == true
        }
    }
}

/// One in-memory projection per mounted card. A canceled read can finish after
/// a replacement read (including A → B → A), so compare a per-read ID too.
@MainActor @Observable
final class ServiceWidgetSession {
    struct Snapshot {
        let page: ComponentPage
        let fields: ComponentJSON
        let data: [String:ComponentJSON]
        let failures: [String]
    }

    private(set) var snapshot: Snapshot?
    private(set) var failure: String?
    private(set) var busy = false
    private(set) var deadline: Date?
    private var lease: ServiceWidgetLease?
    private var bloggerAccessDeadline: Date?
    private var read = UUID()

    func clear() {
        read = UUID()
        lease = nil
        bloggerAccessDeadline = nil
        deadline = nil
        snapshot = nil
        failure = nil
        busy = false
    }

    func current(_ scope: ServiceWidgetLease?, now: Date = .now) -> Bool {
        guard let deadline, let lease else { return false }
        return now < deadline && scope == lease
    }

    func expire(at date: Date) {
        guard date == deadline else { return }
        // Keep the separately authorized navigation target, never the expired
        // sample. Losing the widget lease itself still clears the entire card.
        if let access = bloggerAccessDeadline, access > date, access > .now, let page = snapshot?.page {
            snapshot = missingQueue(page)
            deadline = access
            bloggerAccessDeadline = nil
            return
        }
        clear()
        failure = L10n.text("Access expired. Reload the page.")
    }

    private func missingQueue(_ page: ComponentPage) -> Snapshot {
        Snapshot(page: page, fields: .object([:]), data: [:],
                 failures: [page.errorMessage ?? L10n.text("Access expired. Reload the page.")])
    }

    func load(_ client: ComponentClient, binding: ComponentJSON,
              validate: (ComponentPage) throws -> Void = { _ in },
              acceptsRateLimit: (ComponentJSON) -> Bool = { _ in false },
              scope: () -> ServiceWidgetLease?) async {
        guard !Task.isCancelled else { return }
        clear()
        guard let grant = scope(), grant.matches(client,widget:binding) else { return }
        let id = read
        lease = grant
        deadline = grant.deadline(started:.now)
        busy = true
        defer { if read == id { busy = false } }
        func check() throws {
            guard !Task.isCancelled, read == id, current(scope()) else { throw CancellationError() }
        }
        do {
            let result = try await client.pageRequest("page",binding:binding)
            try check()
            let package = client.installations.first { $0["id"] == binding["installation"] }
            let page = try ComponentPage(result["page"] ?? .null, assets:result["assets"]?.objectValue ?? [:],
                                         tables:package?["locales"]?.objectValue ?? [:], preferences:client.componentPreferences)
            guard page.editor == nil, page.content.items("actions").isEmpty else { throw ComponentPage.Invalid.unsupported }
            // A dedicated card may narrow the package contract before any provider call.
            try validate(page)
            var fields = page.content["state"] ?? .object([:])
            for (key,value) in binding["configuration"]?.objectValue ?? [:] { fields = fields.updating(key,value) }
            var revoked = false
            var refusal: ExternalServiceState?
            var displayDenied = false
            func invoke(_ source: ComponentJSON) async throws -> ComponentJSON {
                try check()
                let input = try ComponentPage.parameters(source,state:fields,row:.null)
                guard !revoked else { throw ServerError.response(status:403,message:"") }
                guard grant.permits(source.text("operation"),input:input) else {
                    displayDenied = true
                    throw ServerError.response(status:403,message:"")
                }
                let response = try await client.pageRequest("invoke",binding:binding,fields:[
                    "operation":source["operation"] ?? .null, "input":input, "source":.string(source.fieldID),
                    "requestID":.string(UUID().uuidString), "readOnly":.bool(true)
                ])
                try check()
                return response
            }
            if grant.blogger {
                guard page.content["refresh"] == nil, page.content["target"] == .string("blogger"),
                      page.sources.count == 1, let source = page.sources.first,
                      source.fieldID == "queue", source["operation"] == .string("queue"),
                      source["input"] == .object(["resource": .string("$state.resource")]),
                      let blog = fields["resource"]?.stringValue, blog.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil
                else { throw ComponentPage.Invalid.unsupported }
                let response = try? await invoke(source)
                try check()
                guard let response, let access = deadline, response["status"] == .string("ok"),
                      let stamp = response["displayUntil"]?.intValue, let data = response["data"],
                      data.objectValue?.count == 6, data["resource"] == .string(blog),
                      data["source"] == .string("blogger"), ["partial","ok"].contains(data.text("status")),
                      let drafts = data["drafts"]?.intValue, (0...200).contains(drafts),
                      let scheduled = data["scheduled"]?.intValue, (0...200).contains(scheduled),
                      let time = try? Date(data.text("asOf"), strategy: .iso8601),
                      time.ISO8601Format() == data.text("asOf"), time <= .now,
                      Date(timeIntervalSince1970: Double(stamp)) > .now else {
                    snapshot = missingQueue(page)
                    return
                }
                // Reopening or reloading the Widget must never renew a manual sample.
                let until = min(access, time.addingTimeInterval(300), Date(timeIntervalSince1970: Double(stamp)))
                guard until > .now else { snapshot = missingQueue(page); return }
                bloggerAccessDeadline = access
                deadline = until
                snapshot = Snapshot(page: page, fields: fields, data: ["queue": data], failures: [])
                return
            }
            if grant.kind == .botStatus {
                guard page.content["refresh"] == nil,
                      let source = BotWidgetFormat.source(page,profile:binding.text("entry")) else {
                    throw ComponentPage.Invalid.unsupported
                }
                let response = try await invoke(source)
                try check()
                guard response.text("status") != "denied" else { throw ExternalServiceState.insufficientPermissions }
                guard response.text("status") == "ok", let raw = response["data"],
                      let status = BotWidgetFormat.projection(raw,copy:page.copy) else {
                    throw ServerError.invalidResponse
                }
                snapshot = Snapshot(page:page,fields:.object([:]),data:["status":status],failures:[])
                return
            }
            let batch = try await PageReadBatch.load(page,fields:fields,accountBound:true,invoke:invoke,accept:{ response in
                let envelope = ExternalServiceState.notice(response)
                let content = response["data"].flatMap(ExternalServiceState.notice)
                if let issue = [envelope,content].compactMap({ $0 }).first(where: {
                    [.signInRequired,.insufficientPermissions,.expired,.disconnected,.credentialUnavailable,.paused].contains($0)
                }) {
                    refusal = refusal ?? issue
                    throw ServerError.response(status:403,message:"")
                }
                guard ["ok","success","empty"].contains(response.text("status")) else {
                    throw envelope ?? .unavailable
                }
                if let content, content != .partial {
                    // A dedicated card can validate a scoped, row-free backoff
                    // receipt. Generic widgets must never render failure data.
                    guard content == .rateLimited, response.text("status") != "empty",
                          let data = response["data"], data["items"] == .array([]),
                          acceptsRateLimit(data) else { throw content }
                }
                guard response.text("status") == "empty" || (response["data"] ?? .null) != .null
                else { throw ExternalServiceState.unavailable }
                return true
            },purge:{ _ in revoked = true })
            try check()
            if let refusal { throw refusal }
            if displayDenied { throw ServiceWidgetLease.Blocker.denied }
            guard !revoked else { throw ExternalServiceState.insufficientPermissions }
            snapshot = Snapshot(page:page,fields:fields,data:batch.data,failures:batch.failures)
        } catch {
            guard read == id else { return }
            if Task.isCancelled || error is CancellationError || !current(scope()) { clear(); return }
            failure = (error as? ServiceWidgetLease.Blocker)?.message ?? ExternalServiceState.operationError(error)
        }
    }
}
