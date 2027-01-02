import AidesCore
@testable import AidesServer
import Foundation
import Vapor

/// Test-only verification of per-call receipts. No HTTP route registers
/// these selectors and none of this payload is part of the app protocol.
struct FrameInspectionQuery: Sendable {
    let task: UUID
    var call: UUID?
    var revision: UUID?
    var originals: Int?
    var page = 0
}

extension AidesService {
    func inspectFrame(in chat: UUID, client: PairingResult, query: FrameInspectionQuery) async throws -> InspectedContextFrame {
        guard client.token.utf8.count == 64 else { throw Abort(.unauthorized) }
        let credential = Host.digest(client.token)
        let device = client.deviceID
        return try await store.inspect { state, _ in
            guard let workspace = state.workspaceID else { throw Abort(.unauthorized) }
            let session = WorkspaceSession(workspace: workspace, device: device, credential: credential)
            try session.validate(in: state)
            let result = try state.contextPage(chatID: chat, device: device, query: query)
            let data = try AppJSON.encoder().encode(result)
            return try AppJSON.decoder().decode(InspectedContextFrame.self, from: data)
        }
    }
}

struct InspectedContextFrame: Codable, Sendable, Equatable {
    static let version = 1
    let format: Int
    let workspaceID: UUID
    let chatID: UUID
    let taskID: UUID
    let originID: UUID
    let modelID: UUID
    let callID: UUID
    let revision: UUID
    let sentAt: Date
    /// Shortest remaining lifetime of a time-limited source on the host.
    /// Measure from the start of this read, including sleep and transit.
    let validForMilliseconds: Int?
    /// One-based chronological position among the document-bearing calls.
    let ordinal: Int
    let earlier: UUID?
    let later: UUID?
    /// Nil for the document, otherwise the zero-based summary section whose
    /// originals the user opened. Both views have independent page numbers.
    let originals: Int?
    let page: Int
    let pageCount: Int
    let sections: [Section]

    struct Section: Codable, Sendable, Equatable, Identifiable {
        typealias Detail = ContextDocumentView.Section.Detail
        enum State: String, Codable, Sendable {
            case retained, available, unavailable, original
        }

        /// Section numbers survive pagination. Message IDs only link back
        /// to visible messages in the very same conversation.
        let id: Int
        let kind: ContextKind
        let state: State
        let detail: Detail?
        /// A missing body does not establish whether the model saw it.
        let sentWhenUnavailable: Bool?
        let role: MessageRole?
        let messageID: UUID?
        let date: Date?
        let text: String?
        let summarized: Bool
        let hasOriginals: Bool
        let continued: Bool

        init(id: Int, kind: ContextKind, state: State, role: MessageRole? = nil,
                     messageID: UUID? = nil, date: Date? = nil, text: String? = nil,
                     summarized: Bool = false, hasOriginals: Bool = false, continued: Bool = false,
                     detail: Detail? = nil, sentWhenUnavailable: Bool? = nil) {
            self.id = id
            self.kind = kind
            self.state = state
            self.detail = detail
            self.sentWhenUnavailable = sentWhenUnavailable
            self.role = role
            self.messageID = messageID
            self.date = date
            self.text = text
            self.summarized = summarized
            self.hasOriginals = hasOriginals
            self.continued = continued
        }
    }

    init(workspaceID: UUID, chatID: UUID, taskID: UUID, originID: UUID, modelID: UUID,
                 callID: UUID, revision: UUID, sentAt: Date, ordinal: Int, earlier: UUID? = nil,
                 later: UUID? = nil, originals: Int? = nil, page: Int = 0, pageCount: Int = 1,
                 sections: [Section], validForMilliseconds: Int? = nil) {
        format = Self.version
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.taskID = taskID
        self.originID = originID
        self.modelID = modelID
        self.callID = callID
        self.revision = revision
        self.sentAt = sentAt
        self.validForMilliseconds = validForMilliseconds
        self.ordinal = ordinal
        self.earlier = earlier
        self.later = later
        self.originals = originals
        self.page = page
        self.pageCount = pageCount
        self.sections = sections
    }
}

extension ServerState {
    func contextPage(chatID: UUID, device: UUID, query: FrameInspectionQuery) throws -> InspectedContextFrame {
        try requirePairedDevice(device)
        guard query.page >= 0, query.revision == nil || query.call != nil,
              (query.page == 0 && query.originals == nil) || query.revision != nil else { throw Abort(.badRequest) }
        guard let chat = app.chats.first(where: { $0.id == chatID }),
              let pin = context.requests[query.task], pin.scope.chatID == chatID,
              pin.documentSequence != nil else { throw Abort(.notFound) }
        guard let workspaceID, workspaceID == pin.scope.workspaceID, chat.archivedAt == nil,
              chat.modelID == pin.modelID else { throw Abort(.forbidden) }

        let order: [UUID]
        do { order = try contextDocumentCalls(for: query.task, device: device) }
        catch { throw Abort(.forbidden) }
        guard let call = query.call ?? order.last, let index = order.firstIndex(of: call),
              let record = context.calls[call], record.taskID == query.task, record.modelID == pin.modelID,
              record.attemptID == pin.attemptID, let sent = record.dispatchedAt else { throw Abort(.notFound) }

        let view: ContextDocumentView
        do { view = try contextDocument(for: query.task, device: device, call: call) }
        catch { throw Abort(.forbidden) }
        guard view.taskID == query.task, view.callID == call,
              query.revision == nil || query.revision == view.revision else { throw Abort(.conflict) }

        let page = try ContextDocumentPages(view.sections, chat: chat, page: query.page,
                                            originals: query.originals)
        // Never round up or allow a source that expired during reconstruction.
        let lifetime = try view.expiresAt.map { expiry in
            guard let millis = Int(exactly: (expiry.timeIntervalSinceNow * 1000).rounded(.down)),
                  millis > 0 else { throw Abort(.conflict) }
            return millis
        }
        return InspectedContextFrame(workspaceID: workspaceID, chatID: chatID, taskID: query.task,
            originID: pin.origin, modelID: record.modelID, callID: call, revision: view.revision,
            sentAt: sent, ordinal: index + 1, earlier: index == 0 ? nil : order[index - 1],
            later: index + 1 < order.count ? order[index + 1] : nil, originals: query.originals,
            page: query.page, pageCount: page.count, sections: page.items, validForMilliseconds: lifetime)
    }
}

