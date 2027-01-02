import AidesCore
import Foundation
import Observation

/// Re-evaluate the live account and operation ceilings independently. A
/// discovery-only grant is useful even when there are no approved resources.
struct AnalyticsNativeAccess: Equatable {
    let source: AnalyticsNativeSource
    let accountLabel, accountID: String
    let allowed: Set<String>
    let resources: [String]
    let lease: ComponentServiceDraft

    @MainActor init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, started: Date) {
        let name = binding.text("entry")
        guard let source = AnalyticsNativeSource(rawValue:name),
              client.areaEnabled, binding.text("area") == client.area?.uuidString, client.pages("view").contains(binding),
              let lease = ComponentServiceDraft(client,binding:binding,page:page,started:started),
              started <= Date.now, Date.now < lease.deadline(in:client),
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] }),
              item["manifest"]?.fieldID == "website-analytics",
              item["manifest"]?.items("views").first(where:{ $0.fieldID == name })?.strings("requires") == ["connector:"+name],
              let definition = item["connectors"]?[name],
              let selection = ServiceResourceSelection(connector:definition,entry:name,installation:item.fieldID),
              selection.profile == name, selection.origin == source.origin,
              let connector = client.bindings.first(where:{ $0["id"] == binding["connector"] }),
              connector.flag("enabled"), connector.text("entry") == name, connector["area"] == binding["area"],
              connector["installation"] == item["id"], connector["version"] == binding["connectorVersion"],
              let account = client.connections.first(where:{ $0["id"] == connector["connection"] }),
              client.accountStatus(account.fieldID) == .active, selection.accepts(account),
              let policy = ComponentDataPurposeSelection(connector:definition,draft:connector),
              policy.selected.contains(.display) else { return nil }
        self.lease = lease
        self.source = source
        accountID = account.fieldID
        accountLabel = client.reportAccount(account)
        resources = policy.resources.filter { id in
            guard selection.validID(id), policy.choices(for:id).contains(.display),
                  connector.strings("resources").contains(where:{ $0.utf8.elementsEqual(id.utf8) }) else { return false }
            if let pin = binding["configuration"]?["resource"] { return pin.stringValue?.utf8.elementsEqual(id.utf8) == true }
            return true
        }
        allowed = source.operations.filter { operation in
            guard let action = page.action(operation),
                  connector["availableOperations"] == nil || connector.strings("availableOperations").contains(operation),
                  account.strings("serviceOperations").contains(operation),
                  let op = client.nativeHostOperation(action,page:binding), policy.limit(for:op).contains(.display),
                  op.text("connection") == name, op.strings("availability").contains("view"),
                  op.strings("resources") == (operation == source.directory ? [] : [source.slot]),
                  let execution = op["execution"], execution.text("capability") == "service",
                  execution.text("action") == "read", execution["profile"]?.fieldID == name else { return false }
            return true
        }
    }
}

@MainActor @Observable
final class AnalyticsNativeSession {
    private let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let access: AnalyticsNativeAccess
    private let connected: () -> Bool
    private let started: Date
    private var closed = false
    private var work: Task<Void,Never>?
    private(set) var fields: ComponentJSON
    private(set) var pending: ComponentJSON?
    private var request: AnalyticsNativeRead?
    private(set) var receipt: AnalyticsNativeReceipt?
    private(set) var problem: String?
    private(set) var busy = false

    init?(client: ComponentClient, binding: ComponentJSON, page: ComponentPage, location: ComponentJSON?,
          connected: @escaping () -> Bool) {
        let start = Date.now
        guard connected(), let access = AnalyticsNativeAccess(client,binding:binding,page:page,started:start),
              access.source.accepts(page) else { return nil }
        self.started = start
        self.client = client
        self.binding = binding
        self.page = page
        self.access = access
        self.connected = connected
        fields = access.source.defaults
        if let location, let id = location["resource"], let days = location["days"], let end = location["endDate"],
           location == fields.updating("resource",id).updating("days",days).updating("endDate",end),
           !location.text("endDate").isEmpty,
           AnalyticsNativeRead("report",source:access.source,fields:location,allowed:access.allowed,resources:access.resources) != nil {
            fields = location
        }
    }

