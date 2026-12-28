#if DEBUG
import AidesCore
import Foundation
@testable import AidesServer

/// Each story owns its own temporary SQLite directory and model cache. No
/// account refresh, automation or inference runner is started.
struct HomeReplayHost {
    typealias Invalid = HomeReplay.Invalid
    let service: AidesService
    let owner: UUID
    let peer: UUID
    let root: URL
    private var approval: ActionFixture?
    private var calendar: HomeLinksTests.Fixture?
    private var accounts: (first: UUID, other: UUID)?
    private var taskIDs = [String: UUID]()

    init(_ story: HomeReplay.Story) async throws {
        switch story.fixture {
        case .approval:
            let f = try await ActionFixture(cloud: false, storageOnly: true)
            approval = f
            root = f.base.root
            service = f.service
            owner = f.base.owner
            peer = f.base.peer
        case .calendar:
            let f = try await HomeLinksTests.Fixture(localOnly: story.localOnly == true)
            approval = f.approval
            calendar = f
            root = f.approval.base.root
            service = f.service
            owner = f.owner
            peer = f.peer
        case .empty, .accounts, .tasks:
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            root = folder
            do {
                let workspace = folder.appending(path: "host")
                if story.fixture != .accounts {
                    let host = try Host(environment: ["AIDES_DATA_DIR": workspace.path,
                        "AIDES_MODEL_CACHE_DIR": folder.appending(path: "weights").path])
                    let server = try await AidesService(host: host)
                    service = server
                    owner = try await server.pair(code: host.createInvite(), name: "A").deviceID
                    peer = try await server.pair(code: host.createInvite(), name: "B").deviceID
                    if story.fixture == .tasks {
                        taskIDs = try await HomeReplayTasks.seed(story.tasks ?? [], on: server, owner: owner, peer: peer)
                    }
                } else {
                    let f = try await AccountFixture(workspace)
                    let first = try await f.connect(), other = try await f.connect()
                    // Both connections have the same name, but only three of
                    // these four rules depend on the first connection.
                    for (link, area) in [(first, f.area), (first, f.second), (first, f.area), (other, f.second)] {
                        let (binding, _) = try await f.bind(link, in: area)
                        _ = try await f.manage("automate", ["binding": .id(binding.id), "name": .string("Synthetic"),
                            "operation": .string("refresh"), "network": .bool(true), "budget": .int(8),
                            "trigger": .string("schedule"), "schedule": .string("14:00"),
                            "input": .object([:]), "timeZone": .string("UTC")], as: f.remote.id)
                    }
                    service = f.service
                    owner = f.owner.id
                    peer = f.remote.id
                    accounts = (first.id, other.id)
                }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func taskID(_ name: String) throws -> UUID {
        guard let id = taskIDs[name] else { throw Invalid.input }
        return id
    }

    func taskStatus(in state: ServerState, device: UUID, now: Date) -> WorkStatus? {
        guard state.homeAgent?.active(now) != false, let task = approval?.request.taskID,
              let offset = state.homeRunOffset(task) else { return nil }
        return state.homeOverviewTask(at: offset, device: device, now: now)?.status
    }

    func change(_ event: HomeReplay.Event, on server: AidesService, device: UUID, now: Date) async throws -> WorkStatus? {
        switch event.op {
        case "propose":
            guard let approval, calendar == nil, server.store === service.store,
                  await server.store.snapshot().runs.first?.status == .running else { throw Invalid.fixture }
            try await approval.proposeChange()
        case "deny":
            guard let task = approval?.request.taskID else { throw Invalid.fixture }
            let details = try await server.operationDetails(task, device: device)
            guard let row = details.componentReview, let sequence = details.sequence else { throw Invalid.input }
            let vote = OperationDecision(id: try row.identifier("operationID"), fingerprint: try row.field("digest"),
                                         sequence: sequence, approve: false)
            let result = try await server.decide(task, input: vote, device: device)
            return result.tasks.first { $0.id == task }?.status
        case "noise":
            let count = event.count ?? 1
            guard (1...1000).contains(count), let text = event.text, text.utf8.count <= 1024 else { throw Invalid.input }
            try await server.store.update { state in
                var chat = Chat(title: "Presentation", role: .task)
                chat.messages = (0..<count).map { _ in Message(text, role: .assistant, notificationKind: .sourceUpdate) }
                state.app.chats.append(chat)
                state.revise()
            }
        case "fail", "recover", "failOther", "recoverOther":
            guard let accounts else { throw Invalid.fixture }
            let id = event.op.hasSuffix("Other") ? accounts.other : accounts.first
            try await server.store.update { state in
                if event.op.hasPrefix("fail") {
                    _ = try state.requireReauthorization(id, retired: false)
                } else {
                    // Simulate the resulting local credential state. Do not attempt OAuth.
                    guard state.accounts.links[id]?.status == .reauthorizationRequired else { throw Invalid.input }
                    state.accounts.links[id]?.status = .active
                    state.accounts.links[id]?.generation = UUID()
                }
                state.revise()
            }
        case "link":
            guard let calendar else { throw Invalid.fixture }
            let link = HomeEventChange(target: calendar.target, change: .link(calendar.selected.source))
            _ = try await server.linkHomeEvent(link, device: device)
        case "revokeCalendar":
            guard let calendar else { throw Invalid.fixture }
            try await server.store.update { state in
                state.components.settings[calendar.binding] = nil
                state.revise()
            }
        case "move", "moveOther", "cancelEvent":
            guard let calendar else { throw Invalid.fixture }
            let key = event.op == "moveOther" ? "other" : "pinned"
            try await server.store.update { state in
                guard var data = state.components.datasets[calendar.dataset], let installation = data.manager,
                      var fields = data.records["events"]?.first(where: { $0["id"] == .string(key) })?.objectValue,
                      let version = fields["version"] else { throw Invalid.input }
                var input: [String: CJ] = ["revision": .int(data.revision)]
                let deleting = event.op == "cancelEvent"
                if deleting {
                    input["version"] = version
                    input["id"] = .string(key)
                } else {
                    if let time = event.time {
                        fields["time"] = .string(time)
                    } else {
                        let date = now.addingTimeInterval(try event.interval(default: 1800))
                        let format = DateFormatter()
                        format.locale = Locale(identifier: "en_US_POSIX")
                        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
                        format.dateFormat = "yyyy-MM-dd"
                        fields["date"] = .string(format.string(from: date))
                        format.dateFormat = "HH:mm"
                        fields["time"] = .string(format.string(from: date))
                    }
                    input["records"] = .array([.object(fields)])
                }
                let operation: CJ = .object(["action": .string(deleting ? "delete" : "commit"),
                                             "collection": .string("events")])
                _ = try data.perform(operation, input: .object(input), effects: deleting ? ["delete"] : ["update"],
                                     installation: installation)
                state.components.datasets[data.id] = data
                state.revise()
            }
        default: throw Invalid.event
        }
        return nil
    }
}
#endif
