import AidesCore
import Foundation

/// Only the WebDAV client attaches this to a temporary Nextcloud file. The
/// provenance never round-trips through a component, a receipt or the network.
struct NextcloudDownload: Sendable {
    private let display: DataPurposeGrant

    // A fresh pairing may reuse the same device ID. Keep only an opaque
    // fingerprint of the initiator and execution host's current sessions.
    private let pairings: String

    private static func stamp(_ request: HostRequest, in state: ServerState) throws -> String {
        try state.requirePairedDevice(request.device)
        return try TaskBasis.fingerprint(state.tokenOwners.filter {
            $0.value == request.device || $0.value == request.target
        })
    }

    init(_ request: HostRequest, in state: ServerState) throws {
        guard request.profile == "nextcloud", request.binding.entry == "nextcloud",
              request.operation["id"] == .string("download"), request.caller == "view",
              request.capability == "service", request.action == "read",
              let grant = request.purposeGrant, grant.permits(.display, current: grant.sources)
        else { throw ComponentAdapterError.denied }
        display = grant.restricted(to: [.display])
        pairings = try Self.stamp(request, in: state)
    }

    /// The vault already matched device, installation, Area, binding generation,
    /// host and selector. Recompute the *download* policy too: it also pins the
    /// exact settings, account generation and connection lease, unlike file.create.
    func check(_ request: HostRequest, in state: ServerState) throws {
        let binding = request.binding
        guard try Self.stamp(request, in: state) == pairings,
              binding.entry == "nextcloud", request.caller == "view", request.capability == "file",
              request.localModel == nil, request.profile == nil,
              let resource = request.selector, request.settings["resources"] == .array([.string(resource)]),
              state.components.settings[binding.id] == request.settings,
              let package = state.installed?[binding.component], package.manifest.id == "webdav",
              let operations = package.definition(binding)?["operations"]?.list,
              operations.contains(request.operation), request.operation["resources"] == .array([.string("dav")]),
              request.operation["availability"] == .array([.string("view")]),
              let name = request.operation["id"]?.stringValue,
              request.settings["operations"]?.strings.contains(name) == true,
              let download = operations.first(where: { $0["id"] == .string("download") }),
              download["connection"] == .string("nextcloud"),
              download["resources"] == .array([.string("dav")]),
              download["availability"] == .array([.string("view")]),
              download["execution"]?["profile"]?["id"] == .string("nextcloud"),
              let live = try DataPurposePolicy.grant(for: download, binding: binding, state: state, resource: resource),
              display.permits(.display, current: live.sources), live.permits(.display, current: display.sources)
        else { throw ComponentAdapterError.denied }

        switch (request.action, name) {
        case ("preview", "preview"): break
        case ("create", "save"):
            guard ManualServiceCopy.permitted(live) else { throw ComponentAdapterError.denied }
        // Do not use a downloaded file as a local upload, transform or transfer.
        default: throw ComponentAdapterError.denied
        }
    }
}
