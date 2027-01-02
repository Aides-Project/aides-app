import AidesCore
import Foundation
import Observation

extension ComponentClient {
    func mapConnector(for view: ComponentJSON) -> ComponentJSON? {
        guard view.text("kind") == "view", let id = view["connector"],
              let source = bindings.first(where: { $0["id"] == id }),
              source["apple"]?.text("profile") == MapControl.profile else { return nil }
        return source
    }
}

/// All coordinates stay in this transient surface. Neither generic form
/// fields, result references nor component code can consume a location.
struct MapDraft: Equatable {
    enum Endpoint: String { case from, to }
    var endpoint = Endpoint.to
    var query = ""
    var mode = "walking" {
        didSet { if mode != oldValue { route = nil } }
    }
    private(set) var from: MapPoint?
    private(set) var to: MapPoint?
    private(set) var places = [MapPlace]()
    private(set) var route: MapProjection?

    mutating func choose(_ point: MapPoint) {
        if endpoint == .from { from = point } else { to = point }
        route = nil
    }

    mutating func start(_ operation: String) {
        switch operation {
        case "search", "geocode": places.removeAll()
        case "route": route = nil
        default: break
        }
    }

    mutating func apply(_ projection: MapProjection) {
        switch projection {
        case .places(let values): places = values
        case .route: route = projection
        case .location(let point): choose(point)
        case .opened: break
        }
    }

    func input(_ operation: String) -> ComponentJSON? {
        let value: ComponentJSON
        switch operation {
        case "search","geocode": value = .object(["query": .string(query.trimmed)])
        case "route":
            guard let from, let to else { return nil }
            value = .object(["from": from.json, "to": to.json, "mode": .string(mode)])
        case "open":
            guard let to else { return nil }
            value = .object(["to": to.json])
        case "locate": value = .object([:])
        default: return nil
        }
        return MapProjection.accepts(operation: operation, input: value) ? value : nil
    }
}

