import AidesCore
import Foundation
import ImageIO
import Observation

@MainActor @Observable
final class ComponentPhotoSession {
    typealias Action = ComponentPhotoAction
    let client: ComponentClient
    let binding: ComponentJSON
    let connector: ComponentJSON
    let page: ComponentPage
    private let epoch: UUID
    private let connected: () -> Bool
    private let allowed: Set<Action>
    private var closed = false
    private var work: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var expires: ContinuousClock.Instant?
    private(set) var dates = ComponentPhotoDates()
    private(set) var listed = false
    private(set) var offset = 0
    private(set) var more = false
    private(set) var rows = [ComponentPhoto]()
    private(set) var selection: ComponentPhoto?
    private(set) var thumbnail: CGImage?
    private(set) var classifications: [ComponentPhoto.Classification]?
    private(set) var busy = false
    private(set) var waiting: ComponentJSON?
    private var pendingAction: Action?
    private var expectedName: String?
    private(set) var message: String?
    private(set) var uncertain = false
    private(set) var receipt: String?
    private(set) var albumName = ""
    private(set) var filename = ""

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         connected: @escaping () -> Bool) throws {
        guard page.sources.isEmpty, page.editor == nil, binding.text("kind") == "view",
              let id = binding["connector"], let connector = client.bindings.first(where: { $0["id"] == id }),
              connector.strings("resources").contains("apple"), let apple = connector["apple"],
              apple.text("profile") == Action.profile, UUID(uuidString: apple.text("device")) != nil,
              let version = connector["version"]?.intValue, apple["revision"]?.intValue == version
        else { throw ComponentPagePresentation.ReviewRequired() }
        self.client = client
        self.binding = binding
        self.connector = connector
        self.page = page
        self.epoch = client.epoch
        self.connected = connected
        allowed = Set(Action.allCases.filter {
            $0.enabled(page: page, binding: binding, connector: connector, client: client)
        })
        guard current, !allowed.isDisjoint(with: [.pick, .file, .list, .createalbum])
        else { throw ComponentPagePresentation.ReviewRequired() }
    }

    var current: Bool {
        !closed && connected() && epoch == client.epoch && client.areaEnabled &&
        client.bindings.contains(binding) && client.bindings.contains(connector) &&
        !client.pagePresentation(binding).needsReview
    }
    var locked: Bool { !current || busy || waiting != nil || uncertain }
    func label(_ key: String) -> String { page.localize("@l10n:ui.photos." + key) }
    func permits(_ action: Action) -> Bool {
        guard allowed.contains(action) else { return false }
        switch action {
        case .pick, .file, .list, .createalbum: return true
        case .addtoalbum, .removefromalbum: return selection?.source == .album
        case .import: return selection != nil && selection?.source != .album
        case .preview, .classify, .export:
            return selection != nil && selection?.status != .cloudOnly && (action != .classify || selection?.vision == true)
        }
    }

    func changeDate(_ key: WritableKeyPath<ComponentPhotoDates, Date>, to value: Date) {
        guard !locked else { return }
        let day = ComponentPhotoDates.calendar.startOfDay(for: value)
        guard dates[keyPath: key] != day else { return }
        clear()
        dates[keyPath: key] = day
    }

    func edit(_ action: Action, name: String) {
        guard !locked, permits(action) else { return }
        if action == .export { filename = name }
        if action == .createalbum { albumName = name }
    }

    func choose(_ row: ComponentPhoto?) {
        guard !locked, row == nil || rows.contains(where: { $0 == row }) else { return }
        guard fresh else { expire(); return }
        selection = row
        thumbnail = nil
        classifications = nil
        filename = ""
        message = nil
        receipt = nil
    }

    func close() {
        closed = true
        work?.cancel()
        waiting = nil
        pendingAction = nil
        clear()
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        expires = nil
        expectedName = nil
        rows = []
        selection = nil
        thumbnail = nil
        classifications = nil
        albumName = ""
        filename = ""
        listed = false
        more = false
        offset = 0
        message = nil
        receipt = nil
    }

    // A read never extends the original five-minute grant. Leave a margin for
    // transit and also check synchronously after sleep or a delayed decision.
    private var fresh: Bool { expires.map { $0 > .now } ?? true }
    private func armExpiry() {
        let deadline = ContinuousClock.now.advanced(by: .seconds(285))
        expires = deadline
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.expires == deadline else { return }
            self.expire()
        }
    }

    func expire() {
        clear()
        if waiting != nil || busy {
            // A pending approval may have been handled remotely. Never reissue it.
            close()
        } else { message = label("expired") }
    }

    private func fields(_ action: Action, start: Int) -> ComponentJSON? {
        switch action {
        case .pick, .file: return .object([:])
        case .list:
            guard dates.valid, (0...100_000).contains(start),
                  start == 0 || (more && start == offset + 20) || (listed && start == offset - 20)
            else { return nil }
            return dates.fields(offset: start)
        case .createalbum:
            guard Action.validName(albumName) else { return nil }
            return .object(["albumName": .string(albumName)])
        default:
            guard let selection else { return nil }
            var result: [String: ComponentJSON] = ["id": .string(selection.id), "version": .string(selection.version)]
            if action == .export {
                guard Action.validName(filename, jpeg: true) else { return nil }
                result["filename"] = .string(filename)
            }
            return .object(result)
        }
    }

    func perform(_ action: Action, start: Int = 0) {
        guard !locked, permits(action) else { return }
        guard fresh else { expire(); return }
        guard let definition = page.action(action.rawValue), let state = fields(action, start: start),
              let input = try? ComponentPage.parameters(definition, state: state, row: .null) else { return }
        if [.pick, .file, .list, .createalbum].contains(action) { clear() }
        let id = ComponentJSON.string(UUID().uuidString)
        expectedName = input["name"]?.stringValue
        launch(action, start: start, requestID: id, input: input) {
            try await self.client.pageRequest("invoke", binding: self.binding, fields: [
                "operation": .string(action.operation), "source": .string(action.rawValue),
                "readOnly": .bool(false), "input": input, "requestID": id
            ])
        }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) {
        guard current, !busy, waiting == pending, let action = pendingAction, let id = pending["approval"] else { return }
        guard fresh else { expire(); return }
        waiting = nil
        pendingAction = nil
        launch(action) {
            try await self.client.pageRequest("approve", binding: self.binding,
                fields: ["approval": id, "allow": .bool(allow)])
        }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard waiting == pending, let action = pendingAction,
              let reply = await client.pickup(pending, binding: binding, visible: {
                  self.current && self.waiting == pending && self.fresh
              }, interval: interval), current, waiting == pending else { return }
        waiting = nil
        pendingAction = nil
        launch(action) { reply }
    }

    private func launch(_ action: Action, start: Int = 0, requestID: ComponentJSON? = nil,
                        input: ComponentJSON? = nil, request: @escaping @MainActor () async throws -> ComponentJSON) {
        busy = true
        message = nil
        receipt = nil
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, fresh, action.enabled(page: page, binding: binding, connector: connector, client: client)
                else { close(); return }
                let result = try await request()
                guard current, !Task.isCancelled, fresh else { close(); return }
                if result.text("status") == "waiting" {
                    guard action.requiresApproval, let requestID, result["approval"] == requestID,
                          result["executionDevice"] == connector["apple"]?["device"],
                          let review = OperationReview(summary: result.text("summary"), detail: result["review"]),
                          review.operation == action.operation,
                          review.resources == [connector["apple"]?.text("label") ?? ""],
                          let arguments = review.arguments.split(separator: "\n").first, let input,
                          try JSONDecoder().decode(ComponentJSON.self, from: Data(arguments.utf8)) == input
                    else { throw ServerError.invalidResponse }
                    pendingAction = action
                    waiting = result
                    return
                }
                guard result.text("status") == "ok", let data = result["data"] else {
                    fail(result, action: action)
                    return
                }
                guard !action.requiresApproval || requestID == nil else { throw ServerError.invalidResponse }
                try receive(data, action: action, start: start)
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if case ServerError.response(let code, _) = error, [401, 403, 404].contains(code) {
                    close()
                    await client.refresh(force: true)
                } else {
                    fail(.object(["status": .string(action.requiresApproval ? "unknown" : "failed")]), action: action)
                }
            }
        }
    }

    private func fail(_ result: ComponentJSON, action: Action) {
        clear()
        uncertain = action.requiresApproval && (["unknown", "ok", "dispatching"].contains(result.text("status"))
            || ["unknown", "partial"].contains(result.text("appleFailure")))
        message = result.pickupNotice ?? label("error")
    }

    private func receive(_ data: ComponentJSON, action: Action, start: Int) throws {
        let invalid = ServerError.invalidResponse
        switch action {
        case .pick, .file:
            let item = try ComponentPhoto(data)
            guard item.source == (action == .pick ? .photos : .file), item.status == .local else { throw invalid }
            selection = item
            armExpiry()
        case .list:
            guard let values = data["items"]?.arrayValue, values.count <= 20,
                  data["offset"]?.intValue == start + values.count, let more = data["more"]?.boolValue,
                  !more || (values.count == 20 && start < 100_000) else { throw invalid }
            let items = try values.map(ComponentPhoto.init)
            guard Set(items.map(\.id)).count == items.count, items.allSatisfy({ item in
                guard item.source == .album, let date = item.date else { return false }
                return date >= dates.from && date < dates.to.addingTimeInterval(86_400)
            }) else { throw invalid }
            rows = items
            offset = start
            self.more = more
            listed = true
            if !items.isEmpty { armExpiry() }
        case .preview, .classify:
            let item = try ComponentPhoto(data)
            guard selection?.matches(item) == true else { throw invalid }
            selection = item
            if let index = rows.firstIndex(where: { $0.id == item.id }) { rows[index] = item }
            if item.status == .cloudOnly {
                thumbnail = nil
                classifications = nil
                return
            }
            guard item.status == .local else { throw invalid }
            if action == .preview {
                thumbnail = try ComponentPhoto.thumbnail(data)
            } else {
                guard item.vision else { throw invalid }
                classifications = try ComponentPhoto.Classification.read(data)
            }
        default:
            let status = data.text("status")
            guard status == (action == .import ? "submitted" : "verified"),
                  data["name"] == expectedName.map(ComponentJSON.string) else { throw invalid }
            clear()
            receipt = status
        }
    }
}
