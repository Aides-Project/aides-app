import AidesCore
import Foundation
import Observation

extension ComponentClient {
    /// Route the package before generic rendering, even when a grant has just
    /// been withdrawn. Never fall back to a package-supplied action or form.
    func botPackage(for binding: ComponentJSON) -> ComponentJSON? {
        guard binding.text("kind") == "view" else { return nil }
        return installations.first {
            $0["id"] == binding["installation"] && $0["manifest"]?["id"] == .string("bot-channels")
        }
    }
}

@MainActor @Observable
final class BotChannelSession {
    typealias Action = BotChannelAction
    typealias JSON = ComponentJSON
    let client: ComponentClient
    let binding: JSON
    let account: JSON
    let page: ComponentPage
    let source: JSON
    private let lease: ComponentServiceDraft
    private let connected: () -> Bool
    private(set) var data: BotChannelData
    private(set) var pending: JSON?
    private(set) var busy = false
    private(set) var notice: String?
    private var work: Task<Void, Never>?
    private var closed = false
    private var input: JSON?
    private var deadline: Date?

    init(client: ComponentClient, binding: JSON, page: ComponentPage, connected: @escaping () -> Bool) throws {
        let name = binding.text("entry")
        guard ["discord","telegram"].contains(name), client.botPackage(for: binding) != nil,
              page.sources.isEmpty, page.editor == nil,
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              source.text("entry") == name, source.strings("resources").contains(name),
              let account = client.connections.first(where: { $0["id"] == source["connection"] }),
              account.text("entry") == name, account.text("declaration") == name, account.text("method") == "token",
              account.strings("scopes").contains("bot.receive"),
              let lease = ComponentServiceDraft(client, binding: binding, page: page)
        else { throw ComponentPage.Invalid.unsupported }
        self.client = client
        self.binding = binding
        self.source = source
        self.account = account
        self.page = page
        self.lease = lease
        self.connected = connected
        data = BotChannelData(platform: name, area: binding.text("area"))
        guard current, permits(.inbox) || permits(.bindcode) else { throw ComponentPage.Invalid.unsupported }
    }

    var current: Bool {
        !closed && lease.current(client, binding: binding, page: page, online: connected())
    }

    func permits(_ op: Action) -> Bool {
        let name = op.rawValue
        guard !op.outbound || account.strings("scopes").contains("bot.send"),
              account.strings("serviceOperations").contains(name),
              let definition = client.botPackage(for: binding)?["connectors"]?[data.platform],
              definition["purposeUses"]?.strings(name).contains("display") == true,
              let action = page.action(name), action.text("operation") == name,
              let operation = client.nativeHostOperation(action, page: binding),
              operation.text("connection") == data.platform, operation.strings("availability") == ["view"],
              operation.strings("effects").sorted() == op.effects,
              let route = operation["execution"], route.text("capability") == "service",
              route.text("action") == op.action, route["profile"]?.fieldID == data.platform else { return false }
        return true
    }

    func copy(_ en: String, _ zh: String) -> String {
        let languages = ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
        return languages.first(where: { $0 == "en" || $0 == "zh-Hans" }) == "zh-Hans" ? zh : en
    }

    func close() {
        closed = true
        work?.cancel()
        forget()
        notice = nil
    }

    private func forget() {
        data = BotChannelData(platform: data.platform, area: data.area)
        input = nil
        pending = nil
        deadline = nil
    }

    func tick(now: Date = .now) {
        guard current else { close(); return }
        if let deadline, now >= deadline {
            work?.cancel()
            forget()
            notice = copy("Preview expired. Read the inbox again.", "预览已过期，请重新读取收件箱。")
            return
        }
        data.prune(now: Int(now.timeIntervalSince1970))
    }

    private var recover: String {
        copy("Result unknown. Check Activity and read the receipts before acting. Nothing will be resent automatically.",
             "结果未知。请先查看活动记录并读取回执。系统不会自动重发。")
    }

