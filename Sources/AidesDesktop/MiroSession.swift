import AidesCore
import SwiftUI

extension ComponentClient {
    func miroView(_ view: ComponentJSON) -> Bool {
        view.text("kind") == "view" && view.text("entry") == "miro" &&
            installations.contains { $0["id"] == view["installation"] && $0["manifest"]?.fieldID == "miro" }
    }
}

/// A widget can only suggest a location. Carry no row, text, resource ID or
/// permission across navigation. Resolve both live grants again on arrival.
@MainActor
final class MiroWidgetFocus {
    private var route: (epoch: UUID, device: UUID, source: String, target: String)?

    func stage(_ widget: ComponentJSON, target: String, client: ComponentClient, device: UUID?) {
        route = nil
        guard let device, widget.text("kind") == "widget", widget.text("entry") == "miro",
              (try? client.visibleWidget(matching:widget)) != nil,
              let view = client.pages("view").first(where: { $0.fieldID == target }), client.miroView(view),
              view["installation"] == widget["installation"], view["connector"] == widget["connector"] else { return }
        route = (client.epoch,device,widget.fieldID,target)
    }

    func consume(_ view: ComponentJSON, client: ComponentClient, device: UUID?) -> ComponentJSON? {
        defer { route = nil }
        guard let route, route.target == view.fieldID, route.epoch == client.epoch, route.device == device,
              client.areaEnabled, client.bindings.contains(view), !client.pagePresentation(view).needsReview,
              let widget = client.pages("widget").first(where: { $0.fieldID == route.source }),
              (try? client.visibleWidget(matching:widget)) != nil, widget["connector"] == view["connector"],
              widget["installation"] == view["installation"] else { return nil }
        return widget["configuration"]
    }
}

extension EnvironmentValues {
    @Entry var miroFocus: MiroWidgetFocus? = nil
}

@MainActor @Observable
final class MiroSession {
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let resources: [String]
    let operations: Set<String>
    private let lease: ComponentServiceDraft
    private let connected: () -> Bool
    private let makeLinks: (ComponentJSON, ComponentJSON, ComponentJSON) -> ComponentServiceLinks?
    private var closed = false
    private var work: Task<Void,Never>?
    private(set) var pending: ComponentJSON?
    private var command: String?
    private(set) var resource: String
    private(set) var frame: String
    private(set) var board: MiroLayout?
    private(set) var links: ComponentServiceLinks?
    private(set) var original: String?
    private(set) var busy = false
    private(set) var notice: String?
    private(set) var retryAfter: Int?
    private(set) var receipts = [ComponentJSON]()
    private(set) var preview: MiroLayout.Preview?
    private(set) var revision = UUID()

    init?(client: ComponentClient, binding: ComponentJSON, page: ComponentPage, location: ComponentJSON?,
          connected: @escaping () -> Bool,
          makeLinks: @escaping (ComponentJSON, ComponentJSON, ComponentJSON) -> ComponentServiceLinks?) {
        guard client.miroView(binding), client.areaEnabled, page.sources.isEmpty,
              let draft = ComponentServiceDraft(client,binding:binding,page:page),
              draft.current(client,binding:binding,page:page,online:connected()),
              let grant = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              grant.text("entry") == "miro",
              let account = client.connections.first(where: { $0["id"] == grant["connection"] }),
              let connector = client.installations.first(where: { $0["id"] == binding["installation"] })?["connectors"]?["miro"]
        else { return nil }
        let selected = binding["configuration"]?["resource"]?.stringValue
        let roots = grant.strings("resources").filter {
            $0.wholeMatch(of: /miro\.[1-9][0-9]{0,23}\.[a-zA-Z0-9_-]{1,64}={0,2}/) != nil &&
                (selected == nil || $0 == selected)
        }
        let actions = ["board":"read","create":"create","edit":"update","move":"update"]
        let allowed = Set(actions.compactMap { name, effect -> String? in
            guard let action = page.action(name), action.text("operation") == name,
                  let op = client.nativeHostOperation(action,page:binding), op.text("connection") == "miro",
                  op.strings("availability").contains("view"), op["execution"]?.text("capability") == "service",
                  op["execution"]?["profile"]?.fieldID == "miro", op["execution"]?.text("action") == effect,
                  account.strings("serviceOperations").contains(name),
                  grant["availableOperations"] == nil || grant.strings("availableOperations").contains(name),
                  connector["purposeUses"]?.strings(name).contains("display") == true else { return nil }
            return name
        })
        guard allowed.contains("board"), let root = roots.first else { return nil }
        self.client = client
        self.binding = binding
        self.page = page
        self.connected = connected
        self.makeLinks = makeLinks
        lease = draft
        operations = allowed
        resources = roots
        resource = root
        frame = binding["configuration"]?.text("frame") ?? ""
        if let location, roots.contains(location.text("resource")) {
            resource = location.text("resource")
            frame = location.text("frame")
        }
    }

