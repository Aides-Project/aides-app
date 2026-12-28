#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Vapor
@testable import AidesServer

/// Synthetic jobs use the same accepted input, device scope, reply queue and
/// commit path as an ordinary chat. There is no worker or provider process.
enum HomeReplayTasks {
    typealias Invalid = HomeReplay.Invalid

    struct Seed: Decodable {
        let id: String
        let title: String
        let device: HomeReplay.Device?
        let target: HomeReplay.Device?
        let status: WorkStatus?

        // A single worker must finish or interrupt earlier runs before it
        // can leave one running and a backlog queued.
        var phase: Int {
            switch status ?? .queued {
            case .queued: 2
            case .running: 1
            default: 0
            }
        }
    }

    static func seed(_ seeds: [Seed], on service: AidesService, owner: UUID, peer: UUID) async throws -> [String: UUID] {
        guard !seeds.isEmpty, Set(seeds.map(\.id)).count == seeds.count,
              seeds.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              seeds.filter({ $0.status == .running }).count <= 1 else { throw Invalid.input }
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        try await service.store.update { state in
            var board = DeviceBoard()
            board.host = owner
            var host = DeviceProfile(owner, alias: "Studio", enabled: false)
            host.verifiedHost = true
            board.profiles = [host, DeviceProfile(peer, alias: "MacBook", enabled: false)]
            board.aliases = [DeviceAlias(owner, value: "Studio"), DeviceAlias(peer, value: "MacBook")]
            state.devices = board
            state.app.models = [model]
            state.revise()
        }
        var ids: [String: UUID] = [:]
        for seed in seeds.sorted(by: { $0.phase < $1.phase }) {
            try Task.checkCancellation()
            let device = seed.device == .peer ? peer : owner
            let target = seed.target.map { $0 == .peer ? peer : owner }
            let chat = UUID()
            _ = try await service.createChat(.init(title: seed.title, role: .task, projectID: nil, areaID: nil,
                                                   id: chat), deviceID: device)
            let input = NewMessage(text: "Private replay question", modelID: model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil, targetDevice: target)
            let app = try await service.message(in: chat, input: input, deviceID: device)
            guard let task = app.tasks.first(where: { $0.chatID == chat })?.id else { throw Invalid.fixture }
            ids[seed.id] = task
            let status = seed.status ?? .queued
            switch status {
            case .queued: continue
            case .cancelled: _ = try await service.cancelTask(task, deviceID: device)
            case .running, .completed, .failed, .waiting:
                try await start(task, on: service, device: device)
                if status != .running { try await finish(task, as: status, on: service, device: device) }
            case .scheduled, .waitingApproval: throw Invalid.input
            }
        }
        return ids
    }

    static func change(_ op: String, task: UUID, on service: AidesService, device: UUID, value: Bool?) async throws {
        switch op {
        case "cancelTask": _ = try await service.cancelTask(task, deviceID: device)
        case "resumeTask": _ = try await service.resumeTask(task, deviceID: device)
        case "archiveTaskChat":
            let state = await service.store.snapshot()
            guard let index = state.homeRunOffset(task) else { throw Invalid.fixture }
            _ = try await service.archive(id: state.runs[index].chatID, report: nil, deviceID: device)
        case "pauseTaskSource":
            try await service.store.update { state in
                guard let index = state.homeRunOffset(task) else { throw Invalid.fixture }
                let scope = ContextScope.chat(state.runs[index].chatID)
                try state.editMemory(.init(state.contextRevision ?? 0, .automatic(scope, !(value ?? true))), device: device)
            }
        case "excludeTask":
            try await service.store.update { state in
                guard let offset = state.homeRunOffset(task) else { throw Invalid.fixture }
                let source = state.runs[offset].inputMessageID
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(source, value ?? true)), device: device)
            }
        case "startTask": try await start(task, on: service, device: device)
        case "completeTask": try await finish(task, as: .completed, on: service, device: device)
        case "waitTask": try await finish(task, as: .waiting, on: service, device: device)
        case "failTask": try await finish(task, as: .failed, on: service, device: device)
        default: throw Invalid.event
        }
    }

    private static func start(_ id: UUID, on service: AidesService, device: UUID) async throws {
        try await service.store.update { state in
            try state.requirePairedDevice(device)
            guard let next = state.claimableReply, state.runs[next].id == id,
                  try state.claimReply()?.run.id == id else { throw Abort(.conflict) }
        }
    }

    private static func finish(_ id: UUID, as status: WorkStatus, on service: AidesService, device: UUID) async throws {
        try await service.store.update { state in
            try state.requirePairedDevice(device)
            guard let workspace = state.workspaceID, let offset = state.homeRunOffset(id),
                  state.runs[offset].status == .running, let attempt = state.attemptID(for: id),
                  let model = state.app.models.first(where: { $0.id == state.runs[offset].modelID && $0.kind == .mock })
            else { throw Abort(.conflict) }
            let claim = ClaimedReply(owner: .init(workspaceID: workspace, taskID: id, attemptID: attempt),
                                     run: state.runs[offset], reviewModelID: state.app.settings.reviewModelID)
            if status == .completed {
                let result = CallResult(id: UUID(), output: .init(text: "Private replay answer",
                                                                  inputTokens: nil, outputTokens: nil))
                try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
                state.context.calls[result.id]?.dispatchedAt = .now
                try state.completeReply(claim, model: model, result: result, trace: .init())
            } else {
                try state.stopReply(claim, status: status, reason: "Private replay interruption")
            }
        }
    }
}
#endif
