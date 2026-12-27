import Foundation

public enum ChatAttachmentKind: String, Codable, Equatable, Sendable {
    case file
    case folder
}

public struct ChatAttachmentLabel: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let kind: ChatAttachmentKind
    public let isImage: Bool?
}

public struct ChatFileAttachment: Codable, Identifiable, Sendable {
    public static let maximumCount = 5
    public static let maximumFileBytes = 32 * 1_024
    public static let maximumTotalBytes = 64 * 1_024
    public static let maximumFolderEntries = 80

    public let id: UUID
    public let name: String
    public let kind: ChatAttachmentKind
    public let text: String?
    public let image: Data?
    public let entries: [String]?
    public let truncated: Bool?
    /// Only for an explicit choice on this selection. Never infer consent from
    /// a label, the attachment's name or a prior message.
    package var keepSnapshot: Bool?
    package var showImageInReply: Bool?

    // A preview and its pictures are one choice in the composer. This UI
    // identity is never an authority, a wire field, or a stored reference.
    package var reviewGroup: UUID?

    package static func citation(at index: Int) -> String { "A\(index + 1)" }

    package func reviewTitle(in files: [Self]) -> String {
        guard let index = files.firstIndex(where: { $0.id == id }) else { return name }
        return Self.citation(at:index) + " · " + name
    }
    package var reviewRecipient: Recipient?

    package struct Recipient: Equatable, Sendable {
        private let id: UUID
        private let name: String
        private let context: Int?
        private let vision: Bool

        package init(_ model: ModelProfile) {
            id = model.id
            name = model.model
            context = model.contextLength
            vision = model.acceptsLocalImages
        }
    }
    private enum CodingKeys: String, CodingKey {
        case id, name, kind, text, image, entries, truncated, keepSnapshot, showImageInReply
    }

    package func removingReview(from files: [Self]) -> [Self] {
        files.filter { $0.id != id && (reviewGroup == nil || $0.reviewGroup != reviewGroup) }
    }

    public init(name: String, text: String) {
        id = UUID()
        self.name = name
        kind = .file
        self.text = text
        image = nil
        entries = nil
        truncated = nil
    }

    public init(name: String, entries: [String], truncated: Bool) {
        id = UUID()
        self.name = name
        kind = .folder
        text = nil
        image = nil
        self.entries = entries
        self.truncated = truncated
    }

    public init(name: String, image: Data) {
        id = UUID()
        self.name = name
        kind = .file
        text = nil
        self.image = image
        entries = nil
        truncated = nil
    }

    public var label: ChatAttachmentLabel {
        ChatAttachmentLabel(id: id, name: name, kind: kind, isImage: image == nil ? nil : true)
    }

    /// Only fresh selections, before the user reviews them, may be resized.
    /// Previously chosen bytes, identities and permissions are immutable.
    package static func fittingImages(_ files: [Self], after count: Int) throws -> [Self] {
        let photos = files.indices.filter { files[$0].image != nil }
        guard photos.count <= ChatImageSnapshot.maximumImageCount else { throw ChatAttachmentError.imageCount }
        let used = photos.reduce(0) { $0 + (files[$1].image?.count ?? 0) }
        guard used > ChatImageSnapshot.maximumGroupBytes else { return files }
        var remaining = ChatImageSnapshot.maximumGroupBytes - files.prefix(count).compactMap(\.image).reduce(0) { $0 + $1.count }
        var result = files
        let fresh = photos.filter { $0 >= count }
        for (position, index) in fresh.enumerated() {
            let item = files[index]
            guard let bytes = item.image, item.keepSnapshot == nil, item.showImageInReply == nil else {
                throw ChatAttachmentError.invalid
            }
            let budget = remaining / (fresh.count - position)
            guard budget > 0 else { throw ChatAttachmentError.imageSize }
            if bytes.count > budget {
                let smaller = try ChatImageSnapshot.make(from: bytes, budget: budget)
                result[index] = Self(name: item.name, image: smaller)
                result[index].reviewGroup = item.reviewGroup
                remaining -= smaller.count
            } else {
                remaining -= bytes.count
            }
        }
        return result
    }

