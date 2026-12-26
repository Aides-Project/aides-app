import AidesCore
import AppKit
import Foundation
import Vision

@MainActor
enum ChatFilePicker {
    static func select(keeping existing: [ChatFileAttachment], supportsImages: Bool, contentSize: CGFloat) async throws -> [ChatFileAttachment]? {
        guard existing.count < ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }

        let panel = NSOpenPanel()
        panel.title = L10n.text("Attach images or files")
        panel.prompt = L10n.text("Attach")
        panel.message = supportsImages
            ? L10n.text("Select images, UTF-8 text files or folders. A folder shares only its immediate file and folder names.")
            : L10n.text("Choose text files, small PDFs, or folders. You can review recognized image text before attaching it.")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        let retention = NSPopUpButton(frame: .zero, pullsDown: false)
        retention.addItem(withTitle: L10n.text("Keep names only after this turn"))
        retention.addItem(withTitle: L10n.text("Keep file snapshots in this chat"))
        if supportsImages {
            retention.addItem(withTitle: L10n.text("Keep snapshots and show the image in the reply"))
        }
        retention.selectItem(at: 0)
        retention.setAccessibilityLabel(L10n.text("Attachment history"))
        let notice = NSTextField(wrappingLabelWithString: L10n.text("If kept, paired devices can reopen the images and text you send. Folders are excluded."))
        notice.preferredMaxLayoutWidth = 350
        notice.textColor = .secondaryLabelColor
        let accessory = NSStackView(views: [retention, notice])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 4
        accessory.setFrameSize(accessory.fittingSize)
        if ChatPresentationMode.enabled {
            panel.accessoryView = accessory
            panel.isAccessoryViewDisclosed = true
        }

        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard response == .OK else { return nil }
        let urls = panel.urls
        guard existing.count + urls.count <= ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }
        let snapshots = try await Task.detached(priority: .userInitiated) {
            try urls.map(ChatFileSnapshot.read)
        }.value
        var result = existing + snapshots
        try ChatFileAttachment.validate(result)
        if !supportsImages, let index = result.firstIndex(where: { $0.image != nil }), let data = result[index].image {
            let text = try await Task.detached(priority: .userInitiated) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                try VNImageRequestHandler(data: data, options: [:]).perform([request])
                return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
            }.value
            guard !text.isEmpty else { throw StorageError("No readable text was recognized.") }
            let alert = NSAlert()
            alert.messageText = L10n.text("Review recognized text")
            alert.informativeText = L10n.text("This text-only model will receive the text below. Recognition may miss details. The image stays on this Mac.")
            let viewer = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
            viewer.hasVerticalScroller = true
            let view = NSTextView(frame: viewer.contentView.bounds)
            view.isEditable = false
            view.string = text
            view.font = .systemFont(ofSize: contentSize)
            viewer.documentView = view
            alert.accessoryView = viewer
            alert.addButton(withTitle: L10n.text("Attach text"))
            alert.addButton(withTitle: L10n.text("Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            result[index] = ChatFileAttachment(name: result[index].name + ".ocr.txt",
                text: "Local OCR · text only, may contain recognition errors\n" + text)
        }
        if ChatPresentationMode.enabled, retention.indexOfSelectedItem > 0 {
            for index in existing.count..<result.count where result[index].image != nil || result[index].text?.isEmpty == false {
                result[index].keepSnapshot = true
                if retention.indexOfSelectedItem == 2, result[index].image != nil {
                    result[index].showImageInReply = true
                }
            }
        }
        try ChatFileAttachment.validate(result)
        return result
    }
}
