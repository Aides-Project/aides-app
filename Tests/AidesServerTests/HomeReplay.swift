#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// These are calls to the host used by paired clients. Neither a real Home
/// view nor an OS notification center is opened by this test.
extension HomeReplayTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_REPLAY_INPUT"] != nil))
    func batch() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(filePath: try #require(env["AIDES_HOME_REPLAY_INPUT"]))
        let destination = URL(filePath: try #require(env["AIDES_HOME_REPLAY_OUTPUT"]))
        let bytes = try Data(contentsOf: source)
        let rows = bytes.split(separator: 10)
        guard !rows.isEmpty else { throw HomeReplay.Invalid.story }
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        var ids = Set<String>()
        var output = Data()
        for (index, row) in rows.enumerated() {
            do {
                let report = try await HomeReplay.run(Data(row))
                guard ids.insert(report.id).inserted else { throw HomeReplay.Invalid.story }
                output.append(try encoder.encode(report))
                output.append(10)
            } catch {
                Issue.record("Home replay failed at record \(index + 1)")
                throw error
            }
        }
        try output.write(to: destination, options: .withoutOverwriting)
    }
}

enum HomeReplay {
    enum Invalid: Error { case story, event, fixture, item, input }
    enum Fixture: String, Decodable { case empty, approval, calendar, accounts }
    enum Device: String, Codable { case owner, peer }

    struct Story: Decodable {
        let id: String
        let fixture: Fixture
        let localOnly: Bool?
        let events: [Event]
    }

    struct Event: Decodable {
        let op: String
        let device: Device?
        let save: String?
        let use: String?
        let index: Int?
        let seconds: Int?
        let time: String?
        let text: String?
        let language: String?
        let value: Bool?
        let kind: HomeAgentItem.Kind?
        let count: Int?

        func interval(default fallback: Int) throws -> TimeInterval {
            let number = seconds ?? fallback
            guard (0...31_536_000).contains(number) else { throw Invalid.input }
            return TimeInterval(number)
        }
    }

    struct Step: Encodable {
        let op: String
        let device: Device
        let at: Date
        var status = 200
        var snapshot: HomeAgentSnapshot?
        var granted: Bool?
        var peerGranted: Bool?
        var indexed = 0
        var revision = 0
        var chats = 0
        var messages = 0
        var runs = 0
        var calls = 0
        var nextCheck: Date?
        var claims = 0
        var elapsedMS = 0.0
    }

    struct Report: Encodable {
        let id: String
        var steps: [Step] = []
    }

