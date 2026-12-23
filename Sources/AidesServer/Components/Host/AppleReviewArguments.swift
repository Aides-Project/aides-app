import AidesCore
import Foundation

extension AppleReview {
    private static let digestLabel = "\nSHA-256 "

    /// The signed-off JSON is never shortened to a prefix, record count or hash.
    /// Keep the original cap for other operations. Accommodate JSON escapes in
    /// the larger fields only, within the existing 512 KiB bridge budget.
    private static func jsonLimit(_ route: AppleRoute) -> Int {
        switch (route.profile, route.operation) {
        case ("apple.notes", "create"), ("apple.notes", "update"), ("apple.notes", "append"): 2 * AppleNoteText.limit + 8192
        case ("apple.pages", "create"), ("apple.pages", "replace"): 2 * (65_536 + 4096) + 8192
        case ("apple.keynote", "create"), ("apple.keynote", "addslide"), ("apple.keynote", "text"), ("apple.keynote", "notes"): 6 * (3 * 8192 + 2048)
        case ("apple.numbers", "cells"): 512 << 10
        default: 32_000
        }
    }

    static func argumentLimit(_ route: AppleRoute) -> Int {
        jsonLimit(route) + digestLabel.utf8.count + 64
    }

    static func arguments(_ route: AppleRoute, input: CJ) throws -> String {
        guard var fields = input.objectValue, fields["resource"] == nil else { throw ComponentAdapterError.invalid }
        func take(_ key: String, bytes: Int, optional: Bool = false) throws {
            if optional && fields[key] == nil { return }
            guard let value = fields.removeValue(forKey:key)?.stringValue,
                  value.utf8.count <= bytes else { throw ComponentAdapterError.invalid }
        }
        switch (route.profile, route.operation) {
        case ("apple.notes", "create"), ("apple.notes", "update"), ("apple.notes", "append"):
            guard let text = fields.removeValue(forKey:"text")?.stringValue,
                  AppleNoteText.accepts(text) else { throw ComponentAdapterError.invalid }
        case ("apple.pages", "create"), ("apple.pages", "replace"):
            try take("text", bytes:65_536, optional:route.operation == "create")
            if route.operation == "replace" { try take("find", bytes:4096, optional:true) }
        case ("apple.keynote", "create"), ("apple.keynote", "addslide"):
            for key in ["title", "body", "notes"] { try take(key, bytes:8192, optional:true) }
        case ("apple.keynote", "text"), ("apple.keynote", "notes"):
            try take("text", bytes:8192)
        case ("apple.numbers", "cells"):
            let values: [String]
            if let lines = fields.removeValue(forKey:"lines") {
                guard let raw = lines.stringValue, fields["values"] == nil else { throw ComponentAdapterError.invalid }
                let text = raw.replacingOccurrences(of:"\r\n", with:"\n")
                guard !text.contains("\r") else { throw ComponentAdapterError.invalid }
                values = text.split(separator:"\n", maxSplits:128, omittingEmptySubsequences:false).map(String.init)
            } else {
                guard let items = fields.removeValue(forKey:"values")?.arrayValue, items.count <= 128,
                      items.allSatisfy({ $0.stringValue != nil }) else { throw ComponentAdapterError.invalid }
                values = items.compactMap(\.stringValue)
            }
            guard (1...128).contains(values.count), values.allSatisfy({ (1...8192).contains($0.utf8.count) })
            else { throw ComponentAdapterError.invalid }
        default: break
        }
        let bytes = try JSONEncoder.sortedComponent(input)
        guard bytes.count <= jsonLimit(route) else { throw ComponentAdapterError.limit }
        if bytes.count > 32_000 {
            // A large content field cannot enlarge the budget for other keys.
            guard try JSONEncoder.sortedComponent(.object(fields)).count <= 32_000 else { throw ComponentAdapterError.limit }
        }
        return String(decoding:bytes, as:UTF8.self) + digestLabel + ComponentAdapterHost.digest(bytes)
    }
}