    var current: Bool {
        !closed && connected() && access == AnalyticsNativeAccess(client,binding:binding,page:page,started:started)
    }
    var deadline: Date { access.lease.deadline(in:client) }
    var locked: Bool { busy || pending != nil || !current }
    private func clear() { receipt = nil; pending = nil; request = nil; problem = nil }

    func close() {
        closed = true
        work?.cancel()
        clear()
        fields = access.source.defaults
    }

    func set(_ key: String, to value: String) {
        guard !locked, fields[key] != nil, ["days","resource","keyword","traffic","endDate"].contains(key),
              !fields.text(key).utf8.elementsEqual(value.utf8) else { return }
        if key == "resource" {
            guard value.isEmpty || access.resources.contains(where:{ $0.utf8.elementsEqual(value.utf8) }) else { return }
            fields = access.source.defaults
        }
        clear()
        fields = fields.updating(key,.string(value))
    }

    func prepare(_ name: String, page: Int = 1) -> AnalyticsNativeRead? {
        AnalyticsNativeRead(name,source:access.source,fields:fields,allowed:access.allowed,resources:access.resources,page:page)
    }

    func read(_ name: String) {
        guard !locked, let read = prepare(name) else { return }
        submit(read)
    }

    func turn(_ target: Int) {
        guard !locked, let receipt, let page = receipt.page, target == page - 1 || target == receipt.next else { return }
        // Pin a default window before paging, including across provider midnight.
        if receipt.hasPeriods { fields = fields.updating("endDate",receipt.value["currentEnd"]) }
        guard let read = prepare(receipt.request.name,page:target) else { return }
        submit(read)
    }

    private func submit(_ read: AnalyticsNativeRead) {
        clear()
        request = read
        let key = ComponentJSON.string(UUID().uuidString)
        launch(read,ticket:key) {
            try await self.client.pageRequest("invoke",binding:self.binding,fields:[
                "source":.string(read.name),"operation":.string(read.name),"input":read.input,
                "readOnly":.bool(false),"requestID":key
            ])
        }
    }

    func decide(_ review: ComponentJSON, allow: Bool) {
        guard current, !busy, review == pending, let key = review["approval"], let request else { return }
        pending = nil
        launch(request) {
            try await self.client.pageRequest("approve",binding:self.binding,fields:["approval":key,"allow":.bool(allow)])
        }
    }

    func pickup(_ review: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard review == pending, let request,
              let result = await client.pickup(review,binding:binding,visible:{
                  self.current && review == self.pending
              },interval:interval,accessLost:{ self.close() }),
              current, !busy, review == pending else { return }
        pending = nil
        launch(request) { result }
    }

    private func launch(_ read: AnalyticsNativeRead, ticket: ComponentJSON? = nil,
                        operation: @escaping @MainActor () async throws -> ComponentJSON) {
        busy = true
        work = Task {
            defer { busy = false; work = nil }
            guard !Task.isCancelled, current, request == read else { close(); return }
            do {
                let reply = try await operation()
                guard !Task.isCancelled, current, request == read else { close(); return }
                if let ticket, reply.text("status") == "waiting", reply["approval"] == ticket,
                   !reply.text("summary").isEmpty {
                    pending = reply
                    return
                }
                clear()
                if reply.text("status") == "denied" { problem = "denied"; return }
                guard ["ok","success","empty"].contains(reply.text("status")), let data = reply["data"],
                      let verified = AnalyticsNativeReceipt(data,request:read) else { throw ServerError.invalidResponse }
                receipt = verified
                if let totals = verified.widgetTotals {
                    client.publishReport(view: binding, input: read.input, data: totals, until: deadline)
                }
            } catch {
                guard !Task.isCancelled, current else { close(); return }
                clear()
                if case ServerError.response(let status,_) = error, [401,403,404].contains(status) {
                    close()
                    await client.refresh(force:true)
                } else { problem = ExternalServiceState.classify(error)?.rawValue ?? "unavailable" }
            }
        }
    }
}
