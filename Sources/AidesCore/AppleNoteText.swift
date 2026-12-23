import Foundation

/// Apple Notes receives plain text only. The bound applies to the entire
/// resulting note, including the paragraph separator on append.
package enum AppleNoteText {
    package static let limit = 65_536

    package static func accepts(_ text: String, appendingTo previous: String? = nil) -> Bool {
        let occupied = previous.map { $0.utf8.count + 1 } ?? 0
        return text.utf8.count <= limit - occupied &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            text.unicodeScalars.allSatisfy {
                [9, 10, 13].contains($0.value) || ($0.properties.generalCategory != .control && $0.value != 0xfffc)
            }
    }
}
