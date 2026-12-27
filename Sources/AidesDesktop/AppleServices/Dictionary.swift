import AidesCore
import CoreServices
import CryptoKit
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

extension AppleDictionaryResult {
    var sourceLabel: String {
        found ? ccText("First match in the system dictionary", "系统词典的首个匹配") : L10n.lookup("Enabled macOS dictionaries")
    }

    /// Show as verbatim text, never Markdown or HTML.
    var message: String {
        if !found {
            return L10n.lookup("No definition found. Check that the relevant dictionary is enabled in Dictionary settings.")
        }
        if truncated {
            return definition + "\n\n" + L10n.lookup("Only part of this definition is shown.")
        }
        return definition
    }
}

@MainActor
struct AppleDictionaryAdapter: AppleServiceAdapter {
    let profile = "apple.dictionary"
    private let reader: AppleDictionaryReader

    init(reader: AppleDictionaryReader = .shared) {
        self.reader = reader
    }

    func status() async -> AppleServiceStatus {
        // Dictionary Services is present on every supported Mac. The public
        // API has no inventory or TCC prompt. A match is never guaranteed.
        AppleServiceStatus(profile: profile, access: .authorized, operations: ["lookup"])
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, call.operation == "selectSource",
              !call.mutation, call.resource.isEmpty, call.caller == "view",
              request.actions == ["lookup"], call.input == .object(["actions": .array([.string("lookup")])])
        else { throw AppleFailure.invalid }
        try await request.check()
        return AppleSourceSelection(resourceID: resource(call), label: L10n.lookup("Enabled macOS dictionaries"))
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        guard call.profile == profile, call.operation == "lookup", !call.authorization, !call.mutation,
              AppleRoute.resolve(profile: profile, operation: call.operation)?.callers.contains(call.caller) == true
        else { throw AppleFailure.invalid }
        guard call.resource == resource(call), call.caller != "agent" || call.origin == call.target
        else { throw AppleFailure.unauthorized }
        let query = try AppleDictionaryQuery(call.input)
        try await request.check()
        let result = try await reader.read(query, expires: request.expires)
        try await request.check()
        return result.projection
    }

    // The system exposes just one source, the current set of enabled local
    // dictionaries. Bind its opaque selector to this exact grant. The live
    // broker lease, not this deterministic identifier, authorizes the read.
    private func resource(_ call: AppleInvocation) -> String {
        let ids = [call.workspace, call.area, call.target, call.installation, call.binding, call.generation]
        let scope = ([profile] + ids.map(\.uuidString) + [call.component]).joined(separator: "|")
        return SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Native, explicit Look Up on this Mac. Do not route components, models
    /// or other devices through this user-only selection action.
    static func lookUpSelection(_ selectedText: String) async throws -> AppleDictionaryResult {
        try checkSession()
        let query = try AppleDictionaryQuery(.object(["text": .string(selectedText)]))
        let result = try await AppleDictionaryReader.shared.read(query, expires: .now.addingTimeInterval(10))
        try checkSession()
        return result
    }

    private static func checkSession() throws {
        try Task.checkCancellation()
        switch AppleDesktopSession.current {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
    }
}