    public static func validate(_ attachments: [Self]) throws {
        guard attachments.count <= maximumCount else { throw ChatAttachmentError.count }
        guard Set(attachments.map(\.id)).count == attachments.count else { throw ChatAttachmentError.invalid }
        var total = 0
        var imageCount = 0
        var imageBytes = 0
        for attachment in attachments {
            guard Self.isAllowedName(attachment.name) else { throw ChatAttachmentError.invalid }
            total += attachment.name.utf8.count
            guard attachment.showImageInReply != true || (attachment.keepSnapshot == true && attachment.image != nil),
                  attachment.keepSnapshot != true || (attachment.kind == .file &&
                (attachment.image != nil || attachment.text?.isEmpty == false)) else {
                throw ChatAttachmentError.invalid
            }
            switch attachment.kind {
            case .file:
                if let image = attachment.image {
                    guard attachment.text == nil, attachment.entries == nil, attachment.truncated == nil,
                          ChatImageSnapshot.isValid(image) else {
                        throw ChatAttachmentError.image
                    }
                    imageCount += 1
                    imageBytes += image.count
                    continue
                }
                guard let text = attachment.text, attachment.entries == nil, attachment.truncated == nil,
                      text.utf8.count <= maximumFileBytes, Self.isPlainText(text) else {
                    throw ChatAttachmentError.text
                }
                total += text.utf8.count
            case .folder:
                guard let entries = attachment.entries, attachment.text == nil, attachment.image == nil, attachment.truncated != nil,
                      entries.count <= maximumFolderEntries, Set(entries).count == entries.count else {
                    throw ChatAttachmentError.invalid
                }
                for entry in entries {
                    let name = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
                    guard Self.isAllowedName(name) else { throw ChatAttachmentError.invalid }
                    total += entry.utf8.count
                }
            }
        }
        guard imageCount <= ChatImageSnapshot.maximumImageCount else { throw ChatAttachmentError.imageCount }
        guard imageBytes <= ChatImageSnapshot.maximumGroupBytes else { throw ChatAttachmentError.imageSize }
        guard total <= maximumTotalBytes else { throw ChatAttachmentError.totalSize }
    }

    private static func isAllowedName(_ value: String) -> Bool {
        (try? ChatAttachmentFiles.validate(name: value)) != nil
    }

    private static func isPlainText(_ value: String) -> Bool {
        !value.unicodeScalars.contains { scalar in
            (scalar.value < 32 && ![9, 10, 13].contains(scalar.value)) || scalar.value == 127
        }
    }
}

public enum ChatAttachmentError: LocalizedError {
    case count
    case invalid
    case text
    case image
    case imageCount
    case imageSize
    case totalSize

    public var errorDescription: String? {
        switch self {
        case .count: "Attach up to five items per message."
        case .invalid: "Choose a regular file or a specific folder outside protected locations."
        case .text: "Choose a UTF-8 text file no larger than 32 KiB."
        case .image: "Choose a supported image under 32 MiB."
        case .imageCount: "Attach up to three images per message."
        case .imageSize: "Keep image snapshots under 512 KiB in total. Select fewer images or choose them together."
        case .totalSize: "Keep the combined text and folder attachments under 64 KiB."
        }
    }
}

extension MessagePresentation {
    /// User-authored prose is never upgraded to assistant blocks. Only
    /// independent file revisions bound to an existing label are allowed.
    func matchesSnapshots(_ labels: [ChatAttachmentLabel]?) -> Bool {
        guard let labels, (1...ChatFileAttachment.maximumCount).contains(labels.count),
              Set(labels.map(\.id)).count == labels.count, revision == 1,
              Set(blocks.compactMap { $0.artifact?.id }).count == blocks.count else { return false }
        return blocks.allSatisfy { block in
            guard let label = labels.first(where: { $0.id.uuidString == block.id }),
                  label.kind == .file, (try? ChatAttachmentFiles.validate(name: label.name)) != nil else { return false }
            return block.artifact?.revision == 1 && block.text == nil && block.payload == nil &&
                block.fallback == label.name && block.kind == (label.isImage == true ? "gallery" : "file")
        }
    }
}
