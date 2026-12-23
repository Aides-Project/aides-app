import AidesCore
import CoreServices
import Foundation

struct AppleDictionaryQuery: Sendable {
    let text: String
    let offset: Int?

    init(_ input: ComponentJSON) throws {
        guard let fields = input.objectValue,
              fields.keys.allSatisfy({ $0 == "text" || $0 == "offset" }),
              let selection = fields["text"]?.stringValue else { throw AppleFailure.invalid }
        guard selection.utf16.count <= 256 else { throw AppleFailure.tooLarge }
        let trimmed = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppleFailure.invalid }
        if let position = fields["offset"] {
            // An explicit offset belongs to the original UTF-16 buffer. Trimming
            // or normalizing the text first would point at a different term.
            guard let index = position.intValue, index >= 0, index < selection.utf16.count,
                  !CFStringIsSurrogateLowCharacter((selection as NSString).character(at: index))
            else { throw AppleFailure.invalid }
            text = selection
            offset = index
        } else {
            text = trimmed
            offset = nil
        }
        guard text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw AppleFailure.invalid
        }
    }
}

struct AppleDictionaryResult: Sendable, Equatable {
    let term: String
    let definition: String
    let truncated: Bool
    var found: Bool { !definition.isEmpty }

    init(term: String, definition: String?) {
        self.term = term
        let value = definition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        truncated = value.utf16.count > 8192
        if truncated {
            // Keep a complete character at the boundary, including any
            // combining marks and surrogate pairs.
            var units = 0
            self.definition = String(value.prefix { character in
                units += character.utf16.count
                return units <= 8192
            })
        } else {
            self.definition = value
        }
    }

    var projection: ComponentJSON {
        .object(["source": .string("system"), "term": .string(term), "found": .bool(found),
                 "definition": .string(definition), "truncated": .bool(truncated)])
    }
}

/// Shared by explicit desktop selections and authorized component reads. Only
/// request times are retained. No terms, definitions or dictionary inventory.
actor AppleDictionaryReader {
    static let shared = AppleDictionaryReader()

    typealias Detect = @Sendable (String, Int) -> CFRange
    typealias Define = @Sendable (String, CFRange) -> String?
    private let detect: Detect
    private let define: Define
    private var reads = [ContinuousClock.Instant]()

    init(detect: @escaping Detect = { DCSGetTermRangeInString(nil, $0 as CFString, $1) },
         define: @escaping Define = {
             DCSCopyTextDefinition(nil, $0 as CFString, $1)?.takeRetainedValue() as String?
         }) {
        self.detect = detect
        self.define = define
    }

    func read(_ query: AppleDictionaryQuery, expires: Date) throws -> AppleDictionaryResult {
        try check(expires)
        let now = ContinuousClock.now
        reads.removeAll { $0.duration(to: now) >= .seconds(60) }
        guard reads.count < 30 else { throw AppleFailure.busy }
        reads.append(now)

        let text = query.text
        let range: CFRange
        let term: String
        if let offset = query.offset {
            range = detect(text, offset)
            try check(expires)
            if range.location == kCFNotFound {
                return AppleDictionaryResult(term: "", definition: nil)
            }
            guard range.location >= 0, range.location <= offset,
                  range.length > offset - range.location,
                  range.length <= text.utf16.count - range.location,
                  let indices = Range(NSRange(location: range.location, length: range.length), in: text)
            else { throw AppleFailure.invalid }
            term = String(text[indices])
        } else {
            // A selection is exact. Do not substitute the first word of a
            // longer phrase when the phrase itself is missing.
            range = CFRange(location: 0, length: text.utf16.count)
            term = text
        }
        try check(expires)
        let definition = define(text, range)
        try check(expires)
        return AppleDictionaryResult(term: term, definition: definition)
    }

    private func check(_ expires: Date) throws {
        try Task.checkCancellation()
        guard expires > .now else { throw AppleFailure.timeout }
    }
}