@MainActor @Observable
final class ComponentMapSession {
    let client: ComponentClient
    let binding, source: ComponentJSON
    let page: ComponentPage
    let target, origin: UUID
    let operations: Set<String>
    private let epoch: UUID
    private let connected: (UUID) -> Bool
    private var closed = false
    private var work: Task<Void,Never>?
    private(set) var pending: ComponentJSON?
    private(set) var busy = false
    private(set) var message: String?
    private(set) var uncertain = false
    private(set) var expires: ContinuousClock.Instant?
    var draft = MapDraft()

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         origin: UUID, connected: @escaping (UUID) -> Bool) throws {
        guard MapControl.declared(page.content), let connector = client.mapConnector(for: binding),
              let apple = connector["apple"], apple["revision"] == connector["version"],
              !apple.text("label").trimmed.isEmpty, connector.strings("resources").contains("apple"),
              let target = UUID(uuidString: apple.text("device")), client.areaEnabled,
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package.canJoinArea, client.isMember(package), package["hostRequirements"]?["apple"] == .number(1)
        else { throw ComponentPagePresentation.ReviewRequired() }
        #if !DEBUG
        guard package.isOfficial else { throw ComponentPagePresentation.ReviewRequired() }
        #endif
        let actions = page.content.items("actions").filter { action in
            guard apple.strings("actions").contains(action.fieldID),
                  let op = client.nativeHostOperation(action, page: binding),
                  AppleRoute.resolve(op, caller: "view")?.profile == MapControl.profile else { return false }
            return true
        }
        guard !actions.isEmpty else { throw ComponentPagePresentation.ReviewRequired() }
        self.client = client
        self.binding = binding
        self.source = connector
        self.page = page
        self.target = target
        self.origin = origin
        self.epoch = client.epoch
        self.operations = Set(actions.map(\.fieldID))
        self.connected = connected
    }

    var current: Bool {
        !closed && connected(target) && client.epoch == epoch && client.areaEnabled &&
            client.bindings.contains(binding) && client.mapConnector(for: binding) == source &&
            !client.pagePresentation(binding).needsReview
    }

    var locked: Bool { !current || busy || pending != nil }

    func close() {
        closed = true
        work?.cancel()
        pending = nil
        clear()
    }

    func clear() {
        draft = MapDraft()
        expires = nil
        // An uncertain handoff remains blocked until the user reloads.
        if !uncertain { message = nil }
    }

    func expire(at date: ContinuousClock.Instant) {
        guard expires == date, date <= .now else { return }
        clear()
    }

    func perform(_ operation: String) {
        guard !locked, operations.contains(operation), !uncertain || operation != "open",
              let value = draft.input(operation), let action = page.action(operation),
              let op = client.nativeHostOperation(action,page:binding),
              AppleRoute.resolve(op,caller:"view")?.profile == MapControl.profile,
              (try? ComponentPage.parameters(action,state:value,row:.null)) == value else { return }
        draft.start(operation)
        let id = ComponentJSON.string(UUID().uuidString)
        request(operation, approving: false) {
            let reply = try await self.client.pageRequest("invoke",binding:self.binding,fields:[
                "source":.string(operation),"operation":.string(operation),
                "input":value,"readOnly":.bool(false),"requestID":id
            ])
            if reply.text("status") == "waiting" {
                guard reply["approval"] == id, !reply.text("summary").isEmpty,
                      reply["review"]?.text("operation") == operation,
                      reply.text("originDevice") == self.origin.uuidString,
                      reply.text("executionDevice") == self.target.uuidString
                else { throw ServerError.invalidResponse }
                if self.current { self.pending = reply }
                return nil
            }
            guard reply.text("status") != "ok" else { throw ServerError.invalidResponse }
            return reply
        }
    }

    func decide(_ approval: ComponentJSON, allow: Bool) {
        guard current, !busy, pending == approval, let id = approval["approval"],
              let operation = approval["review"]?.text("operation") else { return }
        pending = nil
        request(operation, approving: allow) {
            try await self.client.pageRequest("approve",binding:self.binding,fields:[
                "approval":id,"allow":.bool(allow)
            ])
        }
    }

    func pickup(_ approval: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard let operation = approval["review"]?.text("operation"), pending == approval,
              let reply = await client.pickup(approval,binding:binding,visible:{
                  self.current && self.pending == approval
              },interval:interval), current, pending == approval else { return }
        pending = nil
        request(operation, approving: true) { reply }
    }

    private func request(_ operation: String, approving: Bool,
                         send: @escaping @MainActor () async throws -> ComponentJSON?) {
        message = nil
        busy = true
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, !Task.isCancelled else { close(); return }
                guard let response = try await send() else { return }
                guard current, !Task.isCancelled else { close(); return }
                if let notice = response.pickupNotice {
                    let failure = response.text("appleFailure")
                    // The registry may remove locate from a Mac’s advertised
                    // operations before the provider sees the revoked grant.
                    if ["revoked","unauthorized"].contains(failure) ||
                        (operation == "locate" && ["unsupported","unavailable"].contains(failure)) { clear() }
                    if operation == "open" && (["unknown","dispatching"].contains(response.text("status")) ||
                        ["unknown","partial"].contains(failure)) { uncertain = true }
                    message = operation == "locate" ? notice + " " + L10n.text("Choose a point manually.") : notice
                    return
                }
                guard approving, let data = response["data"],
                      let projection = MapProjection(operation:operation,data:data)
                else { throw ServerError.invalidResponse }
                draft.apply(projection)
                if case .places(let rows) = projection, rows.isEmpty { message = L10n.text("No results") }
                if projection == .opened { message = L10n.text("Opened in Apple Maps.") }
                if expires == nil { expires = .now.advanced(by:.seconds(300)) }
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if case ServerError.response(let code,_) = error, [401,403,404,409].contains(code) {
                    close()
                    await client.refresh(force:true)
                    return
                }
                if approving && operation == "open" { uncertain = true }
                message = uncertain ? L10n.text("Stopped. Check the result before retrying.") : L10n.text("Operation unavailable.")
            }
        }
    }
}
