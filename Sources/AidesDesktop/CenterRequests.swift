import AidesCore
import Foundation

/// Coalesce visible consumers. Cancel queued and running work as soon as the
/// last consumer leaves. The App Server maintains its own bounded cache.
@MainActor
final class CenterRequests {
    private final class Request {
        var consumers = [UUID: CheckedContinuation<ComponentJSON?, Never>]()
        var task: Task<Void, Never>?
        let client: ComponentClient
        let payload: ComponentClient.Payload
        let current: @MainActor () -> Bool
        init(_ client: ComponentClient, _ payload: ComponentClient.Payload, current: @escaping @MainActor () -> Bool) {
            self.current = current
            self.client = client
            self.payload = payload
        }
    }

    private struct Slot: Hashable {
        let session: UUID
        let key: String
    }

    private var session = UUID()
    private var requests = [String: Request]()
    private var queue = [String]()
    private var active = Set<Slot>()

    func get(_ key: String, client: ComponentClient, payload: ComponentClient.Payload,
             current: @escaping @MainActor () -> Bool) async -> ComponentJSON? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let request = requests[key] {
                    request.consumers[id] = continuation
                } else {
                    let request = Request(client, payload, current: current)
                    request.consumers[id] = continuation
                    requests[key] = request
                    queue.append(key)
                    start()
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let request = self.requests[key], let consumer = request.consumers.removeValue(forKey: id) else { return }
                consumer.resume(returning: nil)
                if request.consumers.isEmpty {
                    request.task?.cancel()
                    self.requests[key] = nil
                    self.queue.removeAll { $0 == key }
                    self.start()
                }
            }
        }
    }

    private func start() {
        // A cancelled transport still owns its key until it returns. Let other
        // rows pass a waiting retry without exceeding the global slot limit.
        while active.count < 4,
              let index = queue.firstIndex(where: { !active.contains(Slot(session: session, key: $0)) }) {
            let key = queue.remove(at: index)
            guard let request = requests[key] else { continue }
            let slot = Slot(session: session, key: key)
            active.insert(slot)
            request.task = Task {
                defer {
                    active.remove(slot)
                    start()
                }
                let result = request.current() && !Task.isCancelled
                    ? try? await request.client.request("center", request.payload) : nil
                guard requests[key] === request else { return }
                requests[key] = nil
                for consumer in request.consumers.values { consumer.resume(returning: result) }
            }
        }
    }

    func cancel() {
        for request in requests.values {
            request.task?.cancel()
            for consumer in request.consumers.values { consumer.resume(returning: nil) }
        }
        requests.removeAll()
        queue.removeAll()
        // A new session may reuse keys while old transports still count toward the limit.
        session = UUID()
    }
}
