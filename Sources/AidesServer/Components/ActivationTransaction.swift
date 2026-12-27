import AidesCore
import Foundation
import Vapor

/// Only the original paired session can recover an acknowledgment. The durable
/// record contains a fingerprint, never the request or a selection credential.
struct ActivationTransaction: Sendable {
    let request: CJ
    let device: UUID
    let workspace: UUID
    let installation: UUID
    let generation: UUID
    let area: UUID
    let revision: Int
    let id: UUID
    private let fingerprint: String
    private let lookupFingerprint: String
    private let sessionFingerprint: String
    private static let common = "action activationVersion workspaceID area installation generation version revision hostCapabilities presentationVersions intent"

    static func validateEnvelope(_ p: CJ) throws {
        let preview = p["action"] == .string("activationPreview")
        let lookup = p["action"] == .string("activationReceipt") && p["intent"] == nil
        try p.fields(common + (preview ? "" : " digest requestID"), "activation")
        guard p["activationVersion"] == .int(1), p["hostCapabilities"]?.objectValue != nil,
              lookup || p["intent"]?.objectValue != nil, let versions = p["presentationVersions"]?.arrayValue,
              !versions.isEmpty, versions.count <= 64, Set(versions.compactMap(\.intValue)).count == versions.count,
              let revision = p["revision"]?.intValue, revision >= 0, revision < Int.max else { throw Abort(.badRequest) }
    }

    init(_ p: CJ, device: UUID, in state: ServerState) throws {
        request = p
        self.device = device
        area = try p.identifier("area")
        workspace = try p.identifier("workspaceID")
        installation = try p.identifier("installation")
        generation = try p.identifier("generation")
        id = try p.identifier("requestID")
        guard let version = p["revision"]?.intValue, version >= 0, version < Int.max,
              let digest = p["digest"]?.stringValue, !digest.isEmpty, digest.utf8.count <= 128
        else { throw Abort(.badRequest) }
        revision = version
        guard workspace == state.workspaceID else { throw Abort(.conflict) }
        var fields = p.objectValue ?? [:]
        fields["action"] = nil
        fields["device"] = .id(device)
        sessionFingerprint = try Self.session(device, in: state)
        fields["session"] = .string(sessionFingerprint)
        fingerprint = try TaskBasis.fingerprint(fields)
        // A restarted client has only the reviewed digest and request identity.
        // Never require saving an OAuth selection, a short-lived resource ticket
        // or a user configuration in order to recover an acknowledgement.
        fields["intent"] = nil
        fields["presentationVersions"] = nil
        fields["hostCapabilities"] = nil
        lookupFingerprint = try TaskBasis.fingerprint(fields)
    }

    private static func session(_ device: UUID, in state: ServerState) throws -> String {
        try TaskBasis.fingerprint(state.tokenOwners.filter { $0.value == device })
    }

    /// Called before the ordinary revision check and again after a competing write.
    func receipt(in state: ServerState) throws -> CJ? {
        try state.requirePairedDevice(device)
        guard workspace == state.workspaceID, try Self.session(device, in:state) == sessionFingerprint else { throw Abort(.conflict) }
        guard let saved = state.components.activationReceipts?[id] else { return nil }
        let lookup = request["action"] == .string("activationReceipt") && request["intent"] == nil
        let matches = lookup ? saved["lookup"] == .string(lookupFingerprint) : saved["fingerprint"] == .string(fingerprint)
        guard matches, let result = saved["result"],
              result["requestID"] == .id(id), result["area"] == .id(area),
              result["installation"] == .id(installation), result["generation"] == .id(generation),
              state.installed?[installation.uuidString]?.generation == generation,
              saved["epoch"] == state.componentEpoch(installation.uuidString, in: area).map(CJ.id)
        else { throw Abort(.conflict) }
        try state.requireMember(installation.uuidString, in: area)
        for row in result["bindings"]?.list ?? [] {
            guard let binding = state.bindings?.first(where: { $0.id == row["id"]?.uuid }),
                  binding.version == row["version"]?.intValue, binding.area == area,
                  binding.component == installation.uuidString, state.bindingInTime(binding.id)
            else { throw Abort(.conflict) }
            if row["change"] != .string("disabled") { _ = try state.activeBinding(binding.id) }
        }
        return result
    }

    func review(in state: ServerState, registry: ComponentRegistry) throws -> CJ {
        guard revision == state.contextRevision else { throw Abort(.conflict) }
        let preview = try state.activationPreview(request, registry: registry, device: device)
        guard preview["digest"] == request["digest"], let entries = preview["entries"]?.arrayValue else {
            throw Abort(.conflict, reason: "Component setup changed. Review the current settings again.")
        }
        for (entry, raw) in request["intent"]?["sources"]?.objectValue ?? [:] {
            let sources = entries.filter { $0["kind"] == .string("connector") && $0["entry"] == .string(entry) }
            guard sources.count == 1, let source = sources.first, source["status"] == .string("ready"),
                  let operations = source["operations"]?.strings, !operations.isEmpty,
                  Set(operations) == Set(raw["operations"]?.strings ?? [])
            else { throw Abort(.conflict) }
        }
        return preview
    }

    func persist(_ result: CJ, in state: inout ServerState) {
        var records = state.components.activationReceipts ?? [:]
        // Once evicted, an old request still fails the revision check.
        if records.count >= 512, let oldest = records.min(by: {
            ($0.value["result"]?["revision"]?.intValue ?? 0) < ($1.value["result"]?["revision"]?.intValue ?? 0)
        }) { records[oldest.key] = nil }
        var row: [String:CJ] = ["installation":.id(installation), "result":result, "fingerprint":.string(fingerprint)]
        row["lookup"] = .string(lookupFingerprint)
        row["epoch"] = state.componentEpoch(installation.uuidString, in: area).map(CJ.id)
        records[id] = .object(row)
        state.components.activationReceipts = records
    }

    #if DEBUG
    @TaskLocal static var failure: (@Sendable (String) throws -> Void)?
    #endif

    static func checkpoint(_ step: String) throws {
        try Task.checkCancellation()
        #if DEBUG
        try failure?(step)
        #endif
    }
}
