import AidesCore
import Foundation

extension ComponentChatCard {
    var endpoint: [String] { ["chat", task.uuidString, "cards", id.uuidString] }

    func accepts(task: UUID, locator: UUID, privateUntil: Date?, now: Date = .now) -> Bool {
        guard self.task == task, id == locator, expires.map({ $0 > now }) ?? true,
              (1...12).contains(fields.count), Set(fields).count == fields.count, rows.count <= 48,
              ["list", "table", "chart", "text"].contains(layout),
              rows.allSatisfy({ row in
                  row.allSatisfy { key, value in
                      fields.contains(key) && value.arrayValue == nil && value.objectValue == nil && value != .null
                  }
              }) else { return false }
        if let reading {
            guard privateUntil == nil, expires != nil, action == nil, !partial, layout == "list",
                  fields == ["items.title", "items.language", "items.progress", "items.updated"],
                  rows.count <= 3, rows.count == reading.pins.count,
                  reading.pins.allSatisfy({ pin in
                      guard let pin else { return true }
                      return page != nil && reading.operation?.isEmpty == false && Data(base64Encoded: pin)?.count == 32
                  }),
                  rows.allSatisfy({ row in
                      row.count == 4 && row["items.title"]?.stringValue?.isEmpty == false &&
                      row["items.language"]?.stringValue != nil && row["items.updated"]?.stringValue != nil &&
                      (1...99).contains(row["items.progress"]?.intValue ?? 0)
                  }) else { return false }
        }
        if let privateUntil {
            guard let expires, expires <= privateUntil, privateUntil > now, page == nil, action == nil else { return false }
        }
        return true
    }

    func readingPin(at index: Int) -> String? {
        guard let reading, reading.pins.indices.contains(index) else { return nil }
        return reading.pins[index]
    }

    func canComplete(_ index: Int) -> Bool {
        reading == nil && action?.isEmpty == false && page != nil && !partial && serviceStatus == nil && expires == nil &&
            rows.indices.contains(index) && rows[index]["items.status"] == .string("open")
    }

    func order(by key: String?, descending: Bool) -> [Int] {
        guard let key, fields.contains(key) else { return Array(rows.indices) }
        return rows.indices.sorted { a,b in
            guard let left = rows[a][key] else { return false }
            guard let right = rows[b][key] else { return true }
            if case let .number(x) = left, case let .number(y) = right { return descending ? x > y : x < y }
            let result = left.printable.localizedStandardCompare(right.printable)
            return result == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    func matches(_ page: ComponentJSON) -> Bool {
        self.page?.uuidString == page.fieldID && page.text("kind") == "view" && page.flag("enabled")
            && page.text("installation") == installation.uuidString && page.text("connector") == binding.uuidString
    }
}

/// Keep identity stable throughout one decision. The payload cannot carry a
/// model-supplied record identifier, edited fields or arbitrary action name.
struct ChatCardGesture: Identifiable, Equatable, Sendable {
    let id = UUID()
    let deadline = Date.now.addingTimeInterval(300)
    let index: Int

    enum Phase: Equatable {
        case review, confirm(String), deny(String), receipt
    }

    func body(_ phase: Phase) -> ComponentJSON {
        var payload: [String:ComponentJSON] = ["requestID":.string(id.uuidString), "index":.number(Double(index))]
        switch phase {
        case .review: payload["phase"] = .string("review")
        case .receipt: payload["phase"] = .string("receipt")
        case .confirm(let digest), .deny(let digest):
            payload["phase"] = .string(phase == .confirm(digest) ? "confirm" : "deny")
            payload["reviewDigest"] = .string(digest)
        }
        return .object(payload)
    }

    /// Losing a response is never evidence that a mutation failed. Only
    /// query its existing receipt, even when the lookup itself fails.
    @MainActor func send(_ phase: Phase, request: (ComponentJSON) async throws -> ComponentJSON) async throws -> ComponentJSON {
        do { return try await request(body(phase)) }
        catch let ServerError.response(code, message) where [401,403,404,409].contains(code) {
            throw ServerError.response(status:code,message:message)
        } catch {
            try Task.checkCancellation()
            guard phase != .receipt else { throw error }
            // A lookup conflict after a lost POST is also uncertain. It
            // does not prove whether the original action was committed.
            return (try? await request(body(.receipt))) ?? .null
        }
    }
}

struct ChatCardReview: Identifiable {
    let gesture: ChatCardGesture
    let reply: ComponentJSON
    let digest: String
    var id: UUID { gesture.id }

    init?(_ gesture: ChatCardGesture, _ response: ComponentJSON) {
        guard response.text("status") == "waiting", !response.text("reviewDigest").isEmpty,
              OperationReview(summary: response.text("summary"), detail: response["review"]) != nil else { return nil }
        self.gesture = gesture
        reply = response
        digest = response.text("reviewDigest")
    }
}

struct ChatCardReceipt: Identifiable {
    let id: UUID
    let status: String
    let time: Date?

    init(_ gesture: ChatCardGesture, _ response: ComponentJSON) {
        id = gesture.id
        let status = response.text("status")
        if let value = response["timestamp"]?.intValue, value > 0,
           ["ok","failed","denied","unknown"].contains(status) {
            time = Date(timeIntervalSince1970:Double(value))
            self.status = status
        } else {
            time = nil
            self.status = "unknown"
        }
    }

    var label: String {
        switch status {
        case "ok": ccText("Completion verified", "已核实完成状态")
        case "denied": L10n.text("Denied")
        case "failed": L10n.text("Failed")
        default: L10n.text("Result unknown. Check Activity before trying again.")
        }
    }
}