    var current: Bool {
        !closed && client.areaEnabled && lease.current(client,binding:binding,page:page,online:connected())
    }
    var deadline: Date { lease.deadline(in:client) }
    var locked: Bool { busy || pending != nil || !current }

    func close() {
        closed = true
        work?.cancel()
        pending = nil
        reset()
    }

    private func reset() {
        board = nil
        links = nil
        original = nil
        preview = nil
        command = nil
        notice = nil
        retryAfter = nil
        receipts = []
        revision = UUID()
    }

    func choose(resource next: String) {
        guard !locked, resources.contains(next), next != resource else { return }
        reset()
        resource = next
        frame = ""
    }

    func choose(frame next: String) {
        guard !locked, next != frame,
              next.isEmpty || next == "canvas" || board?.byID[next]?.isFrame == true else { return }
        frame = next
        preview = nil
        revision = UUID()
    }

    func stage(_ value: MiroLayout.Preview?) {
        guard !locked else { return }
        preview = value
        notice = nil
    }

    func read() {
        guard !locked else { return }
        reset()
        invoke("board",input:.object(["resource":.string(resource)]))
    }

    func submit() {
        guard !locked, let board, !board.partial, let preview, preview.input.text("resource") == resource,
              preview.input.text("boardVersion") == board.version, preview.operation != "board" else { return }
        invoke(preview.operation,input:preview.input)
    }

    private func invoke(_ name: String, input: ComponentJSON) {
        guard operations.contains(name), let action = page.action(name),
              (try? ComponentPage.parameters(action,state:input,row:.null)) == input else {
            notice = "unavailable"
            return
        }
        command = name
        let key = ComponentJSON.string(UUID().uuidString)
        launch(name,key:key,approved:false) {
            try await self.client.pageRequest("invoke",binding:self.binding,fields:[
                "source":.string(name),"operation":.string(name),"input":input,
                "readOnly":.bool(false),"requestID":key
            ])
        }
    }

    func decide(_ request: ComponentJSON, allow: Bool) {
        guard pending == request, !busy, current, let key = request["approval"], let command else { return }
        pending = nil
        launch(command,key:key,approved:allow) {
            try await self.client.pageRequest("approve",binding:self.binding,fields:["approval":key,"allow":.bool(allow)])
        }
    }

    func pickup(_ request: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard pending == request, let key = request["approval"], let command,
              let result = await client.pickup(request,binding:binding,visible:{
                  self.current && self.pending == request
              },interval:interval,accessLost:{ self.close() }),
              pending == request, !busy, current else { return }
        pending = nil
        launch(command,key:key,approved:true) { result }
    }

    private func launch(_ operation: String, key: ComponentJSON, approved: Bool,
                        send: @escaping @MainActor () async throws -> ComponentJSON) {
        busy = true
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, !Task.isCancelled else { close(); return }
                let reply = try await send()
                guard current, !Task.isCancelled else { close(); return }
                if !approved, reply.text("status") == "waiting", reply["approval"] == key,
                   !reply.text("summary").isEmpty {
                    pending = reply
                    return
                }
                if reply.text("status") == "denied" {
                    reset()
                    notice = "denied"
                    return
                }
                guard reply.text("status") == "ok", let data = reply["data"],
                      data.text("resource") == resource, let action = page.action(operation)
                else { throw ServerError.invalidResponse }
                reset()
                retryAfter = data["retryAfter"]?.intValue
                if operation == "board" {
                    if ["rateLimited","offline"].contains(data.text("status")) {
                        notice = data.text("status")
                        return
                    }
                    guard let layout = MiroLayout(data,resource:resource) else { throw ServerError.invalidResponse }
                    board = layout
                    if frame != "" && frame != "canvas" && layout.byID[frame]?.isFrame != true {
                        frame = ""
                        notice = "frameMissing"
                    }
                    original = data.text("link")
                    links = makeLinks(action,data,key)
                } else {
                    guard approved, ["ok","partial"].contains(data.text("status")),
                          !data.items("items").isEmpty else { throw ServerError.invalidResponse }
                    receipts = data.items("items").map { row in
                        .object(["id":.string(row.fieldID),"state":.string(row["state"]?.stringValue ?? operation)])
                    }
                    notice = data.text("status") == "ok" ? "completed" : "partialWrite"
                }
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                reset()
                if case ServerError.response(let code,_) = error, [401,403,404].contains(code) {
                    close()
                    await client.refresh(force:true)
                } else {
                    notice = operation == "board" ? "unavailable" : "check"
                }
            }
        }
    }
}
