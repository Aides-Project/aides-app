import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AppleDictionaryTests {
    @Test func exactSelectionUsesTheEntireTrimmedPhrase() async throws {
        let query = try AppleDictionaryQuery(.object(["text": .string("  ice cream\n")]))
        let reader = AppleDictionaryReader(detect: { _, _ in
            Issue.record("An explicit phrase must not be replaced with its first word")
            return CFRange(location: 0, length: 3)
        }, define: { text, range in
            #expect(text == "ice cream")
            #expect(range.location == 0 && range.length == 9)
            return "Cold dessert"
        })
        let result = try await reader.read(query, expires: .distantFuture)
        #expect(result.projection == .object([
            "source": .string("system"), "term": .string("ice cream"), "found": .bool(true),
            "definition": .string("Cold dessert"), "truncated": .bool(false)
        ]))
    }

    @Test func mixedSelectionUsesOriginalUTF16OffsetsAndOnlyProjectsTheMatch() async throws {
        let input = ComponentJSON.object(["text": .string(" 读📖 apple 和梨"), "offset": .number(7)])
        let query = try AppleDictionaryQuery(input)
        let reader = AppleDictionaryReader(detect: { text, offset in
            #expect(text.hasPrefix(" 读📖 ") && offset == 7)
            return CFRange(location: 5, length: 5)
        }, define: { _, range in
            #expect(range.location == 5 && range.length == 5)
            return "水果"
        })
        let result = try await reader.read(query, expires: .distantFuture)
        #expect(result.term == "apple")
        #expect(result.definition == "水果")
        #expect(result.projection["text"] == nil)
    }

    @Test func rejectBatchInputInvalidTextAndBadOffsets() {
        let invalid: [ComponentJSON] = [
            .array([.string("a")]), .object([:]), .object(["text": .bool(false)]),
            .object(["text": .string("a"), "url": .string("x")]),
            .object(["text": .string(" \n")]), .object(["text": .string("a\0b")]),
            .object(["text": .string("a\nb")])
        ]
        for input in invalid {
            #expect(throws: AppleFailure.invalid) { try AppleDictionaryQuery(input) }
        }
        let offsets: [ComponentJSON] = [.null, .bool(false), .string("0"), .number(-1), .number(0.5),
                                       .number(2), .number(4), .number(.infinity)]
        for index in offsets {
            #expect(throws: AppleFailure.invalid) {
                try AppleDictionaryQuery(.object(["text": .string("读📖书"), "offset": index]))
            }
        }
        #expect(throws: AppleFailure.tooLarge) {
            try AppleDictionaryQuery(.object(["text": .string(String(repeating: "📖", count: 129))]))
        }
    }

    @Test func missingTermOrNoDictionaryNeverReturnsAnUnrelatedDefinition() async throws {
        let reader = AppleDictionaryReader(detect: { _, _ in CFRange(location: kCFNotFound, length: 0) },
                                           define: { _, _ in nil })
        let query = try AppleDictionaryQuery(.object(["text": .string("word")]))
        let detected = try AppleDictionaryQuery(.object(["text": .string("other word"), "offset": .number(6)]))
        let missing = try await reader.read(query, expires: .distantFuture)
        #expect(!missing.found && missing.term == "word" && !missing.truncated)
        let noMatch = try await reader.read(detected, expires: .distantFuture)
        #expect(!noMatch.found && noMatch.term.isEmpty)
        for range in [CFRange(location: 0, length: 2), CFRange(location: 6, length: Int.max)] {
            let broken = AppleDictionaryReader(detect: { _, _ in range }, define: { _, _ in
                Issue.record("Invalid range reached the dictionary")
                return nil
            })
            await #expect(throws: AppleFailure.invalid) { try await broken.read(detected, expires: .distantFuture) }
        }
    }

    @Test func projectionEndsOnACharacterBoundary() {
        let prefix = String(repeating: "a", count: 8191)
        let result = AppleDictionaryResult(term: "a", definition: prefix + "📖more")
        #expect(result.truncated && result.definition == prefix)
        #expect(!AppleDictionaryResult(term: "a", definition: prefix + "b").truncated)
    }

    @Test func boundsReadsEvenForMissesAndRejectsExpiredOrCancelledWork() async throws {
        let query = try AppleDictionaryQuery(.object(["text": .string("word")]))
        let reader = AppleDictionaryReader(define: { _, _ in nil })
        await #expect(throws: AppleFailure.timeout) { try await reader.read(query, expires: .distantPast) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read(query, expires: .distantFuture)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        for _ in 0..<30 { _ = try await reader.read(query, expires: .distantFuture) }
        await #expect(throws: AppleFailure.busy) { try await reader.read(query, expires: .distantFuture) }
    }
}