    private func run(_ action: Action, perform: @escaping @MainActor () async throws -> Void) {
        guard !busy, current, permits(action) else { return }
        busy = true
        notice = nil
        work = Task {
            defer { busy = false; work = nil }
            do {
                try Task.checkCancellation()
                guard current, permits(action) else { close(); return }
                try await perform()
            } catch {
                guard !Task.isCancelled else { return }
                forget()
                if case let ServerError.response(status, _) = error, [401,403,404].contains(status) {
                    close()
                    await client.refresh(force: true)
                } else if case ServerError.response(409, _) = error {
                    notice = copy("The target or permission changed. Read the inbox again.", "目标或权限已变化，请重新读取收件箱。")
                } else {
                    notice = action.action == "read" ?
                        copy("Could not read this source. Check the account and try again.", "读取失败，请检查账户后重试。") : recover
                }
            }
        }
    }

    func request(_ op: Action, row: JSON = .null, event: BotChannelEvent = .project,
                 template: String = "status.en", duration: String = "1h", typed: String = "") {
        tick()
        guard current, !busy, pending == nil, permits(op), let action = page.action(op.rawValue),
              let value = data.input(op, row: row, event: event, template: template, duration: duration, typed: typed),
              (try? ComponentPage.parameters(action, state: value, row: .null)) == value else { return }
        if deadline == nil { deadline = .now.addingTimeInterval(600) }
        let requestID = JSON.string(UUID().uuidString)
        run(op) {
            let result = try await self.client.pageRequest("invoke", binding: self.binding, fields: [
                "operation": .string(op.rawValue), "source": .string(op.rawValue), "requestID": requestID,
                "input": value, "readOnly": .bool(false)
            ])
            try Task.checkCancellation()
            guard self.current, self.permits(op), Self.matches(result, op: op, value: value, id: requestID)
            else { throw ServerError.invalidResponse }
            self.input = value
            self.pending = result
        }
    }

    static func matches(_ result: JSON, op: Action, value: JSON, id: JSON) -> Bool {
        guard result.text("status") == "waiting", result["approval"] == id,
              let review = OperationReview(summary: result.text("summary"), detail: result["review"]),
              review.operation == op.rawValue, review.effects == op.effects,
              let fields = try? JSONDecoder().decode(JSON.self, from: Data(review.arguments.utf8)),
              fields == value else { return false }
        return fields.text("body").utf8.elementsEqual(value.text("body").utf8)
    }

    func decide(_ waiting: JSON, allow: Bool) {
        tick()
        guard !busy, pending == waiting, let value = input, let id = waiting["approval"],
              let action = Action(rawValue: waiting["review"]?.text("operation") ?? ""),
              current, permits(action) else { return }
        pending = nil
        input = nil
        run(action) {
            let response = try await self.client.pageRequest("approve", binding: self.binding,
                fields: ["approval": id, "allow": .bool(allow)])
            try Task.checkCancellation()
            guard allow || response.text("status") == "denied" else { throw ServerError.invalidResponse }
            try self.complete(response, action: action, value: value, id: id)
        }
    }

    func pickup(_ waiting: JSON, interval: Duration = .seconds(2)) async {
        guard pending == waiting, let value = input, let id = waiting["approval"],
              let action = Action(rawValue: waiting["review"]?.text("operation") ?? ""),
              let response = await client.pickup(waiting, binding: binding, visible: {
                  self.current && self.pending == waiting
              }, interval: interval, accessLost: { self.close() }),
              pending == waiting, !Task.isCancelled else { return }
        pending = nil
        input = nil
        do { try complete(response, action: action, value: value, id: id) }
        catch { forget(); notice = recover }
    }

    private func complete(_ response: JSON, action: Action, value: JSON, id: JSON) throws {
        guard current, permits(action) else { close(); return }
        client.activityChanged()
        guard response.text("status") == "ok", let result = response["data"] else {
            if response.text("status") != "denied" { forget() }
            notice = response.text("status") == "unknown" ? recover : response.pickupNotice
            return
        }
        try data.accept(result, for: action, input: value, approval: id)
        switch action {
        case .confirm, .unbind, .mute, .dismiss:
            notice = copy("Saved. Read the inbox to verify the change.", "已保存，请重新读取收件箱核对变更。")
        case .subscribe, .unsubscribe:
            notice = copy("Saved. Read subscriptions and receipts to verify.", "已保存，请读取订阅与回执核对变更。")
        default: break
        }
    }
}
