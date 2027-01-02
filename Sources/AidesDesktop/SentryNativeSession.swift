import AidesCore
import Foundation
import Observation

/// One display lease per open view. A changed filter invalidates the previous
/// selection and all one-shot links. There is no background list refresh.
@MainActor @Observable
final class SentryNativeSession {
    let access: SentryNativeAccess
    private let client: ComponentClient
    private let binding: ComponentJSON
    private let page: ComponentPage
    private let lease: ComponentServiceDraft
    private let connected: () -> Bool
    private let linksFor: (ComponentJSON,ComponentJSON,ComponentJSON) -> ComponentServiceLinks?
    private var work: Task<Void,Never>?
    private var closed = false
    private var target: String?
    private var operation = ""
    private(set) var query: SentryNativeQuery
    private(set) var pending: ComponentJSON?
    private(set) var result: SentryNativeResult?
    private(set) var links: ComponentServiceLinks?
    private(set) var notice = ""
    private(set) var expiry: Date?
    private(set) var retry: Date?
    var current: Bool {
        !closed && lease.current(client,binding:binding,page:page,online:connected()) &&
            SentryNativeAccess(client,binding:binding,page:page) == access
    }
    var deadline: Date { lease.deadline(in:client) }
    var busy: Bool { work != nil }
    var locked: Bool { busy || pending != nil || !current }
    var language: AppLanguage { page.copy.controlLanguage }

    init?(client: ComponentClient, binding: ComponentJSON, page: ComponentPage, connected: @escaping () -> Bool,
          linksFor: @escaping (ComponentJSON,ComponentJSON,ComponentJSON) -> ComponentServiceLinks?) {
        guard let access = SentryNativeAccess(client,binding:binding,page:page),
              let lease = ComponentServiceDraft(client,binding:binding,page:page),
              lease.current(client,binding:binding,page:page,online:connected()) else { return nil }
        self.client = client
        self.binding = binding
        self.page = page
        self.lease = lease
        self.access = access
        self.connected = connected
        self.linksFor = linksFor
        query = SentryNativeQuery(resource:access.resource)
    }

    private func clear() {
        notice = ""
        result = nil
        links = nil
        expiry = nil
        target = nil
    }

    func close() {
        closed = true
        work?.cancel()
        pending = nil
        clear()
        query = SentryNativeQuery(resource:access.resource)
    }

    func expire(now: Date = .now) {
        if let expiry, now >= expiry { clear(); notice = "expired" }
        if let retry, now >= retry { self.retry = nil }
    }

    func edit(days: Int, version: String) {
        guard !locked, [1,7,14,30].contains(days) else { return }
        clear()
        query = SentryNativeQuery(resource:access.resource,days:days,version:String(version.prefix(97)))
    }

    func turn(_ number: Int) {
        expire()
        guard !locked, retry == nil, let result, result.operation == "issues",
              result.query == query, (1...20).contains(number),
              number == query.page - 1 || number == result.next else { return }
        query.page = number
        read("issues")
    }

    func read(_ name: String, issue: String? = nil, first: Bool = false) {
        expire()
        guard !locked, retry == nil, access.allowed.contains(name), let action = page.action(name) else { return }
        var request = query
        if first && name == "issues" { request.page = 1 }
        guard let input = request.input(name,issue:issue,from:result),
              (try? ComponentPage.parameters(action,state:input,row:.null)) == input else { return }
        clear()
        query = request
        operation = name
        target = issue
        let key = ComponentJSON.string(UUID().uuidString)
        launch(key,decision:nil) {
            try await self.client.pageRequest("invoke",binding:self.binding,fields:[
                "source":.string(name),"operation":.string(name),"input":input,
                "readOnly":.bool(false),"requestID":key])
        }
    }

    func decide(_ request: ComponentJSON, allow: Bool) {
        guard pending == request, !busy, current, let key = request["approval"] else { return }
        pending = nil
        launch(key,decision:allow) {
            try await self.client.pageRequest("approve",binding:self.binding,fields:["approval":key,"allow":.bool(allow)])
        }
    }

    func pickup(_ request: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard pending == request, let key = request["approval"],
              let reply = await client.pickup(request,binding:binding,visible:{
                  self.current && self.pending == request
              },interval:interval,accessLost:{ self.close() }),
              pending == request, !busy, current else { return }
        pending = nil
        launch(key,decision:true) { reply }
    }

    private func launch(_ key: ComponentJSON, decision: Bool?,
                        send: @escaping @MainActor () async throws -> ComponentJSON) {
        work = Task {
            defer { work = nil }
            guard current, !Task.isCancelled else { close(); return }
            do {
                let reply = try await send()
                guard current, !Task.isCancelled else { close(); return }
                switch reply.text("status") {
                case "waiting" where decision == nil && reply["approval"] == key && !reply.text("summary").isEmpty:
                    pending = reply
                case "denied","cancelled": notice = "denied"
                case "ok" where decision != false:
                    guard let action = page.action(operation), let data = reply["data"],
                          let value = SentryNativeResult(data,operation:operation,query:query,issue:target)
                    else { throw ServerError.invalidResponse }
                    result = value
                    if value.status != "ok" { notice = value.status }
                    if let interval = value.retryAfter { retry = Date.now.addingTimeInterval(Double(interval)) }
                    expiry = min(deadline, Date.now.addingTimeInterval(300))
                    if let expiry, let fields = value.widgetTrendInput {
                        client.publishReport(view: binding, input: fields, data: data, until: expiry)
                    }
                    if decision == true, operation != "trend", !value.rows.isEmpty {
                        links = linksFor(action,data,key)
                    }
                default: throw ServerError.invalidResponse
                }
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if case ServerError.response(let code,_) = error, [401,403,404,409].contains(code) {
                    close()
                    await client.refresh(force:true)
                } else { notice = ExternalServiceState.classify(error)?.rawValue ?? "failed" }
            }
        }
    }
}

extension SentryNativeResult {
    // Version and page belong only to the issues list. The card rechecks
    // the trend operation’s actual resource and period against its grant.
    var widgetTrendInput: ComponentJSON? {
        guard operation == "trend" else { return nil }
        return query.input(operation)
    }
}
