import Foundation

extension RemoteEditJob {
    package func replacingPayload(_ payload: Data) -> Self {
        .init(id: id, workspace: workspace, area: area, project: project, requester: requester,
              selection: selection, binding: binding, payload: payload)
    }
}

/// Keep transport frames outside both the desktop executor and local pipe.
/// Each exchange uses the same session-checked request closure. A lost
/// response is never retried as a new job, permit or delivery.
package enum RemoteEditTransfer {
    package static let limit = RemoteEditFragment.limit

    @MainActor
    package static func exchange(_ call: RemoteEditCall, target: UUID,
                                 send: @MainActor (RemoteEditCall) async throws -> RemoteEditReply)
        async throws -> RemoteEditReply {
        typealias Part = RemoteEditFragment
        try Task.checkCancellation()
        if case .deliver(let job, let data?) = call, data.count > Part.size {
            let source = try Part.Source(job: job, data: data)
            var offset = 0
            while offset < data.count {
                try Task.checkCancellation()
                let part = try source.fragment(at: offset)
                let reply = try await send(.upload(part))
                offset += part.bytes.count
                if offset == data.count {
                    guard reply == .accepted(job) else { throw Part.Failure.invalidTransfer }
                    return reply
                }
                guard reply == .progress(job, offset) else { throw Part.Failure.invalidTransfer }
            }
            throw Part.Failure.invalidTransfer
        }

        let reply = try await send(call)
        if case .job(let job) = reply, job.payload.count > Part.size { throw Part.Failure.invalidTransfer }
        guard case .start(let job, let first) = reply else { return reply }
        guard case .inventory(let workspace, _, _) = call, job.workspace == workspace,
              job.binding.target == target, job.payload.isEmpty else { throw Part.Failure.invalidTransfer }
        var receiver = try Part.Receiver(first, job: job.id)
        while receiver.offset < receiver.total {
            try Task.checkCancellation()
            guard case .fragment(let part) = try await send(.fetch(job.id, receiver.offset)) else {
                throw Part.Failure.invalidTransfer
            }
            if let payload = try receiver.append(part) {
                return .job(job.replacingPayload(payload))
            }
        }
        throw Part.Failure.invalidTransfer
    }
}