/// Bound each response, not the number of pages. A long paragraph is split
/// at Character boundaries. A single unusually long grapheme may span pages,
/// but a Unicode scalar is never split or reconstructed with a replacement.
struct ContextDocumentPages {
    typealias Row = InspectedContextFrame.Section
    private static let bytes = 16 * 1024
    private static let rows = 48
    private(set) var count = 1
    private(set) var items: [Row] = []
    private var used = 0
    private var rows = 0
    private let wanted: Int

    init(_ sections: [ContextDocumentView.Section], chat: Chat, page: Int, originals: Int?) throws {
        wanted = page
        // Use the chat solely to verify location links. Never expand an
        // excerpt to a full message or serialize a Message or SourceLocation.
        var messages: [UUID: Message] = [:]
        var duplicates = Set<UUID>()
        for message in chat.messages {
            if messages.updateValue(message, forKey: message.id) != nil { duplicates.insert(message.id) }
        }
        func target(_ id: UUID, text: String) -> Message? {
            guard !duplicates.contains(id), let m = messages[id], m.role != .system, m.handoff == nil,
                  m.privateReplyExpiry == nil, m.notificationKind == nil,
                  m.text.utf8.elementsEqual(text.utf8) else { return nil }
            return m
        }
        if let originals {
            guard sections.indices.contains(originals) else { throw Abort(.conflict) }
            let section = sections[originals]
            guard section.summarized, section.text != nil, !section.originals.isEmpty else { throw Abort(.conflict) }
            for (index, original) in section.originals.enumerated() {
                guard let m = target(original.id, text: original.text), original.role == m.role,
                      HistoryClassification.level(m.text) == .ordinary else { throw Abort(.conflict) }
                append(.init(id: index, kind: .history, state: .original, role: m.role,
                             messageID: m.id, date: m.createdAt, text: m.text))
            }
        } else {
            for (index, section) in sections.enumerated() {
                guard let text = section.text else {
                    append(.init(id: index, kind: section.kind, state: .unavailable,
                                 detail: section.detail, sentWhenUnavailable: section.loaded ? true : nil))
                    continue
                }
                let location = section.sources.count == 1 && !section.summarized ? section.sources.first : nil
                let message = location.flatMap { target($0.id, text: text) }
                append(.init(id: index, kind: section.kind, state: section.loaded ? .retained : .available,
                             role: message?.role ?? section.role, messageID: message?.id, date: message?.createdAt,
                             text: text, summarized: section.summarized,
                             hasOriginals: section.summarized && !section.originals.isEmpty, detail: section.detail))
            }
        }
        guard (0..<count).contains(page) else { throw Abort(.conflict) }
    }

    private mutating func append(_ row: Row) {
        let text = row.text ?? ""
        var start = text.startIndex
        repeat {
            if rows >= Self.rows || (rows > 0 && used + text.utf8.count > Self.bytes) {
                count += 1
                rows = 0
                used = 0
            }
            let remaining = text.utf8[start...]
            let end: String.Index
            if remaining.count <= Self.bytes {
                end = text.endIndex
            } else {
                var cut = remaining.index(start, offsetBy: Self.bytes)
                while cut.samePosition(in: text.unicodeScalars) == nil {
                    cut = remaining.index(before: cut)
                }
                // Never give String.index(before:) a partial UTF-8 scalar.
                // Prefer a whole grapheme. Limit backtracking on a pathological
                // combining sequence and preserve every scalar in that case.
                var boundary = cut
                for _ in 0..<64 {
                    if String.Index(boundary, within: text) != nil { break }
                    boundary = text.unicodeScalars.index(before: boundary)
                }
                end = String.Index(boundary, within: text) ?? cut
            }
            if count - 1 == wanted {
                let part = row.text == nil ? nil : String(text.unicodeScalars[start..<end])
                items.append(.init(id: row.id, kind: row.kind, state: row.state, role: row.role,
                                   messageID: row.messageID, date: row.date, text: part,
                                   summarized: row.summarized, hasOriginals: row.hasOriginals,
                                   continued: start != text.startIndex, detail: row.detail,
                                   sentWhenUnavailable: row.sentWhenUnavailable))
            }
            rows += 1
            used += remaining.distance(from: start, to: end)
            start = end
        } while start < text.endIndex
    }
}
