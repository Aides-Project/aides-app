import AidesCore
import Foundation
import os

extension IMAPClient {
    private func draftID(_ mime: Data) throws -> String {
        try require("mail.draft")
        guard session.request.caller == "view" else { throw ComponentAdapterError.denied }
        guard (1...(12 << 20)).contains(mime.count) else { throw ComponentAdapterError.limit }
        guard mime.range(of: Data("\r\n\r\n".utf8)) != nil, !mime.contains(0),
              mime.suffix(2) == Data("\r\n".utf8), let id = IMAPMessage.messageID(mime)
        else { throw ComponentAdapterError.invalid }
        var previous: UInt8?
        for byte in mime {
            if (previous == 13) != (byte == 10) { throw ComponentAdapterError.invalid }
            previous = byte
        }
        return id
    }

    /// Only host-built MIME, one new draft, no replacement or deletion. A
    /// caller recovering after a restart must call reconcileDraft instead.
    func appendDraft(folder: String, mime: Data) async throws -> IMAPMessage {
        let id = try draftID(mime)
        guard session.route.operation == "draft", session.route.action == "create"
        else { throw ComponentAdapterError.denied }
        let generation = OSAllocatedUnfairLock<UInt32?>(initialState: nil)
        return try await change { wire in
            let validity = try await wire.draftFolder(folder)
            guard try await wire.matches(id).isEmpty else { throw ComponentAdapterError.conflict }
            generation.withLock { $0 = validity }
            let ref = try await wire.append(folder, validity: validity, mime: mime)
            try await wire.select(folder, validity: validity)
            let item = try await wire.checked(ref, namespace: namespace)
            guard item.draft, try await wire.body(item, namespace: namespace) == mime
            else { throw ComponentAdapterError.unknown }
            return item
        } reconcile: { wire in
            guard let validity = generation.withLock({ $0 }) else { return nil }
            return try await verifyDraft(wire, folder: folder, validity: validity, id: id, mime: mime)
        }
    }

    func reconcileDraft(folder: String, mime: Data) async throws -> IMAPMessage? {
        let id = try draftID(mime)
        return try await connected { wire in
            try await verifyDraft(wire, folder: folder, validity: nil, id: id, mime: mime)
        }
    }

    private func verifyDraft(_ wire: IMAPWire, folder: String, validity: UInt32?, id: String,
                             mime: Data) async throws -> IMAPMessage? {
        let current = try await wire.draftFolder(folder, validity: validity)
        let matches = try await wire.matches(id)
        guard matches.count == 1 else { return nil }
        let ref = IMAPReference(folder: folder, validity: current, uid: matches[0])
        let item = try await wire.checked(ref, namespace: namespace)
        guard item.draft, item.size == mime.count, IMAPMessage.messageID(item.headers) == id,
              try await wire.body(item, namespace: namespace) == mime else { return nil }
        return item
    }
}
