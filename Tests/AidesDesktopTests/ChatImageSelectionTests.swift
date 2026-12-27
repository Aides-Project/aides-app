import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatImageSelectionTests {
    private var files: [ChatFileAttachment] {
        [.init(name: "note.txt", text: "before"),
         .init(name: "cover.jpg", image: Data([1])),
         .init(name: "cover.jpg", image: Data([2])),
         .init(name: "page.jpg", image: Data([3]))]
    }

    @Test func sameNameReplyConsentIsBoundToTheCurrentSelection() {
        var selection = files
        let history = ChatAttachmentHistory(supportsImages: true)
        history.choice = .snapshotsAndImage
        let shown: Set<UUID> = [selection[2].id, UUID()]
        history.apply(to: &selection, after: 1, displayed: shown)
        #expect(selection[0].keepSnapshot == nil)
        #expect(selection.dropFirst().allSatisfy { $0.keepSnapshot == true })
        #expect(selection.map(\.showImageInReply) == [nil, false, true, false])
        var missingReview = files
        history.apply(to: &missingReview, after: 1)
        #expect(missingReview.allSatisfy { $0.showImageInReply != true })
        var next = files
        history.apply(to: &next, after: 1, displayed: shown)
        #expect(next.allSatisfy { $0.showImageInReply != true })
    }

    @Test func textOnlyReviewIsPerImageAndAtomic() async throws {
        let selection = files
        var seen: [String] = []
        let approved = try await ChatFilePicker.reviewedText(selection, after: 1, current: { true },
            recognize: { String($0[0]) }, approve: { name, text in seen.append(name + text); return true })
        let accepted = try #require(approved)
        #expect(seen == ["cover.jpg1", "cover.jpg2", "page.jpg3"])
        #expect(accepted[0].id == selection[0].id)
        #expect(accepted.allSatisfy { $0.image == nil && $0.showImageInReply == nil && $0.keepSnapshot == nil })
        #expect(accepted[1].text?.hasSuffix("1") == true && accepted[2].text?.hasSuffix("2") == true)
        try ChatFileAttachment.validate(accepted)

        var calls = 0
        let cancelled = try await ChatFilePicker.reviewedText(selection, after: 1, current: { true },
            recognize: { _ in calls += 1; return "text" }, approve: { _, _ in calls < 2 })
        #expect(cancelled == nil && calls == 2)
        #expect(selection.compactMap(\.image).count == 3)
    }

    @Test func staleSelectionNeverShowsRecognizedText() async throws {
        var valid = true
        let result = try await ChatFilePicker.reviewedText(files, after: 1, current: { valid },
            recognize: { _ in valid = false; return "text" },
            approve: { _, _ in Issue.record("Presented recognition for another turn"); return true })
        #expect(result == nil)
    }
}