    static func run(_ data: Data) async throws -> Report {
        let story = try JSONDecoder().decode(Story.self, from: data)
        guard !story.id.isEmpty, !story.events.isEmpty else { throw Invalid.story }
        let host = try await HomeReplayHost(story)
        defer { host.cleanup() }
        var service = host.service
        var now = Date.now
        var report = Report(id: story.id)
        var saved = [String: HomeAgentItem]()
        for event in story.events {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            let side = event.device ?? .owner
            let device = side == .owner ? host.owner : host.peer
            // A real proposal can commit across a second boundary. Never
            // inspect it with a clock predating the new receipt timestamp.
            now = max(now, .now)
            if event.op == "tick" { now.addTimeInterval(try event.interval(default: 0)) }
            var step = Step(op: event.op, device: side, at: now)
            do {
                switch event.op {
                case "snapshot":
                    let snapshot = try await service.homeSnapshot(device, now: now)
                    step.snapshot = snapshot
                    if let label = event.save {
                        let index = event.index ?? 0
                        guard snapshot.items.indices.contains(index), saved[label] == nil else { throw Invalid.item }
                        saved[label] = snapshot.items[index]
                    }
                case "tick":
                    try await service.homeTick(now: now)
                case "restart":
                    service = try await AidesService(host: service.host)
                    try await service.homeTick(now: now)
                case "revoke":
                    _ = try await service.revoke(side == .owner ? host.peer : host.owner, deviceID: device)
                case "wrongWorkspace":
                    let change = HomeAgentAction(workspaceID: UUID(), action: .clear)
                    step.snapshot = try await service.homeAction(change, device: device, now: now)
                case "propose", "deny", "noise", "link", "move", "moveOther", "cancelEvent",
                     "revokeCalendar", "fail", "recover", "failOther", "recoverOther":
                    try await host.change(event, on: service, device: device, now: now)
                default:
                    let item = try event.use.map { key in
                        guard let item = saved[key] else { throw Invalid.item }
                        return item
                    }
                    let action = try await Self.action(event, service: service, device: device, item: item, now: now)
                    if event.op == "race" {
                        guard side == .owner else { throw Invalid.event }
                        let active = service, time = now
                        async let first = active.homeClaim(action, device: host.owner, now: time)
                        async let second = active.homeClaim(action, device: host.peer, now: time)
                        let grants = try await (first, second)
                        step.granted = grants.0.granted
                        step.peerGranted = grants.1.granted
                    } else if action.action == .claim {
                        step.granted = try await service.homeClaim(action, device: device, now: now).granted
                    } else {
                        step.snapshot = try await service.homeAction(action, device: device, now: now)
                    }
                }
            } catch let rejection as AbortError where (400...499).contains(rejection.status.code) {
                // Rejected actions are observations, not runner failures.
                step.status = Int(rejection.status.code)
            }
            let elapsed = start.duration(to: .now).components
            step.elapsedMS = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            // Do not read a Home projection to discover whether the host had
            // already committed a change before the first snapshot.
            let state = await service.store.snapshot()
            step.revision = state.app.revision
            step.indexed = state.homeAgent?.entries.count ?? 0
            step.nextCheck = state.homeAgent?.nextCheck
            step.claims = state.homeAgent?.claims.count ?? 0
            step.chats = state.app.chats.count
            step.messages = state.app.chats.reduce(0) { $0 + $1.messages.count }
            step.runs = state.runs.count
            step.calls = state.context.calls.count
            report.steps.append(step)
        }
        return report
    }

    private static func action(_ event: Event, service: AidesService, device: UUID,
                               item: HomeAgentItem?, now: Date) async throws -> HomeAgentAction {
        guard let workspace = await service.store.snapshot().workspaceID else { throw Invalid.fixture }
        switch event.op {
        case "notify", "enable", "pause", "mute", "suggestions":
            var settings = try await service.homeSnapshot(device, now: now).settings
            let value = event.value ?? true
            switch event.op {
            case "notify": settings.notifications = value
            case "enable": settings.enabled = value
            case "suggestions": settings.suggestions = value
            case "pause": settings.pausedUntil = value ? now.addingTimeInterval(try event.interval(default: 3600)) : nil
            default:
                guard let kind = event.kind else { throw Invalid.input }
                if value { settings.muted.insert(kind) } else { settings.muted.remove(kind) }
            }
            var change = HomeAgentAction(workspaceID: workspace, action: .settings)
            change.settings = settings
            return change
        case "ask":
            guard let text = event.text else { throw Invalid.input }
            var question = HomeAgentAction(workspaceID: workspace, action: .ask, item: item)
            question.question = text
            question.language = event.language ?? "en"
            question.conversationID = UUID()
            return question
        case "clear":
            return HomeAgentAction(workspaceID: workspace, action: .clear)
        case "read", "open", "dismiss", "snooze", "resume", "follow", "unfollow", "claim", "delivered", "failed", "race":
            guard let item, let name = HomeAgentAction.Action(rawValue: event.op == "race" ? "claim" : event.op)
            else { throw Invalid.item }
            var change = HomeAgentAction(workspaceID: workspace, action: name, item: item)
            if name == .snooze || name == .follow { change.until = now.addingTimeInterval(try event.interval(default: 90)) }
            return change
        default: throw Invalid.event
        }
    }
}
#endif
