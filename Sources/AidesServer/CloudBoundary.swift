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

    /// Private service replies also need display permission. A cloud plan
    /// with local review has two recipients. Check both against the frozen
    /// ceiling and the independently resolved current source on every call.
    static func validateModelUse(_ pinned: DataPurposeGrant, current: DataPurposeGrant,
                                 local: Bool, reviewing: Bool = false, now: Date = .now) throws {
        var required: Set<DataPurpose> = [.display, local ? .localModel : .cloudModel]
        if reviewing { required.insert(.localModel) }
        guard pinned.sources == current.sources, required.allSatisfy({ purpose in
            pinned.permits(purpose, current: current.sources, now: now) &&
                current.permits(purpose, current: current.sources, now: now)
        }) else {
            throw StorageError("This service no longer permits that model. Review access and select the source again.")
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
