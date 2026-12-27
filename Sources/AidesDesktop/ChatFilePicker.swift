import AidesCore
import AppKit
import Foundation
import SwiftUI
import Vision

@MainActor
enum ChatFilePicker {
    static func select(keeping existing: [ChatFileAttachment], supportsImages: Bool, contentSize: CGFloat,
                       in parent: NSWindow?, current: @MainActor () -> Bool = { true }) async throws -> [ChatFileAttachment]? {
        guard existing.count < ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }

        guard current(), let parent, parent.isVisible else { return nil }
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
        let history = ChatAttachmentHistory(supportsImages: supportsImages)
        if ChatPresentationMode.enabled {
            let accessory = NSHostingView(rootView: AttachmentHistoryAccessory(history: history)
                .desktopWindowStyle(accessory: true))
            accessory.setFrameSize(accessory.fittingSize)
            panel.accessoryView = accessory
            panel.isAccessoryViewDisclosed = true
        }

        guard await SourcePanel.present(panel, in: parent), current(), !panel.urls.isEmpty else { return nil }
        let urls = panel.urls
        guard existing.count + urls.count <= ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }
        var result = try await Task.detached(priority: .userInitiated) {
            let selected = existing + (try urls.map(ChatFileSnapshot.read))
            return supportsImages ? try ChatFileAttachment.fittingImages(selected, after: existing.count) : selected
        }.value
        guard current(), parent.isVisible, !Task.isCancelled else { return nil }
        if !supportsImages {
            guard let reviewed = try await reviewedText(result, after: existing.count, current: current,
                recognize: recognize, approve: { name, text in
                    guard parent.isVisible, parent.attachedSheet == nil else { return false }
                    return await approveOCR(name: name, text: text, parent: parent, contentSize: contentSize)
                }), parent.isVisible else { return nil }
            result = reviewed
        }
        if ChatPresentationMode.enabled {
            let photos = result.dropFirst(existing.count).filter { $0.image != nil }
            var displayed: Set<UUID>?
            if history.choice == .snapshotsAndImage, photos.count > 1 {
                guard parent.attachedSheet == nil,
                      let chosen = await chooseReplyPhotos(photos, in: parent, current: current),
                      current(), parent.isVisible, !Task.isCancelled else { return nil }
                displayed = chosen
            }
            history.apply(to: &result, after: existing.count, displayed: displayed)
        }
        try ChatFileAttachment.validate(result)
        return result
    }

    /// Every newly selected image needs its own review. Cancellation discards
    /// the entire batch and never changes an earlier draft or its consent.
    static func reviewedText(_ files: [ChatFileAttachment], after count: Int, current: @MainActor () -> Bool,
                             recognize: (Data) async throws -> String,
                             approve: (String, String) async -> Bool) async throws -> [ChatFileAttachment]? {
        var result = files
        for index in files.indices.dropFirst(count) {
            guard let data = files[index].image else { continue }
            guard current(), !Task.isCancelled else { return nil }
            let text = try await recognize(data)
            guard current(), !Task.isCancelled else { return nil }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StorageError("No readable text was recognized.")
            }
            guard await approve(files[index].name, text), current(), !Task.isCancelled else { return nil }
            result[index] = ChatFileAttachment(name: files[index].name + ".ocr.txt",
                text: "Local OCR · text only, may contain recognition errors\n" + text)
        }
        return result
    }

    private static func recognize(_ data: Data) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(data: data, options: [:]).perform([request])
            return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
        }.value
    }

    private static func approveOCR(name: String, text: String, parent: NSWindow, contentSize: CGFloat) async -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n.text("Review recognized text")
        alert.informativeText = name + "\n" +
            L10n.text("This text-only model will receive the text below. Recognition may miss details. The image stays on this Mac.")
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
        return await confirm(alert, in: parent, action: L10n.text("Attach text"))
    }

    // Snapshot bytes are normalized JPEGs. Keep their previews local to this
    // selection and use the same bounded decoder as the chat gallery.
    static func replyThumbnail(_ photo: ChatFileAttachment, current: @MainActor () -> Bool) async -> CGImage? {
        guard current(), !Task.isCancelled, let bytes = photo.image,
              let decoded = try? await ChatGalleryImage.decode(bytes, format: .jpeg, edge: 112),
              current(), !Task.isCancelled else { return nil }
        return decoded.bitmap
    }

    private static func chooseReplyPhotos(_ photos: [ChatFileAttachment], in parent: NSWindow,
                                          current: @MainActor () -> Bool) async -> Set<UUID>? {
        let alert = NSAlert()
        alert.messageText = L10n.text("Which images should appear in the reply?")
        alert.informativeText = L10n.text("All selected images go to the local model and stay in this chat. Only checked images appear in the reply.")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        var choices: [(UUID, NSButton)] = []
        for (position, photo) in photos.enumerated() {
            guard let bitmap = await replyThumbnail(photo, current: current),
                  parent.isVisible, parent.attachedSheet == nil else { return nil }
            let image = NSImage(cgImage: bitmap, size: .zero)
            let preview = NSImageView(image: image)
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.widthAnchor.constraint(equalToConstant: 56).isActive = true
            preview.heightAnchor.constraint(equalToConstant: 56).isActive = true
            let title = "\(position + 1). \(photo.name)"
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.lineBreakMode = .byTruncatingMiddle
            button.toolTip = title
            button.widthAnchor.constraint(lessThanOrEqualToConstant: 290).isActive = true
            button.state = .on
            choices.append((photo.id, button))
            stack.addArrangedSubview(NSStackView(views: [preview, button]))
        }
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        guard await confirm(alert, in: parent, action: L10n.text("Attach")) else { return nil }
        return Set(choices.compactMap { $0.1.state == .on ? $0.0 : nil })
    }

    private static func confirm(_ alert: NSAlert, in parent: NSWindow, action: String) async -> Bool {
        let cancel = alert.addButton(withTitle: L10n.text("Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.addButton(withTitle: action).keyEquivalent = ""
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in
                if alert.window.sheetParent === parent { parent.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        return response == .alertSecondButtonReturn && parent.isVisible && !Task.isCancelled
    }
}

/// A new instance belongs to one panel. A previous turn or another window
/// must never implicitly consent to keeping snapshots in this chat.
@MainActor @Observable
final class ChatAttachmentHistory {
    enum Choice { case names, snapshots, snapshotsAndImage }

    private let supportsImages: Bool
    var choice = Choice.names

    init(supportsImages: Bool) { self.supportsImages = supportsImages }

    var options: [DesktopOption<Choice>] {
        var values: [DesktopOption<Choice>] = [
            .init(.names, L10n.text("Keep names only after this turn")),
            .init(.snapshots, L10n.text("Keep file snapshots in this chat"))
        ]
        if supportsImages {
            values.append(.init(.snapshotsAndImage, L10n.text("Keep snapshots and show images in the reply")))
        }
        return values
    }

    func apply(to files: inout [ChatFileAttachment], after count: Int, displayed: Set<UUID>? = nil) {
        guard choice != .names, supportsImages || choice != .snapshotsAndImage else { return }
        // The panel's direct action covers exactly one image. A group
        // needs individual IDs from the completed review.
        let single = files.dropFirst(count).count(where: { $0.image != nil }) == 1
        for index in files.indices.dropFirst(count) where files[index].image != nil || files[index].text?.isEmpty == false {
            files[index].keepSnapshot = true
            if choice == .snapshotsAndImage, files[index].image != nil {
                files[index].showImageInReply = displayed?.contains(files[index].id) ?? single
            }
        }
    }
}

private struct AttachmentHistoryAccessory: View {
    @Bindable var history: ChatAttachmentHistory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(L10n.text("Attachment history"), selection: $history.choice,
                          options: history.options)
            Text(L10n.text("If kept, paired devices can reopen the images and text you send. Folders are excluded."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 350, alignment: .leading)
    }
}
