import AidesCore
import AppKit
import Foundation
import Vision

@MainActor
enum ChatFilePicker {
    static func select(keeping existing: [ChatFileAttachment], supportsImages: Bool, contentSize: CGFloat,
                       current: @MainActor () -> Bool = { true }) async throws -> [ChatFileAttachment]? {
        guard existing.count < ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }

        guard current(), let parent = NSApp.keyWindow, parent.isVisible else { return nil }
        let panel = NSOpenPanel()
        panel.canCreateDirectories = false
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

        guard await SourcePanel.present(panel), current(), !panel.urls.isEmpty else { return nil }
        let urls = panel.urls
        guard existing.count + urls.count <= ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }
        let snapshots = try await Task.detached(priority: .userInitiated) {
            try urls.map(ChatFileSnapshot.read)
        }.value
        guard current(), parent.isVisible, !Task.isCancelled else { return nil }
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
            guard current(), parent.isVisible, parent.attachedSheet == nil, !Task.isCancelled else { return nil }
            let alert = NSAlert()
            alert.messageText = L10n.text("Review recognized text")
            alert.informativeText = L10n.text("This text-only model will receive the text below. Recognition may miss details. The image stays on this Mac.")
            let viewer = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
            viewer.hasVerticalScroller = true
            let view = NSTextView(frame: viewer.contentView.bounds)
            view.isEditable = false
            view.isVerticallyResizable = true
            view.textContainer?.widthTracksTextView = true
            view.setAccessibilityLabel(L10n.text("Review recognized text"))
            view.string = text
            view.font = .systemFont(ofSize: contentSize)
            viewer.documentView = view
            alert.accessoryView = viewer
            let cancel = alert.addButton(withTitle: L10n.text("Cancel"))
            cancel.keyEquivalent = "\u{1b}"
            alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
            alert.addButton(withTitle: L10n.text("Attach text")).keyEquivalent = ""
            let response = await withTaskCancellationHandler {
                await alert.beginSheetModal(for: parent)
            } onCancel: {
                Task { @MainActor in
                    if alert.window.sheetParent === parent { parent.endSheet(alert.window, returnCode: .cancel) }
                }
            }
            guard response == .alertSecondButtonReturn, current(), parent.isVisible, !Task.isCancelled else { return nil }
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
