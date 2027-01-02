import AidesCore
import SwiftUI

/// A question can follow the approval of an operation on a different device.
/// Poll only the opaque identifiers. Never subscribe to the provider's text.
struct ServiceQuestion: Equatable {
    let id: UUID
    let operation: UUID
    let devices: DecisionDevices

    init?(_ state: ServiceApprovalState) {
        guard let id = state.promptID ?? state.prompt?.id,
              let operation = state.operationID ?? state.prompt?.operationID,
              state.prompt == nil || (state.prompt?.id == id && state.prompt?.operationID == operation)
        else { return nil }
        self.id = id
        self.operation = operation
        devices = DecisionDevices(origin: state.originDevice, executor: state.executionDevice, approver: state.approver)
    }
}

@MainActor @Observable
final class ServiceApprovalMonitor {
    private(set) var question: ServiceQuestion?
    private(set) var review: ServiceApprovalReview?
    private(set) var unavailable = false
    private var generation = UUID()

    func reset() {
        generation = UUID()
        review?.discard()
        review = nil
        question = nil
    }

    func refresh(current: @escaping () -> Bool,
                 lookup: () async throws -> ServiceApprovalState,
                 request: @escaping (UUID, ServiceApprovalAnswer?) async throws -> ServiceApprovalState) async -> Bool {
        guard current(), !Task.isCancelled else { reset(); return false }
        let start = generation
        do {
            let state = try await lookup()
            guard current(), start == generation, !Task.isCancelled else { return false }
            unavailable = false
            let next = ServiceQuestion(state)
            guard next != question else { return true }
            reset()
            guard let next else { return true }
            question = next
            review = ServiceApprovalReview(operationID: next.operation, current: { [weak self] in
                current() && self?.question == next
            }) { answer in
                if let answer, answer.id != next.id { throw ServerError.invalidResponse }
                let result = try await request(next.id, answer)
                if let detail = result.prompt {
                    guard detail.id == next.id, detail.operationID == next.operation,
                          result.promptID == nil || ServiceQuestion(result) == next else { throw ServerError.invalidResponse }
                }
                return result
            }
        } catch {
            guard current(), start == generation, !Task.isCancelled else { return false }
            reset()
            if case ServerError.response(404, _) = error { return false }
            unavailable = true
        }
        return true
    }
}

/// Multiple chat windows can display one run. Share a single, metadata-only
/// poll per authenticated session and run. Never store or broadcast prompt text.
@MainActor
final class PendingServiceQuestions {
    static let shared = PendingServiceQuestions()
    struct Key: Hashable { let session: ChatSession; let run: UUID }
    typealias Update = Result<ServiceApprovalState, ServerError>
    private struct Lease {
        var listeners: [UUID: AsyncStream<Update>.Continuation] = [:]
        var task: Task<Void, Never>?
    }
    private var leases: [Key: Lease] = [:]

    func watch(_ key: Key, client: ServerClient, receive: (Update) async -> Bool) async {
        await watch(key, read: {
            try await client.get(["tasks", key.run.uuidString, "service-approval"],
                                 query: [URLQueryItem(name: "pending", value: "1")])
        }, receive: receive)
    }

    func watch(_ key: Key, read: @escaping @MainActor () async throws -> ServiceApprovalState,
               receive: (Update) async -> Bool) async {
        let token = UUID()
        let (stream, listener) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(1))
        leases[key, default: Lease()].listeners[token] = listener
        defer {
            listener.finish()
            leases[key]?.listeners[token] = nil
            if leases[key]?.listeners.isEmpty == true {
                leases.removeValue(forKey: key)?.task?.cancel()
            }
        }
        if leases[key]?.task == nil {
            leases[key]?.task = Task {
                while !Task.isCancelled {
                    let update: Update
                    do {
                        let state = try await read()
                        var metadata = ServiceApprovalState(prompt: nil)
                        if let question = ServiceQuestion(state) {
                            metadata.promptID = question.id
                            metadata.operationID = question.operation
                            metadata.originDevice = question.devices.origin
                            metadata.executionDevice = question.devices.executor
                            metadata.approver = question.devices.approver
                        }
                        update = .success(metadata)
                    } catch {
                        update = .failure(error as? ServerError ?? .invalidResponse)
                    }
                    guard !Task.isCancelled, let lease = leases[key] else { return }
                    for observer in lease.listeners.values { observer.yield(update) }
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                }
            }
        }
        for await update in stream {
            guard !Task.isCancelled, await receive(update) else { break }
        }
    }
}

struct ServiceApprovalMonitorView: View {
    let workspace: Workspace
    let session: ChatSession
    let run: RunSummary
    @ViewState private var monitor = ServiceApprovalMonitor()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let review = monitor.review, let question = monitor.question {
                ServiceApprovalView(review: review, pending: question.id,
                    devices: question.devices.labels(in: workspace, reviewing: true))
                    .id(question.id)
            } else if monitor.unavailable {
                Text(L10n.text(ServiceApprovalReview.Notice.unavailable.label))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
        .onDisappear { monitor.reset() }
        .task {
            guard let client = try? workspace.authenticated() else { return }
            let route = ["tasks", run.id.uuidString, "service-approval"]
            let current = { [workspace, run, session] in
                ChatSession(workspace) == session &&
                workspace.state.tasks.contains { $0.id == run.id && $0.chatID == run.chatID &&
                    $0.inputMessageID == run.inputMessageID && $0.status == .running }
            }
            await PendingServiceQuestions.shared.watch(.init(session: session, run: run.id), client: client) { update in
                await monitor.refresh(current: current, lookup: { try update.get() }) { id, answer in
                    if let answer { return try await client.post(route, body: answer) }
                    return try await client.get(route, query: [URLQueryItem(name: "promptID", value: id.uuidString)])
                }
            }
        }
    }
}
