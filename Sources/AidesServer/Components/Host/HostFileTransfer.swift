import AidesCore
import Foundation
import Vapor

/// A paired reader gets a short-lived continuation of an actual file.read
/// invocation, never an independent grant to look up paths or start operations.
actor HostFileTransfer {
    static let shared = HostFileTransfer()
    private struct Lease {
        let request: HostRequest
        let handle: String
        let digest: String
        let scope: HostFileScope
        let expiry: ContinuousClock.Instant
    }
    private var leases = [String:Lease]()

    func begin(_ request: HostRequest, scope: HostFileScope, handle: String, digest: String) async throws -> String {
        guard request.capability == "file", request.action == "read", request.caller == "view",
              request.input["handle"] == .string(handle), request.input["transfer"] == .bool(true),
              request.device == scope.device else { throw ComponentAdapterError.denied }
        _ = try await HostFileVault.shared.resolve(handle, scope: scope, action: "transfer")
        try await request.check()
        leases = leases.filter { $0.value.expiry > .now }
        guard leases.count < 64 else { throw ComponentAdapterError.limit }
        let token = Host.token()
        leases[token] = Lease(request: request, handle: handle, digest: digest, scope: scope, expiry: .now + .seconds(120))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            await self?.expire(token)
        }
        return token
    }

    private func expire(_ token: String) { leases[token] = nil }

    func read(_ input: CJ, device: UUID, store: StateStore<ServerState>) async throws -> Data {
        guard let key = input["transfer"]?.stringValue, key.utf8.count == 64,
              let lease = leases[key], lease.expiry > .now, lease.scope.device == device,
              lease.request.store === store,
              input["host"] == nil || input["host"]?.uuid == lease.scope.target,
              let start = input["offset"]?.intValue, start >= 0,
              let count = input["count"]?.intValue, (0...(256 << 10)).contains(count)
        else { throw ComponentAdapterError.denied }
        let file = try await HostFileVault.shared.resolve(lease.handle, scope: lease.scope, action: "transfer")
        guard start <= file.size, count <= file.size - start else { throw ComponentAdapterError.invalid }
        let bytes = try await HostFiles.readRange(lease.request, handle: lease.handle, range: start..<(start + count))
        guard lease.expiry > .now, leases[key] != nil else { throw ComponentAdapterError.denied }
        return bytes
    }

    /// Check before opening a draft and consume once after the receiving Mac has verified it.
    /// The path and the local folder grant never leave the receiving device.
    func confirm(_ input: CJ, device: UUID, store: StateStore<ServerState>) async throws {
        guard let key = input["transfer"]?.stringValue, let lease = leases[key], lease.expiry > .now,
              lease.request.store === store, lease.scope.device == device,
              input["device"]?.uuid == device, input["host"]?.uuid == lease.scope.target,
              input["handle"] == .string(lease.handle), input["digest"] == .string(lease.digest)
        else { throw ComponentAdapterError.denied }
        let file = try await HostFileVault.shared.resolve(lease.handle, scope: lease.scope, action: "transfer")
        guard input["size"]?.intValue == file.size, input["name"]?.stringValue?.utf8.elementsEqual(file.name.utf8) == true
        else { throw ComponentAdapterError.denied }
        // A zero-length read still reopens the pinned source and checks the
        // active package, workspace, area, binding, host and paired caller.
        _ = try await HostFiles.readRange(lease.request, handle: lease.handle, range: file.size..<file.size)
        guard lease.expiry > .now, leases[key] != nil else { throw ComponentAdapterError.denied }
        if input["preflight"] == nil { leases[key] = nil }
        else if input["preflight"] != .bool(true) { throw ComponentAdapterError.denied }
    }
}

func registerHostFileTransfer(_ api: RoutesBuilder, service: AidesService) {
    registerFileCopy(api, service: service)
    api.on(.POST, "components", "file-confirm", body: .collect(maxSize: "2kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(CJ.self, request)
        do {
            try await HostFileTransfer.shared.confirm(input, device: device, store: service.store)
        } catch { throw Abort(.forbidden) }
        guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
        return try json(CJ.object([input["preflight"] == .bool(true) ? "checked" : "confirmed":.bool(true)]))
    }
    api.on(.POST, "components", "file-range", body: .collect(maxSize: "1kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(CJ.self, request)
        let bytes: Data
        do {
            bytes = try await HostFileTransfer.shared.read(input, device: device, store: service.store)
        } catch { throw Abort(.forbidden) }
        guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .contentType, value: "application/octet-stream")
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: "X-Aides-SHA256", value: ComponentAdapterHost.digest(bytes))
        return Response(status: .ok, headers: headers, body: .init(data: bytes))
    }
}
