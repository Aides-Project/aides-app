import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

@MainActor
struct ChatReadingCardTests {
    private let task = UUID(), locator = UUID(), page = UUID(), installation = UUID(), binding = UUID()
    private let pin = Data(repeating: 1, count: 32).base64EncodedString()

    private func sample(pins: [String?], operation: String? = "browse", progress: Double = 43,
                        expires: Date? = .now.addingTimeInterval(120), action: String? = nil) -> ComponentChatCard {
        ComponentChatCard(id: locator, task: task, installation: installation, binding: binding, page: page,
            component: "Books", operation: "current", source: "Books", layout: "list",
            fields: ["items.title", "items.language", "items.progress", "items.updated"],
            rows: [["items.title": .string("Book"), "items.language": .string("en"),
                    "items.progress": .number(progress), "items.updated": .string("2026-12-27T00:00:00Z")]],
            partial: false, createdAt: .now, expires: expires, action: action,
            reading: .init(labels: .object([:]), operation: operation, pins: pins))
    }

    @Test func validatesDisplayOnlyLeasesAndFallback() {
        let original = sample(pins: [pin])
        #expect(original.accepts(task: task, locator: locator, privateUntil: nil))
        #expect(!original.canComplete(0))
        #expect(!original.accepts(task: task, locator: locator, privateUntil: .distantFuture))
        for bad in [sample(pins: []), sample(pins: ["invalid"]), sample(pins: [pin], operation: nil),
                    sample(pins: [pin], progress: 100), sample(pins: [pin], expires: nil),
                    sample(pins: [pin], expires: .distantPast), sample(pins: [pin], action: "write")] {
            #expect(!bad.accepts(task: task, locator: locator, privateUntil: nil))
            #expect(!bad.canComplete(0))
        }
        let older = sample(pins: [nil], operation: nil)
        #expect(ChatCardOpen(older).matches(older))
        #expect(!ChatCardOpen(older, index: 0).matches(older))
    }

    @Test func navigationBindsRecordAndRevisionAcrossFreshWidgetReads() throws {
        let original = sample(pins: [pin])
        let open = ChatCardOpen(original, index: 0)
        let fresh = sample(pins: [pin])
        #expect(open.matches(fresh))
        #expect(!open.matches(sample(pins: [Data(repeating: 2, count: 32).base64EncodedString()])))
        let focus: ComponentJSON = .object(["view": .string(page.uuidString), "operation": .string("browse"),
            "readingPin": .string(pin), "readingRevision": .number(12),
            "record": .string("abc"), "recordVersion": .number(7)])
        let selection = try #require(open.selection(focus, card: fresh))
        #expect(open.selection(focus.updating("readingPin", .string("other")), card: fresh) == nil)
        #expect(open.selection(focus.updating("operation", .string("current")), card: fresh) == nil)
        #expect(open.selection(focus.updating("view", .string(UUID().uuidString)), card: fresh) == nil)
        let row: ComponentJSON = .object(["id": .string("abc"), "version": .number(7)])
        let data: ComponentJSON = .object(["revision": .number(12), "items": .array([row])])
        #expect(selection.matches(data))
        #expect(!selection.matches(data.updating("revision", .number(13))))
        #expect(!selection.matches(data.updating("items", .array([row.updating("version", .number(8))]))))
    }
}
