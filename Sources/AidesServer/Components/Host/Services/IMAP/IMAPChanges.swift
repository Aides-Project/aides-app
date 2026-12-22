import os
import AidesCore
import Foundation

enum IMAPFlag: Sendable {
    case seen, starred

    func value(in message: IMAPMessage) -> Bool {
        switch self {
        case .seen: message.seen
        case .starred: message.starred
        }
    }
}

extension IMAPClient {
    /// Recover only by observing the postcondition, never by redispatch.
    /// The session stays dispatched until the gateway records the receipt.
    func change(_ work: @escaping @Sendable (IMAPWire) async throws -> IMAPMessage,
                reconcile: @escaping @Sendable (IMAPWire) async throws -> IMAPMessage?) async throws -> IMAPMessage {
        guard !session.possibleMutation else { throw ComponentAdapterError.denied }
        do {
            return try await connected(work)
        } catch {
            guard session.possibleMutation else { throw error }
            if let confirmed = try? await connected(reconcile) { return confirmed }
            session.uncertainSpecializedMutation()
            throw ComponentAdapterError.unknown
        }
    }

    func setFlag(_ ref: IMAPReference, version: String, flag: IMAPFlag, enabled: Bool) async throws -> IMAPMessage {
        try require("mail.organize")
        guard session.route.action == "update", session.route.operation == "change"
        else { throw ComponentAdapterError.denied }
        return try await change { wire in
            try await wire.select(ref.folder, validity: ref.validity, writing: true)
            let item = try await wire.checked(ref, namespace: namespace, version: version)
            if flag.value(in: item) == enabled { return item }
            try await wire.setFlag(ref, flag: flag, enabled: enabled)
            let updated = try await wire.checked(ref, namespace: namespace)
            guard flag.value(in: updated) == enabled else { throw ComponentAdapterError.unknown }
            return updated
        } reconcile: { wire in
            try await wire.select(ref.folder, validity: ref.validity)
            let item = try await wire.checked(ref, namespace: namespace)
            return flag.value(in: item) == enabled ? item : nil
        }
    }
}

extension IMAPClient {
    func move(_ ref: IMAPReference, version: String, destination: String) async throws -> IMAPMessage {
        let trash = session.route.operation == "trash"
        try require(trash ? "mail.trash" : "mail.organize")
        guard session.route.action == "update", trash || session.route.operation == "change",
              ref.folder != destination else { throw ComponentAdapterError.denied }
        // Never infer success from an expunge notification. A verified MOVE
        // needs the exact COPYUID mapping and a fresh read of both folders.
        let proof = OSAllocatedUnfairLock<(IMAPMessage, IMAPReference)?>(initialState: nil)
        let confirm: @Sendable (IMAPWire) async throws -> IMAPMessage? = { wire in
            guard let (original, target) = proof.withLock({ $0 }) else { return nil }
            try await wire.select(ref.folder, validity: ref.validity)
            guard try await wire.fetch([ref], namespace: namespace).isEmpty else { return nil }
            try await wire.select(target.folder, validity: target.validity)
            let item = try await wire.checked(target, namespace: namespace)
            guard item.size == original.size, item.headers == original.headers else { return nil }
            return item
        }
        return try await change { wire in
            let boxes = try await wire.folders()
            guard let folder = boxes.first(where: { $0.name.utf8.elementsEqual(destination.utf8) }),
                  (folder.role == "trash") == trash else { throw ComponentAdapterError.denied }
            // Without a server-identified Trash folder an arbitrary MOVE
            // could bypass the separate trash permission.
            guard folder.role != nil || boxes.contains(where: { $0.role == "trash" })
            else { throw ComponentAdapterError.unavailable }
            let validity = try await wire.select(destination)
            try await wire.select(ref.folder, validity: ref.validity, writing: true)
            let item = try await wire.checked(ref, namespace: namespace, version: version)
            let target = try await wire.move(ref, destination: destination, validity: validity)
            proof.withLock { $0 = (item, target) }
            guard let confirmed = try await confirm(wire) else { throw ComponentAdapterError.unknown }
            return confirmed
        } reconcile: { wire in
            try await confirm(wire)
        }
    }
}
