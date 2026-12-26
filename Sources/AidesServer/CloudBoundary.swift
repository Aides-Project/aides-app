import AidesCore
import Foundation

enum CloudBoundary {
    typealias Level = ModelContent.Level

    static func classify(_ text: String, field: String? = nil, inherited: Level = .ordinary) -> Level {
        ModelContent.classify(text, field: field, inherited: inherited)
    }

    static func validate(_ text: String, local: Bool = false) throws {
        let level = classify(text)
        guard level != .credential else {
            throw StorageError("Remove passwords, verification codes and credentials before continuing.")
        }
        guard local || level == .ordinary else {
            throw StorageError("Sensitive material was withheld. Remove the details or select a local model.")
        }
    }

    static func checkFiles(_ files: [ChatFileAttachment]) throws {
        for file in files {
            try validate(file.name, local: true)
            if let text = file.text { try validate(text, local: true) }
            for entry in file.entries ?? [] { try validate(entry, local: true) }
        }
    }
}
